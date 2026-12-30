import hre from "hardhat";
import { expect } from "chai";

// Shared setup for the CertiK (December 2026) finding tests.

export const OFFICER_ROLE = hre.ethers.id("OFFICER_ROLE");
export const MANAGER_ROLE = hre.ethers.id("MANAGER_ROLE");
export const DIRECTOR_ROLE = hre.ethers.id("DIRECTOR_ROLE");
export const COMMISSIONER_ROLE = hre.ethers.id("COMMISSIONER_ROLE");
export const UPGRADE_DELAY = 48 * 60 * 60;
export const MAX = hre.ethers.MaxUint256;

export enum OperationType {
  Mint,
  Burn,
  Freeze,
  Unfreeze,
  Pause,
  Unpause,
}

export type Rule = { minAmount: bigint | number; maxAmount: bigint | number; requiredRoles: string[] };

export function singleRule(roles: string[]): Rule[] {
  return [{ minAmount: 0, maxAmount: MAX, requiredRoles: roles }];
}

// Tier boundaries and roles as read from the four EVM mainnets on 2026-12-18.
const B1 = 500_000_000_000_000n;
const B2 = 1_000_000_000_000_000n;
const B3 = 10_000_000_000_000_000n;
const O = OFFICER_ROLE, M = MANAGER_ROLE, D = DIRECTOR_ROLE, C = COMMISSIONER_ROLE;
export const LIVE_RULES: Record<string, Rule[]> = {
  mintBurn: [
    { minAmount: 0, maxAmount: B1, requiredRoles: [O, M] },
    { minAmount: B1, maxAmount: B2, requiredRoles: [O, M, D] },
    { minAmount: B2, maxAmount: MAX, requiredRoles: [O, M, D, C] },
  ],
  freezeUnfreeze: [
    { minAmount: 0, maxAmount: B1, requiredRoles: [O] },
    { minAmount: B1, maxAmount: B2, requiredRoles: [O, M] },
    { minAmount: B2, maxAmount: B3, requiredRoles: [O, M, D] },
    { minAmount: B3, maxAmount: MAX, requiredRoles: [O, M, D, C] },
  ],
  pause: singleRule([D, M]),
  unpause: singleRule([O, M, D, C]),
};

export const TYPES = {
  Operation: [
    { name: "to", type: "address" },
    { name: "operationType", type: "uint8" },
    { name: "amount", type: "uint256" },
    { name: "operationIdentifier", type: "string" },
    { name: "deadline", type: "uint256" },
  ],
};

export async function deployFixture() {
  const [admin, officer, manager, director, commissioner, depository, alice, bob, carol] =
    await hre.ethers.getSigners();

  const idrp = await hre.upgrades.deployProxy(await hre.ethers.getContractFactory("IDRP"), [admin.address]);
  await idrp.waitForDeployment();
  await idrp.connect(admin).setDepositoryWallet(depository.address);

  const controller = await hre.upgrades.deployProxy(await hre.ethers.getContractFactory("IDRPController"), [
    await idrp.getAddress(),
    admin.address,
  ]);
  await controller.waitForDeployment();
  await idrp.connect(admin).setController(await controller.getAddress());

  await controller.connect(admin).grantRole(OFFICER_ROLE, officer.address);
  await controller.connect(admin).grantRole(MANAGER_ROLE, manager.address);
  await controller.connect(admin).grantRole(DIRECTOR_ROLE, director.address);
  await controller.connect(admin).grantRole(COMMISSIONER_ROLE, commissioner.address);

  const domain = {
    name: "IDRPController",
    version: "1",
    chainId: (await hre.ethers.provider.getNetwork()).chainId,
    verifyingContract: await controller.getAddress(),
  };

  return { idrp, controller, admin, officer, manager, director, commissioner, depository, alice, bob, carol, domain };
}

// Storage slot of a controller state variable, read from the compiler's storageLayout.
export async function controllerSlot(label: string): Promise<bigint> {
  const fqn = "contracts/IDRPController.sol:IDRPController";
  const buildInfo = await hre.artifacts.getBuildInfo(fqn);
  const layout = (buildInfo!.output.contracts["contracts/IDRPController.sol"]["IDRPController"] as any).storageLayout;
  const entry = layout.storage.find((s: any) => s.label === label);
  if (!entry) throw new Error(`no storage entry ${label}`);
  return BigInt(entry.slot);
}

// Overwrite the requiredRoles length of pendingQuorumRules[op].rules[tier] with 0,
// standing in for a change that was queued before an upgrade added validation.
export async function emptyPendingTierRoles(controllerAddress: string, op: OperationType, tier: number) {
  const coder = hre.ethers.AbiCoder.defaultAbiCoder();
  const base = await controllerSlot("pendingQuorumRules");
  const structSlot = BigInt(hre.ethers.keccak256(coder.encode(["uint256", "uint256"], [op, base])));
  const rulesLenSlot = structSlot + 2n; // PendingQuorum { bool exists; uint256 scheduledAt; QuorumRule[] rules; }
  const rulesData = BigInt(hre.ethers.keccak256(coder.encode(["uint256"], [rulesLenSlot])));
  const rolesLenSlot = rulesData + BigInt(tier) * 3n + 2n; // QuorumRule { minAmount; maxAmount; requiredRoles; }
  await hre.network.provider.send("hardhat_setStorageAt", [
    controllerAddress,
    hre.ethers.toBeHex(rolesLenSlot),
    hre.ethers.ZeroHash,
  ]);
}

// The message appends the raw 32-byte role id, so compare the revert bytes.
export async function expectMissingRole(p: Promise<any>, role: string) {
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
