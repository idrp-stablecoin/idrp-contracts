import hre from "hardhat";
import { expect } from "chai";
import { loadFixture, time } from "@nomicfoundation/hardhat-toolbox/network-helpers";
import { deployFixture, singleRule, OperationType, OFFICER_ROLE, TYPES } from "./fixture";

// CertiK IDA-07: OperationExecuted indexes a string, so the log only keeps its
// keccak256 hash and the identifier cannot be read back from the event.
describe("[CertiK IDA-07] the operation identifier is readable from the logs", function () {
  async function execute(id: string) {
    const { controller, officer, domain } = await loadFixture(deployFixture);
    await controller.setQuorumRules(OperationType.Mint, singleRule([OFFICER_ROLE]));
    const m = {
      to: hre.ethers.ZeroAddress,
      operationType: OperationType.Mint,
      amount: 100n,
      operationIdentifier: id,
      deadline: (await time.latest()) + 3600,
    };
    const tx = await controller
      .connect(officer)
      .executeOperation(m.operationType, m.to, m.amount, m.operationIdentifier, m.deadline, [
        await officer.signTypedData(domain, TYPES, m),
      ]);
    return { controller, receipt: (await tx.wait())! };
  }

  it("emits the identifier in clear, indexed by its hash", async function () {
    const id = "MINT-2026-12-21-0001";
    const { controller, receipt } = await execute(id);
    const topic = hre.ethers.id("OperationIdentifierRecorded(bytes32,string)");
    const log = receipt.logs.find((l: any) => l.topics[0] === topic);
    expect(log, "OperationIdentifierRecorded not emitted").to.not.equal(undefined);
    expect(log!.address).to.equal(await controller.getAddress());
    expect(log!.topics[1]).to.equal(hre.ethers.id(id));
    expect(hre.ethers.AbiCoder.defaultAbiCoder().decode(["string"], log!.data)[0]).to.equal(id);
  });

  it("OperationExecuted keeps its signature, topics and data", async function () {
    const id = "MINT-2026-12-21-0002";
    const { receipt } = await execute(id);
    const coder = hre.ethers.AbiCoder.defaultAbiCoder();
    const log = receipt.logs.find((l: any) => l.topics[0] === hre.ethers.id("OperationExecuted(uint8,address,uint256,string)"))!;
    expect([...log.topics.slice(1)]).to.deep.equal([
      coder.encode(["uint8"], [OperationType.Mint]),
      coder.encode(["address"], [hre.ethers.ZeroAddress]),
      hre.ethers.id(id),
    ]);
    expect(log.data).to.equal(coder.encode(["uint256"], [100n]));
  });
});
