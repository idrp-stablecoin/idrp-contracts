import hre from "hardhat";
import { expect } from "chai";
import { loadFixture, time } from "@nomicfoundation/hardhat-toolbox/network-helpers";

/**
 * Upgrade from the previous implementations (contracts/test-only/*PreOFT.sol,
 * the sources at 638e432 with only the contract name changed) to the
 * hub-and-spoke release of IDRP and IDRPController.
 *
 *   1. OZ Upgrades validation of both upgrades.
 *   2. Positional comparison of the full sequential storage layout: every
 *      slot, offset and type (struct members included) must be identical.
 *      New state lives only in ERC-7201 namespaces.
 *   3. A real upgrade through each contract's own 48-hour timelock, with
 *      state preserved and the new settings starting empty.
 */

const UPGRADE_OPTS = {
  kind: "uups" as const,
  unsafeAllow: ["missing-initializer-call" as const],
};

type LayoutEntry = {
  slot: string;
  offset: number;
  label: string;
  type: unknown;
};

async function sequentialLayout(fqn: string, rename: [string, string] | null) {
  const [source, name] = fqn.split(":");
  const buildInfo = await hre.artifacts.getBuildInfo(fqn);
  if (!buildInfo) throw new Error(`no build info for ${fqn}`);
  const out = buildInfo.output.contracts[source][name] as unknown as {
    storageLayout?: {
      storage: Array<{ slot: string; offset: number; label: string; type: string; contract: string }>;
      types: Record<string, any>;
    };
  };
  const layout = out.storageLayout;
  if (!layout) throw new Error(`no storage layout for ${fqn}`);

  // Type labels name the declaring contract (e.g. "enum IDRPControllerPreOFT.OperationType"),
  // so the old contract name is mapped to the new one before comparing.
  const norm = (s: string) => (rename ? s.split(`${rename[0]}.`).join(`${rename[1]}.`) : s);
  const describe = (typeId: string): unknown => {
    const t = layout.types[typeId];
    return {
      label: norm(t.label),
      encoding: t.encoding,
      numberOfBytes: t.numberOfBytes,
      key: t.key ? describe(t.key) : undefined,
      value: t.value ? describe(t.value) : undefined,
      base: t.base ? describe(t.base) : undefined,
      members: t.members
        ? t.members.map((m: any) => ({
            slot: m.slot,
            offset: m.offset,
            label: m.label,
            type: describe(m.type),
          }))
        : undefined,
    };
  };
  return layout.storage.map(
    (s): LayoutEntry => ({ slot: s.slot, offset: s.offset, label: s.label, type: describe(s.type) })
  );
}

describe("OFT hub-and-spoke release: upgrade from the previous implementations", function () {
  describe("OZ Upgrades validation", function () {
    it("accepts IDRPPreOFT -> IDRP", async function () {
      const Old = await hre.ethers.getContractFactory("IDRPPreOFT");
      const New = await hre.ethers.getContractFactory("IDRP");
      await hre.upgrades.validateUpgrade(Old, New, UPGRADE_OPTS);
    });

    it("accepts IDRPControllerPreOFT -> IDRPController", async function () {
      const Old = await hre.ethers.getContractFactory("IDRPControllerPreOFT");
      const New = await hre.ethers.getContractFactory("IDRPController");
      await hre.upgrades.validateUpgrade(Old, New, UPGRADE_OPTS);
    });
  });

  describe("sequential storage layout, compared position by position", function () {
    it("IDRP: identical to IDRPPreOFT", async function () {
      const oldLayout = await sequentialLayout("contracts/test-only/IDRPPreOFT.sol:IDRPPreOFT", [
        "IDRPPreOFT",
        "IDRP",
      ]);
      const newLayout = await sequentialLayout("contracts/IDRP.sol:IDRP", null);
      expect(oldLayout.length).to.be.greaterThan(0);
      expect(newLayout.length).to.equal(oldLayout.length);
      for (let i = 0; i < oldLayout.length; i++) {
        expect(newLayout[i], `position ${i} (${oldLayout[i].label})`).to.deep.equal(oldLayout[i]);
      }
    });

    it("IDRPController: identical to IDRPControllerPreOFT", async function () {
      const oldLayout = await sequentialLayout(
        "contracts/test-only/IDRPControllerPreOFT.sol:IDRPControllerPreOFT",
        ["IDRPControllerPreOFT", "IDRPController"]
      );
      const newLayout = await sequentialLayout("contracts/IDRPController.sol:IDRPController", null);
      expect(oldLayout.length).to.be.greaterThan(0);
      expect(newLayout.length).to.equal(oldLayout.length);
      for (let i = 0; i < oldLayout.length; i++) {
        expect(newLayout[i], `position ${i} (${oldLayout[i].label})`).to.deep.equal(oldLayout[i]);
      }
    });
  });

  describe("upgrade through the 48-hour timelock", function () {
    async function previousFixture() {
      const [admin, signerA, signerB, user, depository] = await hre.ethers.getSigners();

      const Token = await hre.ethers.getContractFactory("IDRPPreOFT");
      const token = await hre.upgrades.deployProxy(Token, [admin.address], { kind: "uups" });
      await token.waitForDeployment();

      const Controller = await hre.ethers.getContractFactory("IDRPControllerPreOFT");
      const controller = await hre.upgrades.deployProxy(
        Controller,
        [await token.getAddress(), admin.address],
        { kind: "uups" }
      );
      await controller.waitForDeployment();

      await token.connect(admin).setController(await controller.getAddress());
      await token.connect(admin).setDepositoryWallet(depository.address);
      await token.connect(admin).setMaxSupply(10_000_000_000n);

      const OFFICER = await controller.OFFICER_ROLE();
      const MANAGER = await controller.MANAGER_ROLE();
      await controller.connect(admin).grantRole(OFFICER, signerA.address);
      await controller.connect(admin).grantRole(MANAGER, signerB.address);
      const rules = [{ minAmount: 0n, maxAmount: hre.ethers.MaxUint256, requiredRoles: [OFFICER, MANAGER] }];
      for (const op of [0, 1, 2, 3, 4]) {
        await controller.connect(admin).setQuorumRules(op, rules);
      }

      return { token, controller, admin, signerA, signerB, user, depository };
    }

    /// EIP-712 approval signed by `signers`; checked against the Controller's own hash.
    async function signedOp(
      controller: any,
      signers: any[],
      op: number,
      to: string,
      amount: bigint,
      id: string
    ) {
      const deadline = BigInt(await time.latest()) + 3600n;
      const domain = {
        name: "IDRPController",
        version: "1",
        chainId: (await hre.ethers.provider.getNetwork()).chainId,
        verifyingContract: await controller.getAddress(),
      };
      const types = {
        Operation: [
          { name: "to", type: "address" },
          { name: "operationType", type: "uint8" },
          { name: "amount", type: "uint256" },
          { name: "operationIdentifier", type: "string" },
          { name: "deadline", type: "uint256" },
        ],
      };
      const value = { to, operationType: op, amount, operationIdentifier: id, deadline };
      expect(hre.ethers.TypedDataEncoder.hash(domain, types, value)).to.equal(
        await controller.getOperationHash(to, op, amount, id, deadline)
      );
      const sigs: string[] = [];
      for (const s of signers) sigs.push(await s.signTypedData(domain, types, value));
      return { deadline, sigs };
    }

    async function upgradeBoth(token: any, controller: any, admin: any) {
      const Token = await hre.ethers.getContractFactory("IDRP");
      const Controller = await hre.ethers.getContractFactory("IDRPController");
      const tokenImpl = (await hre.upgrades.prepareUpgrade(await token.getAddress(), Token, UPGRADE_OPTS)) as string;
      const controllerImpl = (await hre.upgrades.prepareUpgrade(
        await controller.getAddress(),
        Controller,
        UPGRADE_OPTS
      )) as string;
      await token.connect(admin).scheduleUpgrade(tokenImpl);
      await controller.connect(admin).scheduleUpgrade(controllerImpl);
      await time.increase(48 * 3600);
      const newToken = await hre.upgrades.upgradeProxy(await token.getAddress(), Token, UPGRADE_OPTS);
      const newController = await hre.upgrades.upgradeProxy(
        await controller.getAddress(),
        Controller,
        UPGRADE_OPTS
      );
      return { newToken, newController, tokenImpl, controllerImpl };
    }

    it("keeps balances, settings, roles and quorum rules; new settings start empty", async function () {
      const { token, controller, admin, user, depository } = await loadFixture(previousFixture);
      const [, signerA, signerB] = await hre.ethers.getSigners();

      // Some state on the previous implementation.
      const wallets = [signerA, signerB];
      let s = await signedOp(controller, wallets, 0, hre.ethers.ZeroAddress, 5_000_000n, "pre-1");
      await controller.connect(signerA).executeOperation(0, hre.ethers.ZeroAddress, 5_000_000n, "pre-1", s.deadline, s.sigs);
      await token.connect(depository).transfer(user.address, 1_000_000n);
      s = await signedOp(controller, wallets, 2, user.address, 0n, "pre-2");
      await controller.connect(signerA).executeOperation(2, user.address, 0n, "pre-2", s.deadline, s.sigs);

      const before = {
        supply: await token.totalSupply(),
        user: await token.balanceOf(user.address),
        depo: await token.balanceOf(depository.address),
        frozen: await token.frozen(user.address),
        depository: await token.depositoryWallet(),
        maxSupply: await token.maxSupply(),
        admin: await token.admin(),
        controller: await token.controller(),
        upgrader: await token.upgrader(),
        idrpToken: await controller.idrpToken(),
        ctlUpgrader: await controller.upgrader(),
        defaultAdmin: await controller.defaultAdmin(),
        officer: await controller.hasRole(await controller.OFFICER_ROLE(), signerA.address),
        rule: await controller.getQuorumRule(0, 1n),
        hash: await controller.getOperationHash(user.address, 2, 0n, "probe", 123n),
      };

      const { newToken, newController, tokenImpl, controllerImpl } = await upgradeBoth(token, controller, admin);
      expect(await hre.upgrades.erc1967.getImplementationAddress(await token.getAddress())).to.equal(tokenImpl);
      expect(await hre.upgrades.erc1967.getImplementationAddress(await controller.getAddress())).to.equal(
        controllerImpl
      );

      expect(await newToken.totalSupply()).to.equal(before.supply);
      expect(await newToken.balanceOf(user.address)).to.equal(before.user);
      expect(await newToken.balanceOf(depository.address)).to.equal(before.depo);
      expect(await newToken.frozen(user.address)).to.equal(before.frozen);
      expect(await newToken.depositoryWallet()).to.equal(before.depository);
      expect(await newToken.maxSupply()).to.equal(before.maxSupply);
      expect(await newToken.admin()).to.equal(before.admin);
      expect(await newToken.controller()).to.equal(before.controller);
      expect(await newToken.upgrader()).to.equal(before.upgrader);
      expect(await newToken.scheduledImplementation()).to.equal(hre.ethers.ZeroAddress);

      expect(await newController.idrpToken()).to.equal(before.idrpToken);
      expect(await newController.upgrader()).to.equal(before.ctlUpgrader);
      expect(await newController.defaultAdmin()).to.equal(before.defaultAdmin);
      expect(await newController.hasRole(await newController.OFFICER_ROLE(), signerA.address)).to.equal(
        before.officer
      );
      expect(await newController.getQuorumRule(0, 1n)).to.deep.equal(before.rule);
      expect(await newController.getOperationHash(user.address, 2, 0n, "probe", 123n)).to.equal(before.hash);

      // New settings start empty: the upgraded token is a hub until configured.
      expect(await newToken.issuanceDisabled()).to.equal(false);
      expect(await newToken.bridge()).to.equal(hre.ethers.ZeroAddress);
      expect(await newToken.pendingBridge()).to.equal(hre.ethers.ZeroAddress);
      expect(await newToken.pendingBridgeEta()).to.equal(0n);
      expect(await newController.remoteReceiver()).to.equal(hre.ethers.ZeroAddress);
      const route = await newController.hubRoute();
      expect(route.adapter).to.equal(hre.ethers.ZeroAddress);

      // Quorum operations keep working after the upgrade, on the same signatures format.
      s = await signedOp(newController, wallets, 3, user.address, 0n, "post-1");
      await newController.connect(signerA).executeOperation(3, user.address, 0n, "post-1", s.deadline, s.sigs);
      expect(await newToken.frozen(user.address)).to.equal(false);
      s = await signedOp(newController, wallets, 0, hre.ethers.ZeroAddress, 1_000_000n, "post-2");
      await newController
        .connect(signerA)
        .executeOperation(0, hre.ethers.ZeroAddress, 1_000_000n, "post-2", s.deadline, s.sigs);
      expect(await newToken.totalSupply()).to.equal(before.supply + 1_000_000n);
    });

    it("an upgraded proxy can be turned into a spoke: issuance off, bridge after the delay", async function () {
      const { token, controller, admin, user } = await loadFixture(previousFixture);
      const { newToken } = await upgradeBoth(token, controller, admin);

      await expect(newToken.connect(admin).proposeBridge(user.address)).to.be.revertedWithCustomError(
        newToken,
        "IssuanceNotDisabled"
      );
      await expect(newToken.connect(admin).disableIssuance()).to.emit(newToken, "NativeIssuanceDisabled");
      await newToken.connect(admin).proposeBridge(user.address);
      await expect(newToken.connect(admin).acceptBridge()).to.be.revertedWithCustomError(
        newToken,
        "BridgeTimelockNotExpired"
      );
      await time.increase(48 * 3600);
      await expect(newToken.connect(admin).acceptBridge())
        .to.emit(newToken, "BridgeAccepted")
        .withArgs(hre.ethers.ZeroAddress, user.address);
      expect(await newToken.bridge()).to.equal(user.address);
    });
  });
});
