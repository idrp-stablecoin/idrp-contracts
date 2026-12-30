import hre from "hardhat";
import { expect } from "chai";
import { loadFixture, time } from "@nomicfoundation/hardhat-toolbox/network-helpers";
import {
  deployFixture,
  emptyPendingTierRoles,
  singleRule,
  LIVE_RULES,
  OperationType,
  OFFICER_ROLE,
  MANAGER_ROLE,
  DIRECTOR_ROLE,
  UPGRADE_DELAY,
  MAX,
} from "./fixture";

// CertiK IDA-04: quorum validation accepted a tier with an empty requiredRoles
// array, which verifySignatures then passes with zero signatures.
describe("[CertiK IDA-04] quorum tiers must require at least one quorum role", function () {
  it("setQuorumRules rejects a tier with no required roles", async function () {
    const { controller } = await loadFixture(deployFixture);
    await expect(controller.setQuorumRules(OperationType.Mint, singleRule([]))).to.be.revertedWith(
      "Rule has no required roles"
    );
  });

  it("scheduleQuorumRules rejects a set where one tier has no required roles", async function () {
    const { controller } = await loadFixture(deployFixture);
    await controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));
    await expect(
      controller.scheduleQuorumRules(OperationType.Mint, [
        { minAmount: 0, maxAmount: 1000, requiredRoles: [OFFICER_ROLE] },
        { minAmount: 1000, maxAmount: MAX, requiredRoles: [] },
      ])
    ).to.be.revertedWith("Rule has no required roles");
  });

  it("rejects a role that is not one of the four quorum roles", async function () {
    const { controller } = await loadFixture(deployFixture);
    for (const role of [hre.ethers.ZeroHash, hre.ethers.id("ADMIN_ROLE"), hre.ethers.id("OFICER_ROLE")]) {
      await expect(controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, role]))).to.be.revertedWith(
        "Unknown quorum role"
      );
    }
  });

  it("applyQuorumRules rejects a pending tier with no required roles (queued before validation existed)", async function () {
    const { controller } = await loadFixture(deployFixture);
    await controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));
    await controller.scheduleQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE]));
    await emptyPendingTierRoles(await controller.getAddress(), OperationType.Mint, 0);

    const pending = await controller.getPendingQuorumRules(OperationType.Mint);
    expect(pending.rules[0].requiredRoles.length).to.equal(0);

    await time.increase(UPGRADE_DELAY + 1);
    await expect(controller.applyQuorumRules(OperationType.Mint)).to.be.revertedWith("Rule has no required roles");

    // The active rule is untouched.
    const active = await controller.getQuorumRule(OperationType.Mint, 1);
    expect(active.requiredRoles).to.deep.equal([OFFICER_ROLE, MANAGER_ROLE]);
  });

  it("an empty tier can no longer be used to execute with zero signatures", async function () {
    const { controller, idrp, officer } = await loadFixture(deployFixture);
    await expect(controller.setQuorumRules(OperationType.Mint, singleRule([]))).to.be.reverted;

    const deadline = (await time.latest()) + 3600;
    await expect(
      controller.connect(officer).executeOperation(OperationType.Mint, hre.ethers.ZeroAddress, 1000, "ida04", deadline, [])
    ).to.be.revertedWith("No matching quorum rule found");
    expect(await idrp.totalSupply()).to.equal(0);
  });

  it("accepts the rule sets live on the EVM mainnets, through set, schedule and apply", async function () {
    const { controller } = await loadFixture(deployFixture);
    const byOp: [OperationType, string][] = [
      [OperationType.Mint, "mintBurn"],
      [OperationType.Burn, "mintBurn"],
      [OperationType.Freeze, "freezeUnfreeze"],
      [OperationType.Unfreeze, "freezeUnfreeze"],
      [OperationType.Pause, "pause"],
      [OperationType.Unpause, "unpause"],
    ];
    for (const [op, key] of byOp) await controller.setQuorumRules(op, LIVE_RULES[key]);
    // Unpause runs on fixed combinations, so a new Unpause rule cannot be scheduled.
    const scheduled = byOp.filter(([op]) => op !== OperationType.Unpause);
    for (const [op, key] of scheduled) await controller.scheduleQuorumRules(op, LIVE_RULES[key]);
    await expect(
      controller.scheduleQuorumRules(OperationType.Unpause, LIVE_RULES.unpause)
    ).to.be.revertedWith("Unpause quorum is fixed");
    await time.increase(UPGRADE_DELAY + 1);
    for (const [op] of scheduled) await controller.applyQuorumRules(op);

    const top = await controller.getQuorumRule(OperationType.Freeze, MAX - 1n);
    expect(top.requiredRoles.length).to.equal(4);
    const pause = await controller.getQuorumRule(OperationType.Pause, 0);
    expect(pause.requiredRoles).to.deep.equal([DIRECTOR_ROLE, MANAGER_ROLE]);
  });
});
