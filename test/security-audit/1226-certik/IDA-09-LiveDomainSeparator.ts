import hre from "hardhat";
import { expect } from "chai";
import { loadFixture, time } from "@nomicfoundation/hardhat-toolbox/network-helpers";
import { controllerSlot, deployFixture, expectMissingRole, singleRule, OperationType, OFFICER_ROLE, TYPES } from "./fixture";

// CertiK IDA-09: the EIP-712 domain separator was computed once, at
// initialization, so signatures stayed bound to the original chain ID after a
// chain ID change. The tests put the proxy in that state by storing the separator
// of another chain ID, as if the proxy had been initialized before the change.
describe("[CertiK IDA-09] the EIP-712 domain follows the active chain ID", function () {
  const OLD_CHAIN_ID = 999n;

  async function changedChainFixture() {
    const f = await deployFixture();
    await f.controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE]));
    const oldDomain = { ...f.domain, chainId: OLD_CHAIN_ID };
    await hre.network.provider.send("hardhat_setStorageAt", [
      await f.controller.getAddress(),
      hre.ethers.toBeHex(await controllerSlot("DOMAIN_SEPARATOR")),
      hre.ethers.TypedDataEncoder.hashDomain(oldDomain),
    ]);
    const message = {
      to: hre.ethers.ZeroAddress,
      operationType: OperationType.Mint,
      amount: 100n,
      operationIdentifier: "ida09",
      deadline: (await time.latest()) + 3600,
    };
    return { ...f, oldDomain, message };
  }

  const exec = (f: any, m: any, sig: string) =>
    f.controller
      .connect(f.officer)
      .executeOperation(m.operationType, m.to, m.amount, m.operationIdentifier, m.deadline, [sig]);

  it("a signature made for the previous chain ID is rejected", async function () {
    const f = await loadFixture(changedChainFixture);
    // The signature recovers some other address, which holds no role.
    await expectMissingRole(exec(f, f.message, await f.officer.signTypedData(f.oldDomain, TYPES, f.message)), OFFICER_ROLE);
    expect(await f.idrp.totalSupply()).to.equal(0);
  });

  it("a signature made for the active chain ID is accepted", async function () {
    const f = await loadFixture(changedChainFixture);
    await exec(f, f.message, await f.officer.signTypedData(f.domain, TYPES, f.message));
    expect(await f.idrp.balanceOf(f.depository.address)).to.equal(100n);
  });

  it("on an unchanged chain the operation hash is the same EIP-712 hash as before", async function () {
    const f = await loadFixture(deployFixture);
    const m = { to: hre.ethers.ZeroAddress, operationType: 0, amount: 1n, operationIdentifier: "x", deadline: 1n };
    expect(await f.controller.getOperationHash(m.to, m.operationType, m.amount, m.operationIdentifier, m.deadline)).to.equal(
      hre.ethers.TypedDataEncoder.hash(f.domain, TYPES, m)
    );
  });
});
