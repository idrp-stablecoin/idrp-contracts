import hre from "hardhat";
import { expect } from "chai";
import { loadFixture, time } from "@nomicfoundation/hardhat-toolbox/network-helpers";
import {
  deployFixture,
  singleRule,
  OperationType,
  OFFICER_ROLE,
  MANAGER_ROLE,
  DIRECTOR_ROLE,
  COMMISSIONER_ROLE,
  TYPES,
} from "./fixture";

// CertiK IDA-03: both verifiers committed each signer to the first role it
// matched, so a valid set of distinct signers could be rejected when one
// signer held several roles, depending on the order of the signatures.
describe("[CertiK IDA-03] exact role assignment for distinct signers", function () {
  const ALL = [OFFICER_ROLE, MANAGER_ROLE, DIRECTOR_ROLE, COMMISSIONER_ROLE];

  async function fixture() {
    const f = await deployFixture();
    // alice holds Officer and Manager; bob holds Officer only; carol holds Officer, Manager and Director.
    await f.controller.grantRole(OFFICER_ROLE, f.alice.address);
    await f.controller.grantRole(MANAGER_ROLE, f.alice.address);
    await f.controller.grantRole(OFFICER_ROLE, f.bob.address);
    for (const r of [OFFICER_ROLE, MANAGER_ROLE, DIRECTOR_ROLE]) await f.controller.grantRole(r, f.carol.address);
    return f;
  }

  async function op(operationType: OperationType, amount: bigint, id: string) {
    return { to: hre.ethers.ZeroAddress, operationType, amount, operationIdentifier: id, deadline: (await time.latest()) + 3600 };
  }

  async function signAll(signers: any[], domain: any, message: any) {
    return Promise.all(signers.map((s) => s.signTypedData(domain, TYPES, message)));
  }

  // The message appends the raw 32-byte role id, so compare the revert bytes.
  async function expectMissingRole(p: Promise<any>, role: string) {
    let data: string | undefined;
    try {
      await p;
    } catch (e: any) {
      data = e.data ?? e.error?.data;
    }
    expect(data, "expected a revert").to.not.equal(undefined);
    expect(data!.slice(0, 10)).to.equal("0x08c379a0"); // Error(string)
    const [reason] = hre.ethers.AbiCoder.defaultAbiCoder().decode(["bytes"], "0x" + data!.slice(10));
    expect(reason).to.equal(hre.ethers.concat([hre.ethers.toUtf8Bytes("Missing signature for role: "), role]));
  }

  async function exec(f: any, message: any, sigs: string[]) {
    return f.controller
      .connect(f.officer)
      .executeOperation(message.operationType, message.to, message.amount, message.operationIdentifier, message.deadline, sigs);
  }

  it("Officer + Manager tier passes in both orders when one signer holds both roles", async function () {
    const f = await loadFixture(fixture);
    await f.controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));

    const m1 = await op(OperationType.Mint, 100n, "ida03-ab");
    await exec(f, m1, await signAll([f.alice, f.bob], f.domain, m1));
    const m2 = await op(OperationType.Mint, 100n, "ida03-ba");
    await exec(f, m2, await signAll([f.bob, f.alice], f.domain, m2));

    expect(await f.idrp.balanceOf(f.depository.address)).to.equal(200n);
  });

  it("Unpause passes when a two-role signer must fill Manager (Manager + Director + Commissioner)", async function () {
    const f = await loadFixture(fixture);
    await f.controller.setQuorumRules(OperationType.Pause, singleRule([DIRECTOR_ROLE, MANAGER_ROLE]));
    await f.controller.setQuorumRules(OperationType.Unpause, singleRule(ALL));

    for (const order of [
      [f.alice, f.director, f.commissioner],
      [f.commissioner, f.director, f.alice],
    ]) {
      const p = await op(OperationType.Pause, 0n, `ida03-pause-${order[0].address}`);
      await exec(f, p, await signAll([f.director, f.manager], f.domain, p));
      expect(await f.idrp.paused()).to.equal(true);

      const u = await op(OperationType.Unpause, 0n, `ida03-unpause-${order[0].address}`);
      await exec(f, u, await signAll(order, f.domain, u));
      expect(await f.idrp.paused()).to.equal(false);
    }
  });

  it("a role listed twice needs two distinct signers holding it", async function () {
    const f = await loadFixture(fixture);
    await f.controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, OFFICER_ROLE]));

    const m1 = await op(OperationType.Mint, 100n, "ida03-oo-1");
    const officerSig = await f.officer.signTypedData(f.domain, TYPES, m1);
    await expectMissingRole(exec(f, m1, [officerSig]), OFFICER_ROLE);
    await expectMissingRole(exec(f, m1, [officerSig, officerSig]), OFFICER_ROLE);

    await exec(f, m1, [officerSig, await f.bob.signTypedData(f.domain, TYPES, m1)]);
    expect(await f.idrp.balanceOf(f.depository.address)).to.equal(100n);
  });

  it("one address never fills two slots, however often it signs", async function () {
    const f = await loadFixture(fixture);
    await f.controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));
    const m = await op(OperationType.Mint, 100n, "ida03-alone");
    const aliceSig = await f.alice.signTypedData(f.domain, TYPES, m);
    await expect(exec(f, m, [aliceSig])).to.be.revertedWith("Signers cannot cover required roles");
    await expect(exec(f, m, [aliceSig, aliceSig, aliceSig])).to.be.revertedWith("Signers cannot cover required roles");
  });

  it("Unpause rejects a three-role signer with one other signer", async function () {
    const f = await loadFixture(fixture);
    await f.controller.setQuorumRules(OperationType.Pause, singleRule([DIRECTOR_ROLE, MANAGER_ROLE]));
    await f.controller.setQuorumRules(OperationType.Unpause, singleRule(ALL));
    const p = await op(OperationType.Pause, 0n, "ida03-p");
    await exec(f, p, await signAll([f.director, f.manager], f.domain, p));

    const u = await op(OperationType.Unpause, 0n, "ida03-u");
    for (const signers of [[f.carol], [f.carol, f.commissioner], [f.carol, f.carol, f.commissioner]]) {
      await expect(exec(f, u, await signAll(signers, f.domain, u))).to.be.revertedWith(
        "Invalid signature combination for unpause"
      );
    }
  });

  it("a repeated signature is counted once and does not block a valid bundle", async function () {
    const f = await loadFixture(fixture);
    await f.controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));
    const m = await op(OperationType.Mint, 100n, "ida03-dup");
    const [o, mg] = await signAll([f.officer, f.manager], f.domain, m);
    await exec(f, m, [o, o, mg, o]);
    expect(await f.idrp.balanceOf(f.depository.address)).to.equal(100n);
  });

  // Measured on this input: 1,483,408 gas with the previous verifier, 837,803 with this one.
  it("worst case within the caps (8-role tier, 32 signatures, valid ones last) stays under 1M gas", async function () {
    const f = await loadFixture(fixture);
    const extras = (await hre.ethers.getSigners()).slice(10, 14);
    for (let i = 0; i < 4; i++) await f.controller.grantRole(ALL[i], extras[i].address);
    await f.controller.setQuorumRules(OperationType.Mint, singleRule([...ALL, ...ALL]));

    const m = await op(OperationType.Mint, 100n, "ida03-gas");
    const valid = await signAll([f.officer, f.manager, f.director, f.commissioner, ...extras], f.domain, m);
    const noise: string[] = [];
    while (noise.length < 24) noise.push(await hre.ethers.Wallet.createRandom().signTypedData(f.domain, TYPES, m));
    const tx = await exec(f, m, [...noise, ...valid]);
    const receipt = await tx.wait();
    console.log(`      gas used: ${receipt.gasUsed}`);
    expect(receipt.gasUsed).to.be.lessThan(1_000_000n);
  });
});
