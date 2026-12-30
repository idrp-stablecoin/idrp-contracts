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
  controllerSlot,
} from "./fixture";

// CertiK IDA-08: recoverSigner returned address(0) for a signature that does not
// recover, so a quorum role granted to address(0) was satisfied by any malformed
// 65-byte signature.
describe("[CertiK IDA-08] address(0) can never act as a quorum signer", function () {
  const QUORUM_ROLES = [OFFICER_ROLE, MANAGER_ROLE, DIRECTOR_ROLE, COMMISSIONER_ROLE];
  // r = 0, s = 0, v = 27: correct length and v, but ecrecover returns address(0).
  const UNRECOVERABLE = "0x" + "00".repeat(64) + "1b";

  // Write AccessControl membership directly, standing in for a grant made by an
  // earlier implementation. OpenZeppelin 4 keeps _roles in sequential storage, so
  // the slot is read from the compiler's storage layout.
  async function forceRole(controller: string, role: string, account: string) {
    const coder = hre.ethers.AbiCoder.defaultAbiCoder();
    const base = await controllerSlot("_roles");
    const roleSlot = hre.ethers.keccak256(coder.encode(["bytes32", "uint256"], [role, base]));
    const slot = hre.ethers.keccak256(coder.encode(["address", "bytes32"], [account, roleSlot]));
    await hre.network.provider.send("hardhat_setStorageAt", [controller, slot, hre.ethers.toBeHex(1, 32)]);
  }

  async function mintOp(id: string) {
    return {
      to: hre.ethers.ZeroAddress,
      operationType: OperationType.Mint,
      amount: 100n,
      operationIdentifier: id,
      deadline: (await time.latest()) + 3600,
    };
  }

  it("rejects granting any quorum role to address(0)", async function () {
    const { controller } = await loadFixture(deployFixture);
    for (const role of QUORUM_ROLES) {
      await expect(controller.grantRole(role, hre.ethers.ZeroAddress)).to.be.revertedWith("Invalid signer address");
      expect(await controller.hasRole(role, hre.ethers.ZeroAddress)).to.equal(false);
    }
  });

  it("a malformed signature does not fill a role held by address(0)", async function () {
    const { controller, idrp, officer, domain } = await loadFixture(deployFixture);
    await controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));
    await forceRole(await controller.getAddress(), MANAGER_ROLE, hre.ethers.ZeroAddress);
    expect(await controller.hasRole(MANAGER_ROLE, hre.ethers.ZeroAddress)).to.equal(true);

    const m = await mintOp("ida08-mint");
    const officerSig = await officer.signTypedData(domain, TYPES, m);
    await expect(
      controller
        .connect(officer)
        .executeOperation(m.operationType, m.to, m.amount, m.operationIdentifier, m.deadline, [officerSig, UNRECOVERABLE])
    ).to.be.revertedWith("Invalid signature");
    expect(await idrp.totalSupply()).to.equal(0);
  });

  it("the Unpause path rejects a malformed signature too", async function () {
    const { controller, idrp, officer, manager, director, domain } = await loadFixture(deployFixture);
    await controller.setQuorumRules(OperationType.Pause, singleRule([DIRECTOR_ROLE, MANAGER_ROLE]));
    await controller.setQuorumRules(OperationType.Unpause, singleRule(QUORUM_ROLES));
    const p = { ...(await mintOp("ida08-pause")), operationType: OperationType.Pause, amount: 0n };
    await controller
      .connect(officer)
      .executeOperation(p.operationType, p.to, p.amount, p.operationIdentifier, p.deadline, [
        await director.signTypedData(domain, TYPES, p),
        await manager.signTypedData(domain, TYPES, p),
      ]);
    await forceRole(await controller.getAddress(), COMMISSIONER_ROLE, hre.ethers.ZeroAddress);

    const u = { ...(await mintOp("ida08-unpause")), operationType: OperationType.Unpause, amount: 0n };
    await expect(
      controller
        .connect(officer)
        .executeOperation(u.operationType, u.to, u.amount, u.operationIdentifier, u.deadline, [
          await manager.signTypedData(domain, TYPES, u),
          await director.signTypedData(domain, TYPES, u),
          UNRECOVERABLE,
        ])
    ).to.be.revertedWith("Invalid signature");
    expect(await idrp.paused()).to.equal(true);
  });

  it("granting and revoking quorum roles for real accounts, and the admin transfer, still work", async function () {
    const { controller, admin, alice, bob } = await loadFixture(deployFixture);
    await controller.grantRole(OFFICER_ROLE, alice.address);
    expect(await controller.hasRole(OFFICER_ROLE, alice.address)).to.equal(true);
    await controller.revokeRole(OFFICER_ROLE, alice.address);
    expect(await controller.hasRole(OFFICER_ROLE, alice.address)).to.equal(false);

    await controller.beginDefaultAdminTransfer(bob.address);
    await time.increase(48 * 60 * 60 + 1);
    await controller.connect(bob).acceptDefaultAdminTransfer();
    expect(await controller.defaultAdmin()).to.equal(bob.address);
    expect(await controller.hasRole(hre.ethers.ZeroHash, admin.address)).to.equal(false);
  });
});
