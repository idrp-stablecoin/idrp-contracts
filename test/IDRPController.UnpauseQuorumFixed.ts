import hre from "hardhat";
import { expect } from "chai";
import { loadFixture, time } from "@nomicfoundation/hardhat-toolbox/network-helpers";
import {
  deployFixture,
  singleRule,
  LIVE_RULES,
  OperationType,
  TYPES,
  OFFICER_ROLE,
  MANAGER_ROLE,
  DIRECTOR_ROLE,
} from "./security-audit/1226-certik/fixture";

/**
 * Unpause is authorised by the fixed combinations in verifyUnpauseSignatures,
 * never by the stored Unpause rule. Scheduling a new Unpause rule would store a
 * policy that is never enforced, so it is refused. The first rule can still be
 * set, because executeOperation looks up a rule for every operation type.
 */
describe("IDRPController — the Unpause quorum is fixed", function () {
  async function fixture() {
    const f = await deployFixture();
    await f.controller.setQuorumRules(OperationType.Pause, LIVE_RULES.pause);
    await f.controller.setQuorumRules(OperationType.Unpause, LIVE_RULES.unpause);
    return f;
  }

  async function execute(
    f: Awaited<ReturnType<typeof fixture>>,
    operationType: OperationType,
    id: string,
    signers: { signTypedData: Function }[]
  ) {
    const deadline = BigInt(await time.latest()) + 3600n;
    const value = {
      to: hre.ethers.ZeroAddress,
      operationType,
      amount: 0n,
      operationIdentifier: id,
      deadline,
    };
    const signatures = [];
    for (const s of signers) signatures.push(await s.signTypedData(f.domain, TYPES, value));
    return f.controller
      .connect(f.admin)
      .executeOperation(operationType, hre.ethers.ZeroAddress, 0n, id, deadline, signatures);
  }

  it("refuses to schedule a new Unpause rule", async function () {
    const f = await loadFixture(fixture);
    await expect(
      f.controller.scheduleQuorumRules(OperationType.Unpause, singleRule([OFFICER_ROLE]))
    ).to.be.revertedWith("Unpause quorum is fixed");
    const [exists] = await f.controller.getPendingQuorumRules(OperationType.Unpause);
    expect(exists).to.equal(false);
  });

  it("still lets every other operation type schedule a change", async function () {
    const f = await loadFixture(fixture);
    await expect(
      f.controller.scheduleQuorumRules(OperationType.Pause, singleRule([MANAGER_ROLE, DIRECTOR_ROLE]))
    ).to.emit(f.controller, "QuorumRulesScheduled");
  });

  it("unpause still runs on a fixed three-role combination, not the stored four-role rule", async function () {
    const f = await loadFixture(fixture);
    await execute(f, OperationType.Pause, "pause-1", [f.director, f.manager]);
    expect(await f.idrp.paused()).to.equal(true);

    await execute(f, OperationType.Unpause, "unpause-1", [f.officer, f.manager, f.director]);
    expect(await f.idrp.paused()).to.equal(false);
  });

  it("a fresh controller can still set its first Unpause rule", async function () {
    const f = await loadFixture(deployFixture);
    await expect(f.controller.setQuorumRules(OperationType.Unpause, LIVE_RULES.unpause)).to.emit(
      f.controller,
      "QuorumRulesUpdated"
    );
  });
});
