import fs from "fs";
import path from "path";
import { execSync } from "child_process";
import hre from "hardhat";

/**
 * Upgrades the testnet-oft env's token and controller to the bridge release, the
 * way a mainnet upgrade runs: deploy the new implementations, schedule them, wait
 * the timelock, execute. The implementations are built with every delay at
 * 5 minutes (the testnet build rule), so the env keeps its 5-minute timelocks.
 *
 *   ACTION=prepare npx hardhat run scripts/testnet-oft-upgrade.ts --network <net>
 *     deploys both implementations, checks the deployed code is the build,
 *     validates the upgrade against the live proxies, schedules both upgrades.
 *   ACTION=execute npx hardhat run scripts/testnet-oft-upgrade.ts --network <net>
 *     after the timelock: executes both upgrades and reads them back.
 *
 * Rehearsal: run anvil with --fork-url <rpc> --chain-id <id>, then --network localhost
 * with REHEARSE_FROM=<upgrader>. It writes the same records: discard them afterwards.
 *
 * Records: deployment/testnet-oft/upgrade-<chainId>.json and
 * deployment/builds/<chainId>/<implementation>.json. Mainnet chain ids are refused.
 */

const ENV = "testnet-oft";
const DELAY_TEXT = "5 minutes";
const DELAY_SECONDS = 300n;
const DELAY_LINES: Array<[string, string]> = [
  ["contracts/IDRP.sol", "    uint256 public constant UPGRADE_DELAY = 48 hours;"],
  ["contracts/IDRPController.sol", "    uint256 public constant UPGRADE_DELAY = 48 hours;"],
  ["contracts/IDRPController.sol", "    uint48 public constant DEFAULT_ADMIN_DELAY = 48 hours;"],
];
const ALLOWED_CHAIN_IDS = new Set([84532, 1001, 11155111, 97, 80002]);
const IMPL_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";
const TOKEN = "contracts/IDRP.sol:IDRP";
const CONTROLLER = "contracts/IDRPController.sol:IDRPController";
/** The same allowances the repo's own upgrade tests use for these contracts. */
const UNSAFE = { unsafeAllow: ["missing-initializer-call" as const] };

const root = hre.config.paths.root;
const sh = (cmd: string) => execSync(cmd, { cwd: root, encoding: "utf8" }).trim();

async function buildRecord(fqn: string) {
  const buildInfo = await hre.artifacts.getBuildInfo(fqn);
  if (!buildInfo) throw new Error(`no build info for ${fqn}`);
  const [source, name] = fqn.split(":");
  const metadata = JSON.parse((buildInfo.output.contracts[source][name] as any).metadata);
  const sources: Record<string, unknown> = {};
  for (const file of Object.keys(metadata.sources)) sources[file] = buildInfo.input.sources[file];
  return { contract: fqn, compiler: `v${buildInfo.solcLongVersion}`, input: { ...buildInfo.input, sources } };
}

async function assertDeployedIsBuilt(fqn: string, impl: string) {
  const [source, name] = fqn.split(":");
  const buildInfo = await hre.artifacts.getBuildInfo(fqn);
  const artifact = await hre.artifacts.readArtifact(fqn);
  const immutables = Object.values(
    ((buildInfo!.output.contracts[source][name] as any).evm.deployedBytecode.immutableReferences ?? {}) as Record<
      string,
      { start: number; length: number }[]
    >
  ).flat();
  const deployed = Buffer.from((await hre.ethers.provider.getCode(impl)).slice(2), "hex");
  const built = Buffer.from(artifact.deployedBytecode.slice(2), "hex");
  const self = Buffer.from(impl.slice(2).toLowerCase(), "hex");
  if (deployed.length !== built.length) throw new Error(`${name}: deployed ${deployed.length}B != built ${built.length}B`);
  for (const { start, length } of immutables) {
    if (!deployed.subarray(start + length - 20, start + length).equals(self)) {
      throw new Error(`${name}: immutable at ${start} is not the implementation's own address`);
    }
    deployed.fill(0, start, start + length);
    built.fill(0, start, start + length);
  }
  if (!deployed.equals(built)) throw new Error(`${name}: deployed code is not the build`);
}

async function withTestnetDelays<T>(fn: () => Promise<T>): Promise<T> {
  const files = [...new Set(DELAY_LINES.map(([f]) => f))];
  const originals = new Map(files.map((f) => [f, fs.readFileSync(path.join(root, f), "utf8")]));
  const patched = new Map(originals);
  for (const [file, line] of DELAY_LINES) {
    const src = patched.get(file)!;
    if (src.split(line).length !== 2) throw new Error(`${file}: expected exactly one "${line.trim()}"`);
    patched.set(file, src.replace(line, line.replace("48 hours", DELAY_TEXT)));
  }
  try {
    for (const [file, src] of patched) fs.writeFileSync(path.join(root, file), src);
    console.log(`  build: ${DELAY_LINES.length} delay constants -> ${DELAY_TEXT}`);
    await hre.run("compile", { quiet: true });
    return await fn();
  } finally {
    for (const [file, src] of originals) fs.writeFileSync(path.join(root, file), src);
    await hre.run("compile", { quiet: true });
    console.log("  sources restored to 48 hours, artifacts rebuilt");
  }
}

const implOf = async (proxy: string) =>
  hre.ethers.getAddress("0x" + (await hre.ethers.provider.getStorage(proxy, IMPL_SLOT)).slice(-40));

async function main() {
  const action = process.env.ACTION;
  if (action !== "prepare" && action !== "execute") throw new Error("ACTION must be prepare or execute");
  const chainId = Number((await hre.ethers.provider.getNetwork()).chainId);
  if (!ALLOWED_CHAIN_IDS.has(chainId)) throw new Error(`chain ${chainId} is not a testnet this script may touch`);

  const envFile = path.join(root, "deployment", ENV, `chain-${chainId}.json`);
  if (!fs.existsSync(envFile)) throw new Error(`no ${ENV} deployment on chain ${chainId}`);
  const env = JSON.parse(fs.readFileSync(envFile, "utf8"));
  const recordFile = path.join(root, "deployment", ENV, `upgrade-${chainId}.json`);
  // REHEARSE_FROM: on a local fork only, act as that address (impersonated).
  const rehearseFrom = process.env.REHEARSE_FROM;
  if (rehearseFrom && hre.network.name !== "localhost") throw new Error("REHEARSE_FROM is for a local fork only");
  const signer = rehearseFrom ? await hre.ethers.getImpersonatedSigner(rehearseFrom) : (await hre.ethers.getSigners())[0];
  const token = await hre.ethers.getContractAt("IDRP", env.IDRP, signer);
  const controller = await hre.ethers.getContractAt("IDRPController", env.IDRPController, signer);

  console.log(`network   ${hre.network.name} (${chainId})   env ${ENV}   action ${action}`);
  console.log(`token     ${env.IDRP}   impl ${await implOf(env.IDRP)}`);
  console.log(`controller ${env.IDRPController}   impl ${await implOf(env.IDRPController)}`);
  console.log(`signer    ${signer.address}`);

  if (action === "prepare") {
    if (fs.existsSync(recordFile)) throw new Error(`${path.relative(root, recordFile)} exists — already prepared`);
    if (sh("git status --porcelain --untracked-files=no -- contracts hardhat.config.ts package.json package-lock.json") !== "") {
      throw new Error("contracts/ or build config has uncommitted changes — commit first, the build must be reproducible");
    }
    for (const c of [token, controller] as any[]) {
      if ((await c.scheduledImplementation()) !== hre.ethers.ZeroAddress) throw new Error("an upgrade is already pending");
      if ((await c.upgrader()) !== signer.address) throw new Error("signer is not the upgrader");
    }
    const commit = sh("git rev-parse HEAD");
    const built = await withTestnetDelays(async () => {
      const opts = { kind: "uups" as const, redeployImplementation: "always" as const, ...UNSAFE };
      const tokenImpl = String(
        await hre.upgrades.prepareUpgrade(env.IDRP, await hre.ethers.getContractFactory("IDRP"), opts)
      );
      const ctrlImpl = String(
        await hre.upgrades.prepareUpgrade(env.IDRPController, await hre.ethers.getContractFactory("IDRPController"), opts)
      );
      await assertDeployedIsBuilt(TOKEN, tokenImpl);
      await assertDeployedIsBuilt(CONTROLLER, ctrlImpl);
      for (const impl of [tokenImpl, ctrlImpl]) {
        const c = await hre.ethers.getContractAt("IDRPController", impl);
        if ((await (c as any).UPGRADE_DELAY()) !== DELAY_SECONDS) throw new Error(`${impl}: UPGRADE_DELAY is not 300`);
      }
      return { tokenImpl, ctrlImpl, IDRP: await buildRecord(TOKEN), IDRPController: await buildRecord(CONTROLLER) };
    });
    for (const [impl, rec] of [[built.tokenImpl, built.IDRP], [built.ctrlImpl, built.IDRPController]] as const) {
      const f = path.join(root, "deployment", "builds", String(chainId), `${impl}.json`);
      fs.mkdirSync(path.dirname(f), { recursive: true });
      fs.writeFileSync(f, JSON.stringify(rec, null, 2) + "\n");
    }
    await (await (token as any).scheduleUpgrade(built.tokenImpl)).wait();
    await (await (controller as any).scheduleUpgrade(built.ctrlImpl)).wait();
    const record = {
      env: ENV,
      chainId,
      sourceCommit: commit,
      preparedAt: new Date().toISOString(),
      before: { IDRPImpl: env.IDRPImpl, IDRPControllerImpl: env.IDRPControllerImpl },
      IDRPImpl: built.tokenImpl,
      IDRPControllerImpl: built.ctrlImpl,
      IDRPBuild: `deployment/builds/${chainId}/${built.tokenImpl}.json`,
      IDRPControllerBuild: `deployment/builds/${chainId}/${built.ctrlImpl}.json`,
      executableAfter: {
        IDRP: Number((await (token as any).upgradeScheduledAt()) + DELAY_SECONDS),
        IDRPController: Number((await (controller as any).upgradeScheduledAt()) + DELAY_SECONDS),
      },
    };
    fs.writeFileSync(recordFile, JSON.stringify(record, null, 2) + "\n");
    console.log(`scheduled  token -> ${built.tokenImpl}`);
    console.log(`scheduled  controller -> ${built.ctrlImpl}`);
    console.log(`executable after ${new Date(record.executableAfter.IDRP * 1000).toISOString()}`);
    console.log(`record    ${path.relative(root, recordFile)}`);
    return;
  }

  const record = JSON.parse(fs.readFileSync(recordFile, "utf8"));
  if (record.executedAt) throw new Error("already executed");
  const now = BigInt((await hre.ethers.provider.getBlock("latest"))!.timestamp);
  for (const [name, c, impl] of [
    ["token", token, record.IDRPImpl],
    ["controller", controller, record.IDRPControllerImpl],
  ] as const) {
    if ((await (c as any).scheduledImplementation()) !== impl) throw new Error(`${name}: scheduled impl is not ${impl}`);
    const at = (await (c as any).upgradeScheduledAt()) + DELAY_SECONDS;
    if (now < at) throw new Error(`${name}: timelock open at ${at}, chain time ${now}`);
  }
  await (await (token as any).upgradeToAndCall(record.IDRPImpl, "0x")).wait();
  await (await (controller as any).upgradeToAndCall(record.IDRPControllerImpl, "0x")).wait();
  if ((await implOf(env.IDRP)) !== hre.ethers.getAddress(record.IDRPImpl)) throw new Error("token impl not switched");
  if ((await implOf(env.IDRPController)) !== hre.ethers.getAddress(record.IDRPControllerImpl)) throw new Error("controller impl not switched");
  for (const c of [token, controller] as any[]) {
    if ((await c.UPGRADE_DELAY()) !== DELAY_SECONDS) throw new Error("UPGRADE_DELAY changed");
  }
  record.executedAt = new Date().toISOString();
  record.after = {
    issuanceDisabled: await (token as any).issuanceDisabled(),
    bridge: await (token as any).bridge(),
    totalSupply: (await (token as any).totalSupply()).toString(),
  };
  fs.writeFileSync(recordFile, JSON.stringify(record, null, 2) + "\n");
  console.log(`executed  token -> ${record.IDRPImpl}`);
  console.log(`executed  controller -> ${record.IDRPControllerImpl}`);
  console.log(`after     ${JSON.stringify(record.after)}`);
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
