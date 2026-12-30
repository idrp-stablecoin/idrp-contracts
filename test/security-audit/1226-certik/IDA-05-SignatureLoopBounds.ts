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

// CertiK IDA-05: neither the length of a tier's requiredRoles nor the number of
// submitted signatures was bounded, and the verifier loops over both.
describe("[CertiK IDA-05] bounded quorum tiers and signature bundles", function () {
  const ALL = [OFFICER_ROLE, MANAGER_ROLE, DIRECTOR_ROLE, COMMISSIONER_ROLE];

  async function mintOp(amount: bigint, id: string) {
    return {
      to: hre.ethers.ZeroAddress,
      operationType: OperationType.Mint,
      amount,
      operationIdentifier: id,
      deadline: (await time.latest()) + 3600,
    };
  }

  it("exposes the caps", async function () {
    const { controller } = await loadFixture(deployFixture);
    expect(await controller.MAX_REQUIRED_ROLES()).to.equal(8);
    expect(await controller.MAX_SIGNATURES()).to.equal(32);
  });

  it("rejects a tier with more than MAX_REQUIRED_ROLES roles, in set and schedule", async function () {
    const { controller } = await loadFixture(deployFixture);
    const nine = [...ALL, ...ALL, OFFICER_ROLE];
    await expect(controller.setQuorumRules(OperationType.Mint, singleRule(nine))).to.be.revertedWith(
      "Too many required roles"
    );
    await controller.setQuorumRules(OperationType.Mint, singleRule(ALL));
    await expect(controller.scheduleQuorumRules(OperationType.Mint, singleRule(nine))).to.be.revertedWith(
      "Too many required roles"
    );
  });

  it("accepts a tier of exactly MAX_REQUIRED_ROLES roles", async function () {
    const { controller } = await loadFixture(deployFixture);
    await controller.setQuorumRules(OperationType.Mint, singleRule([...ALL, ...ALL]));
    const rule = await controller.getQuorumRule(OperationType.Mint, 0);
    expect(rule.requiredRoles.length).to.equal(8);
  });

  it("rejects more than MAX_SIGNATURES signatures", async function () {
    const { controller, officer, manager, domain } = await loadFixture(deployFixture);
    await controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));
    const op = await mintOp(1000n, "ida05-over");
    const sigs = [await officer.signTypedData(domain, TYPES, op), await manager.signTypedData(domain, TYPES, op)];
    while (sigs.length < 33) sigs.push(await hre.ethers.Wallet.createRandom().signTypedData(domain, TYPES, op));
    await expect(
      controller.connect(officer).executeOperation(op.operationType, op.to, op.amount, op.operationIdentifier, op.deadline, sigs)
    ).to.be.revertedWith("Too many signatures");
  });

  it("executes with exactly MAX_SIGNATURES signatures, extra signers ignored", async function () {
    const { controller, idrp, officer, manager, depository, domain } = await loadFixture(deployFixture);
    await controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE, MANAGER_ROLE]));
    const op = await mintOp(1000n, "ida05-at-cap");
    const sigs: string[] = [];
    while (sigs.length < 30) sigs.push(await hre.ethers.Wallet.createRandom().signTypedData(domain, TYPES, op));
    sigs.push(await manager.signTypedData(domain, TYPES, op), await officer.signTypedData(domain, TYPES, op));
    await controller
      .connect(officer)
      .executeOperation(op.operationType, op.to, op.amount, op.operationIdentifier, op.deadline, sigs);
    expect(await idrp.balanceOf(depository.address)).to.equal(1000n);
  });
});
