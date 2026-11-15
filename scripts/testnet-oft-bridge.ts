import fs from "fs";
import path from "path";
import hre from "hardhat";

/**
 * Puts the testnet-oft env on LayerZero, hub and spoke, after the bridge release
 * is live on every chain (scripts/testnet-oft-upgrade.ts). One action per run, on
 * one chain; state goes to deployment/testnet-oft/bridge.json.
 *
 *   ACTION=deploy    hub: lockbox (OFTLockUnlock) + compliance relay.
 *                    spoke: burn/mint adapter (OFTBurnSelfMint) + compliance receiver.
 *                    LayerZero's adapters are deployed from oft/out-lz (LayerZero's own
 *                    build settings; run `npm run build:lz` in oft/ first).
 *   ACTION=wire      this chain's side of every route: pinned send/receive libraries,
 *                    verifiers, confirmations, executor, peers, enforced gas, rate limits.
 *   ACTION=cutover   spoke: disable native issuance, propose the adapter as bridge,
 *                    point the controller at the receiver and the hub route.
 *   ACTION=accept    spoke, after the token's upgrade delay: accept the bridge.
 *   ACTION=backfill  hub: lock AMOUNT (whole IDRP) in the lockbox, the spokes' supply.
 *   ACTION=canary    hub: mint AMOUNT to a forwarder that sends it to the deployer on
 *                    DST (chain id). spoke: send AMOUNT from the deployer back to the hub.
 *
 * Testnet only. Backfill and the hub canary mint use the admin's power to point the
 * token at itself for one call (as testnet-deploy.ts does for test supply), because
 * the quorum signers' keys are not on this machine. Mainnet uses the quorum instead.
 */

const ENV = "testnet-oft";
const HUB = 84532;
const SPOKES = [97, 1001];
const MAINNET = new Set([1, 56, 137, 8217, 728126428]);
const CONFIG_EXECUTOR = 1;
const CONFIG_ULN = 2;
const NIL = 255;
const SEND = 1;
const RECEIVE_GAS = 200_000n; // measured delivery 119k-135k (oft/test/DeliveryGas.t.sol)
const LIMIT = 10_000_000n * 10n ** 6n; // per route per window, both ways
const WINDOW = 86_400;

const root = hre.config.paths.root;
const statePath = path.join(root, "deployment", ENV, "bridge.json");
const wiring = JSON.parse(fs.readFileSync(path.join(root, "deployment", ENV, "lz-wiring.json"), "utf8"));

const ENDPOINT_ABI = [
  "function setSendLibrary(address oapp, uint32 eid, address lib)",
  "function setReceiveLibrary(address oapp, uint32 eid, address lib, uint256 gracePeriod)",
  "function setConfig(address oapp, address lib, (uint32 eid, uint32 configType, bytes config)[] params)",
  "function getSendLibrary(address sender, uint32 eid) view returns (address)",
  "function getReceiveLibrary(address receiver, uint32 eid) view returns (address lib, bool isDefault)",
  "function getConfig(address oapp, address lib, uint32 eid, uint32 configType) view returns (bytes)",
];

function artifact(dir: string, name: string) {
  const a = JSON.parse(fs.readFileSync(path.join(root, "oft", dir, `${name}.sol`, `${name}.json`), "utf8"));
  return { abi: a.abi, bytecode: a.bytecode.object as string };
}
const lz = (n: string) => artifact("out-lz", n);
const oft = (n: string) => artifact("out", n);

/** LayerZero executor option: lzReceive gas (type 3 options, worker 1, option 1). */
function lzReceiveOption(gas: bigint) {
  return hre.ethers.solidityPacked(["uint16", "uint8", "uint16", "uint8", "uint128"], [3, 1, 17, 1, gas]);
}
const b32 = (a: string) => hre.ethers.zeroPadValue(a, 32);
const sorted = (xs: string[]) => [...xs].map((x) => hre.ethers.getAddress(x)).sort((a, b) => (BigInt(a) < BigInt(b) ? -1 : 1));

function ulnConfig(confirmations: number, required: string[], optional: string[], threshold: number) {
  return hre.ethers.AbiCoder.defaultAbiCoder().encode(
    ["tuple(uint64,uint8,uint8,uint8,address[],address[])"],
    [[confirmations, required.length, optional.length || NIL, optional.length ? threshold : 0, sorted(required), sorted(optional)]]
  );
}
const executorConfig = (executor: string) =>
  hre.ethers.AbiCoder.defaultAbiCoder().encode(["tuple(uint32,address)"], [[10000, executor]]);

function loadState(): any {
  return fs.existsSync(statePath) ? JSON.parse(fs.readFileSync(statePath, "utf8")) : {};
}
function saveState(s: any) {
  fs.writeFileSync(statePath, JSON.stringify(s, null, 2) + "\n");
}

async function main() {
  const action = process.env.ACTION;
  const chainId = Number((await hre.ethers.provider.getNetwork()).chainId);
  if (MAINNET.has(chainId)) throw new Error("mainnet refused");
  if (chainId !== HUB && !SPOKES.includes(chainId)) throw new Error(`chain ${chainId} is not in the testnet-oft bridge`);
  const isHub = chainId === HUB;
  const env = JSON.parse(fs.readFileSync(path.join(root, "deployment", ENV, `chain-${chainId}.json`), "utf8"));
  const lzc = wiring[String(chainId)];
  const [me] = await hre.ethers.getSigners();
  const token = (await hre.ethers.getContractAt("IDRP", env.IDRP, me)) as any;
  const controller = (await hre.ethers.getContractAt("IDRPController", env.IDRPController, me)) as any;
  const endpoint = new hre.ethers.Contract(lzc.endpoint, ENDPOINT_ABI, me) as any;
  const state = loadState();
  const mine = (state[chainId] ??= {});
  const send = async (label: string, p: Promise<any>) => {
    const tx = await p;
    const r = await tx.wait();
    console.log(`  ${label.padEnd(44)} ${r.hash}`);
    (mine.txs ??= []).push({ label, hash: r.hash });
    saveState(state);
    return r;
  };
  const deploy = async (label: string, a: { abi: any; bytecode: string }, args: any[]) => {
    const f = new hre.ethers.ContractFactory(a.abi, a.bytecode, me);
    const c = await f.deploy(...args);
    await c.waitForDeployment();
    const addr = await c.getAddress();
    console.log(`  ${label.padEnd(44)} ${addr}`);
    return addr;
  };

  console.log(`network ${hre.network.name} (${chainId}) ${isHub ? "HUB" : "SPOKE"}  action ${action}  signer ${me.address}`);
  if ((await token.bridge()) === undefined) throw new Error("token is not on the bridge release");

  if (action === "deploy") {
    if (mine.adapter) throw new Error("already deployed here");
    const proxy = oft("TransparentUpgradeableProxy");
    let impl: string;
    let iface: any;
    if (isHub) {
      const a = lz("OFTLockUnlock");
      impl = await deploy("OFTLockUnlock implementation", a, [env.IDRP, lzc.endpoint, 0]);
      iface = new hre.ethers.Interface(a.abi);
    } else {
      const a = lz("OFTBurnSelfMint");
      const t = token.interface;
      impl = await deploy("OFTBurnSelfMint implementation", a, [
        env.IDRP,
        env.IDRP,
        lzc.endpoint,
        t.getFunction("bridgeBurn")!.selector,
        t.getFunction("bridgeMint")!.selector,
        0,
      ]);
      iface = new hre.ethers.Interface(a.abi);
    }
    const init = iface.encodeFunctionData("initialize", [me.address, me.address]);
    mine.adapterImpl = impl;
    mine.adapter = await deploy(isHub ? "lockbox (proxy)" : "burn/mint adapter (proxy)", proxy, [impl, me.address, init]);
    mine.adapterKind = isHub ? "OFTLockUnlock" : "OFTBurnSelfMint";
    saveState(state);
    const ad = new hre.ethers.Contract(mine.adapter, iface, me) as any;
    for (const role of ["RATE_LIMITER_MANAGER_ROLE", "PAUSER_ROLE", "UNPAUSER_ROLE"]) {
      await send(`grant ${role}`, ad.grantRole(await ad[role](), me.address));
    }
    if (isHub) {
      mine.relay = await deploy("compliance relay", oft("HubComplianceRelay"), [
        lzc.endpoint,
        me.address,
        env.IDRP,
        lzReceiveOption(RECEIVE_GAS),
      ]);
    } else {
      mine.receiver = await deploy("compliance receiver", oft("SpokeComplianceReceiver"), [
        lzc.endpoint,
        me.address,
        env.IDRPController,
      ]);
    }
    mine.deployedAt = new Date().toISOString();
    saveState(state);
    return;
  }

  if (action === "wire") {
    const remotes = isHub ? SPOKES : [HUB];
    for (const r of remotes) if (!state[r]?.adapter) throw new Error(`chain ${r} not deployed yet`);
    const adIface = new hre.ethers.Interface(lz(mine.adapterKind).abi);
    const ad = new hre.ethers.Contract(mine.adapter, adIface, me) as any;
    for (const r of remotes) {
      const remote = wiring[String(r)];
      const key = [HUB, isHub ? r : chainId].join("-");
      const plan = wiring._plan.routes[key];
      const dv = (names: string[], cfg: any) => names.map((n) => cfg.dvns[n] as string);
      const outConf = plan.confirmations[`${chainId}->${r}`];
      const inConf = plan.confirmations[`${r}->${chainId}`];
      const tr = plan.transfers;
      const br = plan.brakes;
      const thr = tr.optionalThreshold ?? 0;
      console.log(` route ${chainId} <-> ${r} (eid ${remote.eid})`);
      // Token bridge: both directions.
      await send("oft setSendLibrary", endpoint.setSendLibrary(mine.adapter, remote.eid, lzc.sendUln302));
      await send("oft setReceiveLibrary", endpoint.setReceiveLibrary(mine.adapter, remote.eid, lzc.receiveUln302, 0));
      await send("oft send config (ULN + executor)", endpoint.setConfig(mine.adapter, lzc.sendUln302, [
        [remote.eid, CONFIG_ULN, ulnConfig(outConf, dv(tr.required, lzc), dv(tr.optional, lzc), thr)],
        [remote.eid, CONFIG_EXECUTOR, executorConfig(lzc.executor)],
      ]));
      await send("oft receive config (ULN)", endpoint.setConfig(mine.adapter, lzc.receiveUln302, [
        [remote.eid, CONFIG_ULN, ulnConfig(inConf, dv(tr.required, lzc), dv(tr.optional, lzc), thr)],
      ]));
      await send("oft setPeer", ad.setPeer(remote.eid, b32(state[r].adapter)));
      await send("oft setEnforcedOptions", ad.setEnforcedOptions([[remote.eid, SEND, lzReceiveOption(RECEIVE_GAS)]]));
      await send("oft setRateLimitConfigs", ad.setRateLimitConfigs([
        [remote.eid, [true, true, true, false, false, LIMIT, LIMIT, WINDOW, WINDOW]],
      ]));
      // Compliance: hub relay sends, spoke receiver receives. Pin both ends anyway.
      const app = isHub ? mine.relay : mine.receiver;
      const peer = isHub ? state[r].receiver : state[HUB].relay;
      const appC = new hre.ethers.Contract(app, ["function setPeer(uint32,bytes32)"], me) as any;
      await send("brakes setSendLibrary", endpoint.setSendLibrary(app, remote.eid, lzc.sendUln302));
      await send("brakes setReceiveLibrary", endpoint.setReceiveLibrary(app, remote.eid, lzc.receiveUln302, 0));
      await send("brakes send config (ULN + executor)", endpoint.setConfig(app, lzc.sendUln302, [
        [remote.eid, CONFIG_ULN, ulnConfig(outConf, dv(br.required, lzc), [], 0)],
        [remote.eid, CONFIG_EXECUTOR, executorConfig(lzc.executor)],
      ]));
      await send("brakes receive config (ULN)", endpoint.setConfig(app, lzc.receiveUln302, [
        [remote.eid, CONFIG_ULN, ulnConfig(inConf, dv(br.required, lzc), [], 0)],
      ]));
      await send("brakes setPeer", appC.setPeer(remote.eid, b32(peer)));
      // Read back what LayerZero will actually use.
      const sendLib = await endpoint.getSendLibrary(mine.adapter, remote.eid);
      const [recvLib, recvDefault] = await endpoint.getReceiveLibrary(mine.adapter, remote.eid);
      if (sendLib.toLowerCase() !== lzc.sendUln302 || recvLib.toLowerCase() !== lzc.receiveUln302 || recvDefault) {
        throw new Error("libraries did not pin");
      }
      (mine.wired ??= {})[r] = new Date().toISOString();
      saveState(state);
    }
    return;
  }

  if (action === "cutover") {
    if (isHub) throw new Error("cutover is for spokes");
    const hub = state[HUB];
    const opts = lzReceiveOption(RECEIVE_GAS);
    if (!(await token.issuanceDisabled())) await send("token disableIssuance", token.disableIssuance());
    await send("token proposeBridge(adapter)", token.proposeBridge(mine.adapter));
    await send("controller setRemoteReceiver", controller.setRemoteReceiver(mine.receiver));
    const hubEnv = JSON.parse(fs.readFileSync(path.join(root, "deployment", ENV, `chain-${HUB}.json`), "utf8"));
    await send("controller setHubRoute", controller.setHubRoute(mine.adapter, wiring[String(HUB)].eid, hubEnv.IDRPController, opts));
    mine.bridgeEta = Number(await token.pendingBridgeEta());
    mine.supplyAtCutover = (await token.totalSupply()).toString();
    saveState(state);
    console.log(`  bridge acceptable after ${new Date(mine.bridgeEta * 1000).toISOString()}; supply ${mine.supplyAtCutover}`);
    return;
  }

  if (action === "accept") {
    await send("token acceptBridge", token.acceptBridge());
    if ((await token.bridge()).toLowerCase() !== mine.adapter.toLowerCase()) throw new Error("bridge not set");
    return;
  }

  const amount = BigInt(process.env.AMOUNT ?? "0") * 10n ** 6n;
  if (amount === 0n && action !== "brake") throw new Error("AMOUNT (whole IDRP) required");
  const asController = async (label: string, fn: () => Promise<any>) => {
    const ctrl = await token.controller();
    await send("token setController(admin) [testnet only]", token.setController(me.address));
    try {
      await send(label, fn());
    } finally {
      await send("token setController(controller)", token.setController(ctrl));
      if ((await token.controller()) !== ctrl) throw new Error("CONTROLLER NOT RESTORED");
    }
  };

  if (action === "backfill") {
    if (!isHub) throw new Error("backfill is on the hub");
    if (!(await token.isMintRoute(mine.adapter))) await send("token setMintRoute(lockbox)", token.setMintRoute(mine.adapter, true));
    await asController(`token mintTo(lockbox, ${amount})`, () => token.mintTo(mine.adapter, amount));
    mine.backfilled = ((BigInt(mine.backfilled ?? "0")) + amount).toString();
    saveState(state);
    console.log(`  lockbox balance ${await token.balanceOf(mine.adapter)}`);
    return;
  }

  if (action === "canary") {
    if (isHub) {
      const dst = Number(process.env.DST);
      if (!SPOKES.includes(dst)) throw new Error("DST must be a spoke chain id");
      const fw = await deploy(`forwarder -> ${dst} deployer`, oft("BridgeForwarder"), [
        env.IDRP,
        mine.adapter,
        wiring[String(dst)].eid,
        me.address,
        lzReceiveOption(RECEIVE_GAS),
      ]);
      (mine.forwarders ??= {})[dst] = fw;
      saveState(state);
      await send("token setMintRoute(forwarder)", token.setMintRoute(fw, true));
      await asController(`token mintTo(forwarder, ${amount})`, () => token.mintTo(fw, amount));
      const f = new hre.ethers.Contract(fw, oft("BridgeForwarder").abi, me) as any;
      const fee = (await f.quote()).nativeFee;
      const r = await send(`forwarder.forward (fee ${fee})`, f.forward({ value: fee }));
      console.log(`  lockbox balance ${await token.balanceOf(mine.adapter)}; track ${r.hash} on testnet.layerzeroscan.com`);
      return;
    }
    const ad = new hre.ethers.Contract(mine.adapter, lz("OFTBurnSelfMint").abi, me) as any;
    if ((await token.allowance(me.address, mine.adapter)) < amount) await send("token approve(adapter)", token.approve(mine.adapter, amount));
    const p = [wiring[String(HUB)].eid, b32(me.address), amount, amount, "0x", "0x", "0x"];
    const fee = await ad.quoteSend(p, false);
    const r = await send(`adapter.send -> hub (fee ${fee.nativeFee})`, ad.send(p, [fee.nativeFee, 0], me.address, { value: fee.nativeFee }));
    console.log(`  spoke supply ${await token.totalSupply()}; track ${r.hash} on testnet.layerzeroscan.com`);
    return;
  }

  if (action === "brake") {
    // hub: freeze SUBJECT (admin as controller for one call, testnet only), relay it to DSTS.
    if (!isHub) throw new Error("brake is sent from the hub");
    const subject = hre.ethers.getAddress(process.env.SUBJECT ?? "");
    const eids = (process.env.DSTS ?? "").split(",").map((c) => wiring[c.trim()].eid);
    if (!(await token.frozen(subject))) await asController(`token freeze(${subject})`, () => token.freeze(subject));
    const relay = new hre.ethers.Contract(mine.relay, oft("HubComplianceRelay").abi, me) as any;
    const fee = await relay.quote(2, subject, eids);
    const r = await send(`relay FREEZE -> [${eids}] (fee ${fee})`, relay.relay(2, subject, eids, { value: fee }));
    console.log(`  track ${r.hash} on testnet.layerzeroscan.com`);
    return;
  }

  throw new Error("ACTION must be deploy, wire, cutover, accept, backfill, canary or brake");
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
