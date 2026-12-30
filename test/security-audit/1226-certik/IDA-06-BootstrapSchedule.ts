import { expect } from "chai";
import { loadFixture, time } from "@nomicfoundation/hardhat-toolbox/network-helpers";
import { deployFixture, singleRule, OperationType, OFFICER_ROLE, MANAGER_ROLE, UPGRADE_DELAY } from "./fixture";

// CertiK IDA-06: a change could be scheduled for an operation type with no
// active rules. The first policy, set later, was then overwritten when the
// earlier schedule matured, without a full observation period of its own.
describe("[CertiK IDA-06] scheduling needs an active policy to change", function () {
  it("scheduleQuorumRules reverts when the operation type has no active rules", async function () {
    const { controller } = await loadFixture(deployFixture);
    await expect(
      controller.scheduleQuorumRules(OperationType.Freeze, singleRule([OFFICER_ROLE]))
    ).to.be.revertedWith("No active rules: use set");
  });

  it("the queue-then-bootstrap sequence can no longer overwrite the first policy", async function () {
    const { controller } = await loadFixture(deployFixture);

    // Step 1 of the sequence is now refused.
    await expect(
      controller.scheduleQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE]))
    ).to.be.revertedWith("No active rules: use set");

    // The first policy is set and stays in force.
    await controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));
    await time.increase(UPGRADE_DELAY + 1);
    await expect(controller.applyQuorumRules(OperationType.Mint)).to.be.revertedWith("No pending quorum rules");
    const active = await controller.getQuorumRule(OperationType.Mint, 1);
    expect(active.requiredRoles).to.deep.equal([OFFICER_ROLE, MANAGER_ROLE]);
  });

  it("a change to an active policy still waits the full delay from when it was scheduled", async function () {
    const { controller } = await loadFixture(deployFixture);
    await controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));
    await controller.scheduleQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE]));

    await time.increase(UPGRADE_DELAY - 10);
    await expect(controller.applyQuorumRules(OperationType.Mint)).to.be.revertedWith("Timelock not expired");

    await time.increase(11);
    await controller.applyQuorumRules(OperationType.Mint);
    const active = await controller.getQuorumRule(OperationType.Mint, 1);
    expect(active.requiredRoles).to.deep.equal([OFFICER_ROLE]);
  });
});
