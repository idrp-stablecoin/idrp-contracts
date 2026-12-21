import hre from "hardhat";
import { expect } from "chai";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers";
import { singleRule, OperationType, OFFICER_ROLE } from "./fixture";

// CertiK IDA-10: v2 granted keccak256("ADMIN_ROLE"), and the v3 migration leaves
// that membership in storage. initializeV3 has already run on the deployed
// proxies, so the membership is removed with the inherited revokeRole. These tests
// document that the leftover role grants nothing and that the cleanup path works.
describe("[CertiK IDA-10] leftover ADMIN_ROLE membership after the v3 migration", function () {
  const ADMIN_ROLE = hre.ethers.id("ADMIN_ROLE");

  async function migratedFixture() {
    const [legacyAdmin, newAdmin, idrp, other] = await hre.ethers.getSigners();
    const v2 = await hre.upgrades.deployProxy(
      await hre.ethers.getContractFactory("IDRPControllerV2Mock"),
      [idrp.address, legacyAdmin.address],
      { kind: "uups" }
    );
    const controller = await hre.upgrades.upgradeProxy(
      await v2.getAddress(),
      await hre.ethers.getContractFactory("IDRPController"),
      { kind: "uups", unsafeAllow: ["missing-initializer-call"] }
    );
    await controller.connect(legacyAdmin).initializeV3(newAdmin.address, newAdmin.address, [legacyAdmin.address]);
    return { controller, legacyAdmin, newAdmin, other };
  }

  it("the leftover member has no authority", async function () {
    const { controller, legacyAdmin, other } = await loadFixture(migratedFixture);
    expect(await controller.hasRole(ADMIN_ROLE, legacyAdmin.address)).to.equal(true);
    const c = controller.connect(legacyAdmin);
    await expect(c.grantRole(OFFICER_ROLE, other.address)).to.be.reverted;
    await expect(c.setUpgrader(other.address)).to.be.reverted;
    await expect(c.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE]))).to.be.reverted;
    await expect(
      c.executeOperation(OperationType.Mint, hre.ethers.ZeroAddress, 1, "x", hre.ethers.MaxUint256, [])
    ).to.be.revertedWith("Caller does not have the required role");
  });

  it("the default admin removes the leftover membership with revokeRole", async function () {
    const { controller, legacyAdmin, newAdmin } = await loadFixture(migratedFixture);
    expect(await controller.getRoleAdmin(ADMIN_ROLE)).to.equal(hre.ethers.ZeroHash);
    await controller.connect(newAdmin).revokeRole(ADMIN_ROLE, legacyAdmin.address);
    expect(await controller.hasRole(ADMIN_ROLE, legacyAdmin.address)).to.equal(false);
  });
});
