/**
 * The release flow (.github/workflows/README.md#release-flow): the ecosystem-upgrade workflows'
 * protocol-ops commands, the governance calls and a partner's chain commands, on the previous release's
 * frozen L1 (`upgradeSourceStateVersion`) through the `anvil-interop` env. With PROTOCOL_OPS_TAG set
 * (build-docker.yaml; Linux, for the host network), every command runs in that image, the chain commands
 * by `docker run` as docs/protocol-ops-for-partners.md runs them; else from this checkout.
 *
 * `--env` reads its configs only from `upgrade-envs/`, so the run writes the env's pair there from the fixture
 * and, in the image, mounts it over the same paths.
 * The chain's bundles are prepared as `generate-chain-upgrade-calldata.yaml` prepares them before the deploy: from
 * the downloaded bundle replayed on a fork (`--ecosystem-bundle`). The same package, in the older staged format,
 * also goes through `ecosystem apply-upgrade-on-fork` on a fork of its own, and so does a copy of it whose bundle
 * cannot land, which that command must refuse.
 */

import { spawnSync } from "child_process";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import * as zlib from "zlib";
import { ethers } from "ethers";
import { AnvilManager } from "../daemons/anvil-manager";
import { DeploymentRunner } from "../deployment-runner";
import { parse as parseToml } from "toml";
import { readStateVersion, readUpgradeSourceGenesisRoot } from "../core/anvil-config";
import { ANVIL_DEFAULT_PRIVATE_KEY } from "../core/const";
import { getAbi } from "../core/contracts";
import type { DeploymentState } from "../core/types";
import { createProvider, impersonateAndRun } from "../core/utils";
import { BatchSettler } from "./batch-settlement";
import { decodeGovernanceCalls, encodeGovernanceCalls } from "./governance-bundle";
import {
  deployChainAdmins,
  executeSafeBundles,
  runFailingProtocolOps,
  runProtocolOps,
  transferL1Ownership,
} from "./pipeline-upgrade-runner";
import { selectUpgradeChains } from "./upgrade-test-utils";

const ENV = "anvil-interop";
const UPGRADE_TIMESTAMP = 1_900_000_000;
const VALIDATOR = "0x1111111111111111111111111111111111111111";
const CREATE2_FACTORY = "0x4e59b44847b379578588920cA78FbF26c0B4956C";

const anvilInteropDir = path.resolve(__dirname, "../..");
const contractsRootDir = path.resolve(anvilInteropDir, "../../..");
const upgradeEnvsDir = path.join(contractsRootDir, "l1-contracts", "upgrade-envs");

/** A command line's arguments, split on whitespace, so a long command can wrap; no value contains any. */
const words = (command: string) => command.trim().split(/\s+/);

/**
 * The env's permanent values and the upgrade's input, keyed by their paths under `upgrade-envs/`: the fixture's
 * addresses, with salts of the run's own (every run starts from the same frozen L1).
 */
function envConfigs(
  upgrade: string,
  l1ChainId: number,
  { l1Addresses, ctmAddresses, chainAddresses, zkToken }: Required<DeploymentState>
): Record<string, string> {
  const ctm = ctmAddresses.chainTypeManager;
  const toml = (...lines: string[]) => `${lines.join("\n")}\n`;
  return {
    [`permanent-values/${ENV}.toml`]: toml(
      `l1_chain_id = ${l1ChainId}`,
      `zk_token_asset_id = "${zkToken.assetId}"`,
      "testnet_verifier = true",
      "[core_contracts]",
      `bridgehub_proxy_addr = "${l1Addresses.bridgehub}"`,
      "[[ctm_contracts.ctms]]",
      `proxy = "${ctm}"`,
      "[permanent_contracts]",
      `create2_factory_addr = "${CREATE2_FACTORY}"`
    ),
    [`${upgrade}/${ENV}.toml`]: toml(
      `era_chain_id = ${chainAddresses[0].chainId}`,
      `owner_address = "${l1Addresses.governance}"`,
      "[contracts]",
      `create2_factory_salt = "${ethers.utils.id(`${ENV} release flow`)}"`,
      "[create2_factory_salts]",
      `"${ctm}" = "${ethers.utils.id(`${ENV} release flow ${ctm}`)}"`
    ),
  };
}

/**
 * A single-bundle package's governance in the staged format older deploy bundles carry: the CTM-domain
 * ProxyAdmin splits (in CTM-key order), then the bundle, the order its replay runs them in, cut into three
 * nonempty stages, so a replay that skips a stage falls short of the bundle's end state.
 */
function stagedGovernanceToml(ecosystemToml: string): string {
  const ecosystem = parseToml(ecosystemToml) as {
    governance_calls: { calls: string };
    ctms?: Record<string, { ctm_proxy_admin_split?: { calls: string } }>;
  };
  const ctms = ecosystem.ctms ?? {};
  const calls = [
    ...Object.keys(ctms)
      .sort()
      .flatMap((key) => decodeGovernanceCalls(ctms[key].ctm_proxy_admin_split?.calls ?? "0x")),
    ...decodeGovernanceCalls(ecosystem.governance_calls.calls),
  ];
  if (calls.length < 3) {
    throw new Error(`the package's governance has ${calls.length} calls, too few for three stages`);
  }
  const cuts = [0, Math.floor(calls.length / 3), Math.floor((2 * calls.length) / 3), calls.length];
  return [
    "[governance_calls]",
    ...[0, 1, 2].map((i) => `stage${i}_calls = "${encodeGovernanceCalls(calls.slice(cuts[i], cuts[i + 1]))}"`),
    "",
  ].join("\n");
}

/**
 * The package with its bundle's core leg (`applyL1Upgrade`) dropped: governance still executes the bundle,
 * which leaves the ecosystem's proxies on their old implementations. Only a bootstrap package gets that far:
 * an upgrade package that names a core transition without its leg is refused when it loads.
 */
function withoutCoreLeg(ecosystemToml: string): string {
  const bundle = (parseToml(ecosystemToml) as { governance_calls: { calls: string } }).governance_calls.calls;
  const applyL1Upgrade = new ethers.utils.Interface(getAbi("CoreUpgradeExecutor")).getSighash("applyL1Upgrade");
  const migrate = new ethers.utils.Interface(getAbi("RegistryBootstrapMigration")).getSighash("migrate");
  const calls = decodeGovernanceCalls(bundle);
  if (!calls.some((call) => call.data.startsWith(migrate))) {
    throw new Error("the package is no bootstrap: its replay without the core leg needs another mutation");
  }
  const kept = calls.filter((call) => !call.data.startsWith(applyL1Upgrade));
  if (kept.length !== calls.length - 1 || ecosystemToml.split(bundle).length !== 2) {
    throw new Error("the package's bundle has no single core leg to drop");
  }
  return ecosystemToml.replace(bundle, encodeGovernanceCalls(kept));
}

export async function runReleaseFlow(): Promise<void> {
  const tag = process.env.PROTOCOL_OPS_TAG || undefined;
  const image = tag && `ghcr.io/matter-labs/protocol-ops${tag.startsWith("sha256:") ? "@" : ":"}${tag}`;
  const fixture = path.join(anvilInteropDir, "chain-states", readStateVersion("upgradeSourceStateVersion"));
  const state = JSON.parse(fs.readFileSync(path.join(fixture, "addresses.json"), "utf8")) as Required<DeploymentState>;
  const { l1Addresses, ctmAddresses, chainAddresses } = state;
  const config = new DeploymentRunner().getConfig();
  const l1Config = config.chains.find((chain) => chain.role === "l1")!;
  // The partner's chain: one that settles on L1, so its operations are L1 bundles.
  const [chain] = selectUpgradeChains(chainAddresses, config.chains, ["directSettled"]);
  // The fork replays' L1 fork, on the port after L1's: the flow starts no other chain.
  const forkConfig = { ...l1Config, port: l1Config.port + 1 };
  const upgrade = fs
    .readdirSync(upgradeEnvsDir)
    .filter((dir) => dir.startsWith("v") && fs.existsSync(path.join(upgradeEnvsDir, dir, "upgrade.toml")))
    .sort((a, b) => a.localeCompare(b, undefined, { numeric: true }))
    .pop()!;
  // Relative to the checkout: in the image, the upgrade's output directory is mounted at the same place.
  const out = `l1-contracts/upgrade-envs/${upgrade}/output/${ENV}`;
  const configs = envConfigs(upgrade, l1Config.chainId, state);
  const configMounts = Object.keys(configs).map(
    (file) => `${path.join(upgradeEnvsDir, file)}:/contracts/l1-contracts/upgrade-envs/${file}:ro`
  );

  const anvilManager = new AnvilManager();
  // Keyed by chain id, so the L1 fork needs a manager of its own.
  const forkManager = new AnvilManager();
  const work = fs.mkdtempSync(path.join(os.tmpdir(), "release-flow-"));
  // The deploy workflow's downloaded bundle, mounted read-only, and its results.
  const bundle = path.join(work, "bundle");
  const result = path.join(work, "result");
  fs.mkdirSync(bundle);
  fs.mkdirSync(result);
  // A protocol-ops command through protocol-ops.sh, in the image when a tag is set, with both mounted, and the
  // env's configs over the image's.
  const poArgs = (command: string) => [...(tag ? ["--tag", tag] : []), ...words(command)];
  const poEnv = { EXTRA_MOUNTS: [`${bundle}:${bundle}:ro`, `${result}:${result}`, ...configMounts].join(" ") };
  const po = (command: string) => runProtocolOps(poArgs(command), poEnv);
  // The same, for a command that must fail; returns what it printed.
  const poFailing = (command: string) => runFailingProtocolOps(poArgs(command), poEnv);
  try {
    for (const [file, contents] of Object.entries(configs)) {
      fs.writeFileSync(path.join(upgradeEnvsDir, file), contents);
    }
    const l1StatePath = path.join(work, "l1-state.json");
    fs.writeFileSync(l1StatePath, zlib.gunzipSync(fs.readFileSync(path.join(fixture, `${l1Config.chainId}.json.gz`))));
    await anvilManager.startChain({ ...l1Config, loadStatePath: l1StatePath, blockTime: 0 });
    const l1 = anvilManager.getL1Chain()!.rpcUrl;
    const provider = createProvider(l1);
    const deployer = new ethers.Wallet(ANVIL_DEFAULT_PRIVATE_KEY, provider);
    // The chain's genesis upgrade batch, which blocks its next upgrade until settled. Before the handover:
    // the deployer is still the chain's admin and validator.
    const settler = await BatchSettler.create(deployer, [chain], {
      genesisBatchHash: readUpgradeSourceGenesisRoot(),
      genesisIndexRepeatedStorageChanges: 0,
    });
    await settler.settleNextBatch([chain]);
    // Production-shaped ownership, and the ChainAdmin a chain gets at registration, as the upgrade test's.
    await transferL1Ownership(provider, deployer, l1Addresses, ctmAddresses);
    await deployChainAdmins(provider, deployer, [chain]);

    console.log(`\n── generate: ${upgrade} ──`);
    po(`ecosystem rehearse-upgrade --upgrade ${upgrade} --env ${ENV} --fork-url ${l1}
        --deployer-address ${deployer.address}`);
    po(`ecosystem governance-toml-to-simulator --env ${ENV} --include-manifest ${out}/prepare/manifest.json
        --camp-a-signers ${deployer.address} --emit-sim-inputs ${out}/sim-inputs`);
    po(`ecosystem governance-toml-to-simulator --env ${ENV} --out ${out}/transaction-simulator.json`);

    console.log("\n── handoff ──");
    fs.cpSync(path.join(contractsRootDir, out, "deploy-bundle"), bundle, { recursive: true });
    po(`ecosystem replay-bundle --bundle ${bundle} --fork-url ${l1}`);
    if (tag) {
      const metadata = JSON.parse(fs.readFileSync(path.join(bundle, "bundle-metadata.json"), "utf8"));
      const head = spawnSync("git", ["rev-parse", "HEAD"], { cwd: contractsRootDir, encoding: "utf8" }).stdout.trim();
      if (
        !metadata.protocol_ops_image?.reference?.endsWith(tag) ||
        metadata.contracts_commit !== head ||
        "contracts_worktree_dirty" in metadata ||
        metadata.zk_governance_commit?.length !== 40
      ) {
        throw new Error("the bundle's metadata does not record the image and its commits");
      }
    }

    const ctm = new ethers.Contract(ctmAddresses.chainTypeManager, getAbi("IChainTypeManager"), provider);
    const oldVersion: ethers.BigNumber = await ctm.protocolVersion();

    console.log(`\n── chain bundles before the deploy: chain ${chain.chainId} ──`);
    const chainBundles = path.join(result, "chain-bundles");
    // The settler's no-DA validator pair is the harness's, so the upgrade leaves the chain's DA as it is.
    po(`chain upgrade-bundles --env ${ENV} --l1-rpc-url ${l1} --chains ${chain.chainId} --upgrade ${upgrade}
        --ecosystem-bundle ${bundle} --upgrade-timestamp ${UPGRADE_TIMESTAMP} --l1-tx-filtering unchanged
        --acknowledge-unrecommended-noda true --out ${chainBundles}`);
    const chainManifest = JSON.parse(
      fs.readFileSync(path.join(chainBundles, "chain-upgrades", String(chain.chainId), "manifest.json"), "utf8")
    ) as { bundles: unknown[] };
    // The timestamp's bundle, then the upgrade's.
    if (chainManifest.bundles.length !== 2) {
      throw new Error(`chain ${chain.chainId}'s manifest has ${chainManifest.bundles.length} bundles, not 2`);
    }
    const simulator = path.join(chainBundles, "simulator");
    const [scenario, ...others] = fs
      .readdirSync(simulator)
      .filter((file) => file.endsWith(`-${upgrade}-${ENV}-2-chain-${chain.chainId}.json`));
    const scenarioTxs = scenario
      ? (JSON.parse(fs.readFileSync(path.join(simulator, scenario), "utf8")) as Array<{ tag: string }>)
      : [];
    if (
      others.length > 0 ||
      scenarioTxs.length === 0 ||
      scenarioTxs.some((tx) => !tx.tag.startsWith(`chain_upgrade_${chain.chainId}`))
    ) {
      throw new Error(`${simulator} has no single scenario of chain ${chain.chainId}'s bundles`);
    }
    if (!(await ctm.protocolVersion()).eq(oldVersion)) {
      throw new Error("preparing the chain bundles changed L1, not only its fork");
    }

    console.log("\n── staged governance on a fork ──");
    await forkManager.startChain({ ...forkConfig, forkUrl: l1, blockTime: 0 });
    const fork = forkManager.getL1Chain()!.rpcUrl;
    const ecosystemToml = fs.readFileSync(path.join(bundle, "ecosystem.toml"), "utf8");
    const stagedToml = path.join(result, "staged-ecosystem.toml");
    fs.writeFileSync(stagedToml, stagedGovernanceToml(ecosystemToml));
    po(`ecosystem apply-upgrade-on-fork --l1-rpc-url ${fork} --bridgehub ${l1Addresses.bridgehub}
        --manifest ${bundle}/prepare/manifest.json --governance-toml ${stagedToml} --out ${result}/staged-replay`);
    const stagedVersion: ethers.BigNumber = await ctm.connect(createProvider(fork)).protocolVersion();
    await forkManager.stopAll();
    if (stagedVersion.eq(oldVersion)) {
      throw new Error(`the staged replay left the fork's CTM at version ${oldVersion}`);
    }

    console.log("\n── a bundle that executes without landing, on a fork ──");
    await forkManager.startChain({ ...forkConfig, forkUrl: l1, blockTime: 0 });
    const unlandedFork = forkManager.getL1Chain()!.rpcUrl;
    const unlandedToml = path.join(result, "unlanded-ecosystem.toml");
    fs.writeFileSync(unlandedToml, withoutCoreLeg(ecosystemToml));
    const refusal = poFailing(`ecosystem apply-upgrade-on-fork --env ${ENV} --l1-rpc-url ${unlandedFork}
        --bridgehub ${l1Addresses.bridgehub} --manifest ${bundle}/prepare/manifest.json
        --governance-toml ${unlandedToml} --out ${result}/unlanded-replay`);
    const unlandedVersion: ethers.BigNumber = await ctm.connect(createProvider(unlandedFork)).protocolVersion();
    await forkManager.stopAll();
    if (!refusal.includes("did not leave the state its package describes")) {
      throw new Error("the replay of the bundle without its core leg failed before its post-state check");
    }
    // The rest of the bundle ran.
    if (!unlandedVersion.eq(stagedVersion)) {
      throw new Error(`the bundle without its core leg left the fork's CTM at version ${unlandedVersion}`);
    }

    console.log("\n── deploy ──");
    po(`ecosystem verify-bundle ${bundle}`);
    // The deploy workflow's plan check. From a checkout it also needs that checkout clean at the bundle's
    // commit, which a development run seldom is; the image needs only to be the bundle's.
    if (tag) {
      po(`ecosystem check-deployer-plan --bundle ${bundle} --l1-rpc-url ${l1}`);
    }
    po(`ecosystem upgrade-broadcast --manifest ${bundle}/prepare/manifest.json --l1-rpc-url ${l1} --skip-unkeyed
        --key ${deployer.address}=${deployer.privateKey} --max-gas-price-gwei 500 --out ${result}/deploy-executed.json`);
    po(`ecosystem replay-bundle --bundle ${bundle} --rpc ${l1} --verify-only`);

    console.log("\n── govern ──");
    const calls = JSON.parse(
      fs.readFileSync(path.join(contractsRootDir, out, "transaction-simulator.json"), "utf8")
    ) as Array<{ from: string; to: string; data: string; value: string; tag: string }>;
    const governanceCalls = calls.filter((call) => call.tag === "governance");
    if (governanceCalls.length === 0) {
      throw new Error("the simulator export has no governance call");
    }
    for (const call of governanceCalls) {
      // The export's values are in ETH.
      const value = ethers.utils.parseEther(call.value);
      await impersonateAndRun(provider, call.from, async (signer) =>
        (await signer.sendTransaction({ to: call.to, data: call.data, value })).wait()
      );
    }
    const newVersion: ethers.BigNumber = await ctm.protocolVersion();
    if (!newVersion.eq(stagedVersion)) {
      throw new Error(`governance took the CTM to version ${newVersion}, the staged replay to ${stagedVersion}`);
    }

    console.log(`\n── chain ${chain.chainId} ──`);
    // A partner's chain command, then its bundles sent.
    const chainOp = async (command: string) => {
      const dir = fs.mkdtempSync(path.join(work, "chain-"));
      const chainCommand = `chain ${command} --env ${ENV} --chain-id ${chain.chainId} --l1-rpc-url ${l1}`;
      if (!image) {
        runProtocolOps(words(`${chainCommand} --out ${dir}`));
      } else {
        const mounts = configMounts.map((mount) => `-v ${mount}`).join(" ");
        const docker = words(`run --rm --platform linux/amd64 --network=host -v ${dir}:/out ${mounts} ${image}
          protocol_ops ${chainCommand} --out /out`);
        if (spawnSync("docker", docker, { stdio: "inherit" }).status !== 0) {
          throw new Error(`docker ${docker.join(" ")} failed`);
        }
      }
      await executeSafeBundles(dir, l1, "chain-operation");
    };

    // INC-38's call: the timestamp must land on the version the chain upgrades from.
    await chainOp(`set-upgrade-timestamp --upgrade-timestamp ${UPGRADE_TIMESTAMP}`);
    const version: ethers.BigNumber = await ctm.getProtocolVersion(chain.chainId);
    const serverNotifier = new ethers.Contract(await ctm.serverNotifierAddress(), getAbi("ServerNotifier"), provider);
    const scheduled: ethers.BigNumber = await serverNotifier.protocolVersionToUpgradeTimestamp(chain.chainId, version);
    if (!scheduled.eq(UPGRADE_TIMESTAMP)) {
      throw new Error(`chain ${chain.chainId}'s upgrade timestamp for version ${version} is ${scheduled}`);
    }

    await chainOp(`add-validator --validator-address ${VALIDATOR}`);
    const timelock = new ethers.Contract(await ctm.validatorTimelockPostV29(), getAbi("IValidatorTimelock"), provider);
    for (const role of ["COMMITTER_ROLE", "PROVER_ROLE", "EXECUTOR_ROLE"]) {
      if (!(await timelock.hasRoleForChainId(chain.chainId, await timelock[role](), VALIDATOR))) {
        throw new Error(`${VALIDATOR} has no ${role} for chain ${chain.chainId}`);
      }
    }

    // The bundles prepared on the fork, sent on L1 now that the upgrade has run there.
    await executeSafeBundles(path.join(chainBundles, "chain-upgrades", String(chain.chainId)), l1, "chain-operation");
    const chainVersion: ethers.BigNumber = await ctm.getProtocolVersion(chain.chainId);
    if (!chainVersion.eq(newVersion)) {
      throw new Error(`chain ${chain.chainId} is at version ${chainVersion} after its upgrade, not ${newVersion}`);
    }
    console.log("\n✅ Release flow passed");
  } finally {
    await forkManager.stopAll();
    await anvilManager.stopAll();
    if (image && process.getuid && process.getgid) {
      // The image runs as root: on Linux the directories its commands made under `result` are root's.
      spawnSync(
        "docker",
        words(`run --rm --platform linux/amd64 -v ${work}:${work} --entrypoint chown ${image}
          -R ${process.getuid()}:${process.getgid()} ${work}`),
        { stdio: "inherit" }
      );
    }
    fs.rmSync(work, { recursive: true, force: true });
    for (const file of Object.keys(configs)) {
      fs.rmSync(path.join(upgradeEnvsDir, file), { force: true });
    }
  }
}
