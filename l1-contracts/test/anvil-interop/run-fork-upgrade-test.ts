#!/usr/bin/env node

/**
 * Fork-mode Upgrade Test.
 *
 * Validates the current release's default ecosystem upgrade (protocol-ops' default scripts and input)
 * against a forked real L1 and two forked L2 zkOS chains, by:
 *   1. Forking an upstream L1 RPC via anvil (--fork-url).
 *   2. Forking up to two L2 zkOS chains via anvil against their real RPCs.
 *   3. Resolving bridgehub / governance / CTM addresses from the live forked state.
 *   4. Running the shared `upgrade-test-runner` helpers: ecosystem upgrade scripts,
 *      governance stage 0/1/2 execution, per-chain `DefaultChainUpgrade` + L2 relay
 *      (with force-deploy-driven anvil_setCode overrides), protocol-version
 *      verification against the genesis config.
 *
 * Unlike `run-upgrade-test.ts`, this does NOT load pre-generated chain states
 * and does NOT perform the synthetic-state setup steps (ownership transfer, ChainAdmin
 * deploy, diamond storage patches) — real forked state already has all of those.
 *
 * Required env vars:
 *   L1_FORK_URL         — RPC of the L1 to fork (sepolia, mainnet, stage, local)
 *   BRIDGEHUB_ADDRESS   — L1 Bridgehub proxy address on the forked L1
 *
 * Optional env vars:
 *   L1_FORK_BLOCK                     — pin L1 fork to a specific block
 *   FORK_CHAIN_IDS                    — comma-separated chain IDs to test (e.g. "270,271")
 *   L2_FORK_URL_<chainId>             — per-chain L2 RPC override
 *
 * Per-chain L2 RPCs can also live in `config/fork-l2-rpcs.json` (gitignored):
 *   { "270": "https://mainnet.era.zksync.io", "271": "https://rpc.chain271.xyz" }
 *
 * Release chain bundles (`generate-chain-upgrade-calldata.yaml`, before the ecosystem upgrade has
 * run on L1): with FORK_ENV_PRESET and FORK_CHAIN_BUNDLES_OUT=<dir>, step 7 is one
 * `protocol_ops chain upgrade-bundles` run against the fork, with this script's own arguments
 * passed on as they are, e.g.
 *   FORK_ENV_PRESET=stage3 FORK_CHAIN_BUNDLES_OUT=/tmp/out L1_FORK_URL=... \
 *     ts-node run-fork-upgrade-test.ts --chains 27271,27273 --l1-tx-filtering enable --upgrade-timestamp 1
 * It writes <dir>/chain-upgrades/<id>/ and <dir>/simulator/, sends the bundles on the fork, and
 * leaves <dir> in place. No L2 is forked, and the contracts are built with the default Foundry
 * profile, as a release builds them: the chain calldata carries the addresses of what the ecosystem
 * upgrade deploys, and the test profile's bytecode lands at other addresses.
 */

import * as fs from "fs";
import { createProvider } from "./src/core/utils";
import * as path from "path";
import { ethers } from "ethers";
import { AnvilManager } from "./src/daemons/anvil-manager";
import { getAbi } from "./src/core/contracts";
import { runtimeConfig } from "./src/core/runtime-config";
import { loadForkConfig } from "./src/core/fork-config";
import { discoverForkChains } from "./src/deployers/fork-chain-discovery";
import {
  decodeGovernanceCalls,
  executeGovernanceCalls,
  prepareUpgradeHarnessInputs,
  readEcosystemOutput,
  readGenesisProtocolVersion,
  runChainUpgradeBundles,
  runChainUpgradesAndRelayL2,
  runChainUpgradesPerCtm,
  runEcosystemUpgradeScripts,
  runEcosystemUpgradeScriptsForEnv,
  verifyProtocolVersions,
} from "./src/helpers/upgrade-test-runner";

import type { UpgradeScenario } from "./src/helpers/upgrade-test-runner";
import { advanceL1TimePastUpgradeDeadline } from "./src/helpers/harness-shims";

const anvilInteropDir = __dirname;
const totalStart = Date.now();

function elapsed(): string {
  return `${((Date.now() - totalStart) / 1000).toFixed(1)}s`;
}

/** Deterministic port allocation for fork-mode to avoid clashing with the default harness ports. */
function allocatePort(offset: number): number {
  return 19545 + offset;
}

/**
 * L1-only chain discovery: skips the L2 RPC requirement of `discoverForkChains`.
 * Used when `FORK_SKIP_L2=1` so the harness can still resolve diamond proxies
 * + chain admins for prepare/governance testing without spinning L2
 * forks. Returns objects with `l2RpcUrl: ""` to keep the shape compatible.
 */
async function discoverForkChainsL1Only(
  l1Provider: ethers.providers.JsonRpcProvider,
  cfg: { bridgehubAddress: string; chainIdFilter: number[] }
): Promise<Array<{ chainId: number; diamondProxy: string; chainAdmin: string; l2RpcUrl: string }>> {
  const bridgehub = new ethers.Contract(cfg.bridgehubAddress, getAbi("L1Bridgehub"), l1Provider);
  const rawIds: ethers.BigNumber[] = await bridgehub.getAllZKChainChainIDs();
  const allChainIds = rawIds.map((n) => n.toNumber());
  const selected = cfg.chainIdFilter.length > 0 ? cfg.chainIdFilter : allChainIds.slice(0, 2);
  const adminAbi = getAbi("GettersFacet");
  const out = [];
  for (const chainId of selected) {
    const diamondProxy: string = await bridgehub.getZKChain(chainId);
    if (!diamondProxy || diamondProxy === ethers.constants.AddressZero) {
      throw new Error(`Chain ${chainId}: not registered on bridgehub`);
    }
    const getters = new ethers.Contract(diamondProxy, adminAbi, l1Provider);
    const chainAdmin: string = await getters.getAdmin();
    out.push({ chainId, diamondProxy, chainAdmin, l2RpcUrl: "" });
  }
  return out;
}

/**
 * Read the governance-owner address and CTM address from the forked L1 state.
 *
 * On decentralized-governance stage/mainnet ecosystems, `bridgehub.owner()` returns the
 * ProtocolUpgradeHandler proxy (not a simple Ownable2Step `Governance.sol`). That contract
 * has no `.owner()` getter — protocol-ops' two-level Ownable resolution (`upgrade-governance`)
 * therefore fails. In fork mode we bypass that and impersonate the returned address directly,
 * since `anvil --auto-impersonate` lets any address send txs.
 *
 * The CTM is the one registered for the first test chain (all selected chains share the
 * same CTM on mainnet/stage zkOS ecosystems).
 */
async function resolveL1Addresses(
  l1Provider: ethers.providers.JsonRpcProvider,
  bridgehubAddress: string,
  firstChainId: number
): Promise<{ governance: string; chainTypeManager: string }> {
  const bridgehub = new ethers.Contract(bridgehubAddress, getAbi("L1Bridgehub"), l1Provider);
  const governance: string = await bridgehub.owner();
  const chainTypeManager: string = await bridgehub.chainTypeManager(firstChainId);
  if (!chainTypeManager || chainTypeManager === ethers.constants.AddressZero) {
    throw new Error(`No CTM registered for chain ${firstChainId} on bridgehub ${bridgehubAddress}`);
  }
  return { governance, chainTypeManager };
}

async function main(): Promise<void> {
  const anvilManager = new AnvilManager();
  let cleanupUpgradeHarnessInputs: (() => void) | null = null;
  const keepChains = process.env.ANVIL_INTEROP_KEEP_CHAINS === "1";

  // Env-preset mode: drive everything from `permanent-values/<preset>.toml`
  // (multi-CTM, ownable_proxies registry, governance_kind = puh, ...) instead
  // of the synthetic templating below. Set FORK_ENV_PRESET=stage (or
  // testnet/mainnet) to enable.
  const envPreset = process.env.FORK_ENV_PRESET?.trim();
  // L1-only smoke mode: skip L2 fork creation + L2 relay. Useful when L2
  // RPCs aren't available — exercises prepare + governance + per-chain L1
  // upgrade tx only.
  const skipL2 = process.env.FORK_SKIP_L2 === "1";
  // Skip the per-chain upgrade phase entirely. Use when targeted chains are
  // not on the version their CTM upgrades from (e.g. chains lagging several
  // releases behind — `upgradeCutDataBlock[chainVersion]` is empty and
  // `GetDiamondCutData.getDiamondCutData` reverts with `NoLogsFound`).
  // Lets us still reach + validate prepare and governance on the same fork.
  const skipChainUpgrades = process.env.FORK_SKIP_CHAIN_UPGRADES === "1";
  // Release chain bundles: see the header. The arguments are `chain upgrade-bundles`' own.
  const chainBundlesOut = process.env.FORK_CHAIN_BUNDLES_OUT?.trim();
  const chainBundlesArgs = process.argv.slice(2);
  if (chainBundlesOut) {
    if (!envPreset) throw new Error("FORK_CHAIN_BUNDLES_OUT needs FORK_ENV_PRESET");
    if (skipChainUpgrades) throw new Error("FORK_CHAIN_BUNDLES_OUT and FORK_SKIP_CHAIN_UPGRADES=1 exclude each other");
    const set = chainBundlesArgs.find((arg) => /^--(env|l1-rpc-url|out)(=|$)/.test(arg));
    if (set) throw new Error(`${set.split("=")[0]} is set by this script: the env preset, the fork and the out dir`);
  } else if (chainBundlesArgs.length > 0) {
    throw new Error("Arguments are for `chain upgrade-bundles`, which needs FORK_CHAIN_BUNDLES_OUT");
  }
  // A release builds with the default profile; everything else here is a test.
  if (!chainBundlesOut) process.env.FOUNDRY_PROFILE = "anvil-interop";

  try {
    // ── Step 0: Load fork config ─────────────────────────────────
    console.log(`\n=== Step 0: Loading fork config (${elapsed()}) ===\n`);
    const cfg = loadForkConfig(path.join(anvilInteropDir, "config"));
    console.log(`  L1 fork URL:     ${cfg.l1ForkUrl}`);
    if (cfg.l1ForkBlock !== undefined) {
      console.log(`  L1 fork block:   ${cfg.l1ForkBlock}`);
    }
    console.log(`  Bridgehub:       ${cfg.bridgehubAddress}`);
    if (cfg.chainIdFilter.length > 0) {
      console.log(`  Chain ID filter: ${cfg.chainIdFilter.join(", ")}`);
    }

    // ── Step 1: Start forked L1 ──────────────────────────────────
    // Probe the upstream L1 RPC for its real chain ID and fork with it. Using
    // a synthetic 31337 makes NTV.originToken(baseTokenAssetId) revert during
    // per-chain upgrades because the asset's stored originChainId equals
    // the upstream's real chain ID (e.g. Sepolia 11155111) and `originChainId !=
    // block.chainid` routes the lookup down the bridged-token branch. Matching
    // the real chain ID makes the production short-circuit fire correctly.
    console.log(`\n=== Step 1: Starting forked L1 anvil (${elapsed()}) ===\n`);
    const upstreamProvider = createProvider(cfg.l1ForkUrl);
    const upstreamChainId = (await upstreamProvider.getNetwork()).chainId;
    runtimeConfig.l1ChainId = upstreamChainId;
    console.log(`  Upstream L1 chain ID: ${upstreamChainId}`);
    await anvilManager.startChain({
      chainId: upstreamChainId,
      port: allocatePort(0),
      role: "l1",
      forkUrl: cfg.l1ForkUrl,
      forkBlockNumber: cfg.l1ForkBlock,
    });
    const l1Chain = anvilManager.getL1Chain();
    if (!l1Chain) throw new Error("L1 chain failed to start");
    const l1Provider = createProvider(l1Chain.rpcUrl);

    // ── Step 2: Discover chains from forked Bridgehub ────────────
    // Release chain bundles: `chain upgrade-bundles --chains` picks the chains at step 7.
    console.log(`\n=== Step 2: Discovering chains from Bridgehub (${elapsed()}) ===\n`);
    let chains: Awaited<ReturnType<typeof discoverForkChainsL1Only>> = [];
    if (chainBundlesOut) {
      console.log("  Skipped: the chains come from `chain upgrade-bundles --chains`");
    } else {
      chains = skipL2 ? await discoverForkChainsL1Only(l1Provider, cfg) : await discoverForkChains(l1Provider, cfg);
    }
    for (const c of chains) {
      console.log(
        `  Chain ${c.chainId}: diamondProxy=${c.diamondProxy} admin=${c.chainAdmin}` +
          (c.l2RpcUrl ? ` l2Rpc=${c.l2RpcUrl}` : " l2Rpc=<skipped>")
      );
    }

    // ── Step 3: Start forked L2 anvils ───────────────────────────
    if (skipL2 || chainBundlesOut) {
      console.log("\n=== Step 3: Skipped (L1-only mode) ===\n");
    } else {
      console.log(`\n=== Step 3: Starting forked L2 anvils (${elapsed()}) ===\n`);
      for (let i = 0; i < chains.length; i++) {
        const c = chains[i];
        await anvilManager.startChain({
          chainId: c.chainId,
          port: allocatePort(1 + i),
          role: "directSettled",
          forkUrl: c.l2RpcUrl,
        });
      }
    }

    // ── Step 4: Resolve L1 addresses from forked state ───────────
    console.log(`\n=== Step 4: Resolving governance + CTM addresses (${elapsed()}) ===\n`);
    // In env-preset mode the bridgehub may have multiple CTMs (e.g. stage's
    // Era + Atlas), so we don't pin a single CTM here. Step 5 picks them up
    // from `permanent-values/<preset>.toml`'s [[ctm_contracts.ctms]] list, and
    // step 7 groups chains by their on-chain CTM.
    const governance: string = await new ethers.Contract(
      cfg.bridgehubAddress,
      getAbi("L1Bridgehub"),
      l1Provider
    ).owner();
    let chainTypeManager = "";
    if (!envPreset) {
      ({ chainTypeManager } = await resolveL1Addresses(l1Provider, cfg.bridgehubAddress, chains[0].chainId));
    }
    console.log(`  Governance: ${governance}`);
    if (chainTypeManager) console.log(`  CTM:        ${chainTypeManager}`);

    // ── Step 5: Run ecosystem upgrade forge scripts ──────────────
    console.log(`\n=== Step 5: Running the default ecosystem upgrade prepare (${elapsed()}) ===\n`);
    let upgradeChainAddresses = chains.map((c) => ({ chainId: c.chainId, diamondProxy: c.diamondProxy }));

    let prepareDir: string;
    let upgradeHarnessInputsRef: ReturnType<typeof prepareUpgradeHarnessInputs> | null = null;
    if (envPreset) {
      // Real env preset (stage / mainnet / testnet): drive prepare-all from
      // `permanent-values/<preset>.toml` directly. No template, no synthetic
      // upgrade-input — the canonical artifacts already live in the repo.
      const outBaseDir = path.join(anvilInteropDir, "outputs", `fork-upgrade-${envPreset}`);
      fs.rmSync(outBaseDir, { recursive: true, force: true });
      cleanupUpgradeHarnessInputs = () => fs.rmSync(outBaseDir, { recursive: true, force: true });
      const result = await runEcosystemUpgradeScriptsForEnv({
        envName: envPreset,
        rpcUrl: l1Chain.rpcUrl,
        bridgehubAddress: cfg.bridgehubAddress,
        outBaseDir,
        executeBundles: true,
        deployerAddress: process.env.FORK_DEPLOYER_ADDRESS?.trim() || undefined,
      });
      prepareDir = result.prepareOutDir;
    } else {
      const scenario: UpgradeScenario = {
        label: "fork-latest-upgrade",
        stateVersion: "fork",
        targetRoles: ["directSettled"],
      };
      const upgradeHarnessInputs = prepareUpgradeHarnessInputs(scenario, {
        l1Addresses: { bridgehub: cfg.bridgehubAddress },
        ctmAddresses: { chainTypeManager },
      });
      upgradeHarnessInputsRef = upgradeHarnessInputs;
      cleanupUpgradeHarnessInputs = upgradeHarnessInputs.cleanup;
      await runEcosystemUpgradeScripts({
        rpcUrl: l1Chain.rpcUrl,
        upgradeHarnessInputs,
        executeBundles: true,
      });
      prepareDir = path.join(upgradeHarnessInputs.protocolOpsOutDir, "prepare");
    }

    // ── Step 6: Execute governance stages 0/1/2 ──────────────────
    // Direct-impersonate path: `bridgehub.owner()` on stage / mainnet is a
    // ProtocolUpgradeHandler proxy (no `Ownable.owner()`), so `anvil
    // --auto-impersonate` lets us send the governance txs *as* the handler.
    // After folding gov-upgrade.toml into governance.toml (#0dd085d53), this
    // is one TOML, not two.
    console.log(`\n=== Step 6: Executing governance calls (${elapsed()}) ===\n`);
    // env-preset mode emits a merged `ecosystem.toml` at the canonical
    // tracked path (`<env-out>/ecosystem.toml`, one level above `prepare/`).
    // The synthetic harness still writes `governance.toml` inside
    // `prepare/`. Pick whichever exists.
    const envOutDir = path.dirname(prepareDir);
    const govTomlPath = [
      path.join(envOutDir, "ecosystem.toml"),
      path.join(prepareDir, "ecosystem.toml"),
      path.join(prepareDir, "governance.toml"),
    ].find((p) => fs.existsSync(p));
    if (!govTomlPath) {
      throw new Error(`No governance/ecosystem TOML emitted by upgrade-prepare-all under ${prepareDir}`);
    }
    const calls = (readEcosystemOutput(govTomlPath).governance_calls ?? {}) as Record<string, string>;
    if (!calls.stage0_calls) {
      throw new Error(`${path.basename(govTomlPath)} missing governance_calls section: ${govTomlPath}`);
    }
    await executeGovernanceCalls(l1Provider, governance, decodeGovernanceCalls(calls.stage0_calls), "Stage 0");

    // Stage 0 starts the GovernanceUpgradeTimer; stage 1's first call is
    // `checkDeadline()` which reverts unless `block.timestamp >= deadline`.
    // Fast-forward anvil time so stage 1 can proceed without waiting wall-clock.
    await advanceL1TimePastUpgradeDeadline(l1Provider);

    await executeGovernanceCalls(l1Provider, governance, decodeGovernanceCalls(calls.stage1_calls), "Stage 1");
    await executeGovernanceCalls(l1Provider, governance, decodeGovernanceCalls(calls.stage2_calls), "Stage 2");

    // NOTE: skip clearGenesisUpgradeTxHash — real fork state already has the correct value.

    // ── Step 7: Per-chain DefaultChainUpgrade (+ L2 relay if not skipL2) ──
    if (skipChainUpgrades) {
      console.log("\n=== Step 7: Skipped (FORK_SKIP_CHAIN_UPGRADES=1) ===\n");
    } else if (chainBundlesOut) {
      console.log(`\n=== Step 7: Release chain upgrade bundles (${elapsed()}) ===\n`);
      upgradeChainAddresses = await runChainUpgradeBundles({
        l1Provider,
        rpcUrl: l1Chain.rpcUrl,
        bridgehubAddr: cfg.bridgehubAddress,
        envName: envPreset!,
        outDir: path.resolve(chainBundlesOut),
        bundleArgs: chainBundlesArgs,
      });
    } else {
      console.log(`\n=== Step 7: Per-chain DefaultChainUpgrade (${elapsed()}) ===\n`);
      const chainsOutDir = upgradeHarnessInputsRef
        ? path.join(upgradeHarnessInputsRef.protocolOpsOutDir, "chains")
        : path.join(anvilInteropDir, "outputs", `fork-upgrade-${envPreset!}`, "chains");
      if (envPreset) {
        // Multi-CTM-aware path. Groups chains by on-chain CTM and looks up the
        // per-chain upgrade contract addr per CTM from its prepare-output toml.
        await runChainUpgradesPerCtm({
          l1Provider,
          anvilManager,
          bridgehubAddr: cfg.bridgehubAddress,
          upgradeChainAddresses,
          protocolOpsOutDir: chainsOutDir,
          skipL2Relay: skipL2,
        });
      } else {
        await runChainUpgradesAndRelayL2({
          l1Provider,
          anvilManager,
          bridgehubAddr: cfg.bridgehubAddress,
          ctmAddr: chainTypeManager,
          upgradeChainAddresses,
          protocolOpsOutDir: chainsOutDir,
        });
      }
    }

    // ── Step 8: Verify protocol version bump ─────────────────────
    // `verifyProtocolVersions` reads the L1 diamond proxy via `l1Provider` —
    // it doesn't touch any L2 fork, so `skipL2` alone is no reason to skip it.
    // We skip only when the per-chain L1 upgrade tx wasn't broadcast.
    if (skipChainUpgrades) {
      console.log("\n=== Step 8: Skipped protocol-version verify (FORK_SKIP_CHAIN_UPGRADES=1) ===\n");
    } else if (chainBundlesOut) {
      // A chain that is several versions behind takes one cut at a time, so its bundles need not
      // reach the release's version: step 7 checked that each chain's version moved.
      console.log("\n=== Step 8: Protocol versions checked per chain in step 7 ===\n");
    } else {
      console.log(`\n=== Step 8: Verifying protocol versions (${elapsed()}) ===\n`);
      await verifyProtocolVersions(l1Provider, upgradeChainAddresses, readGenesisProtocolVersion().toHexString());
    }

    console.log(`\n=== Fork-mode upgrade test completed successfully! (${elapsed()}) ===\n`);
  } finally {
    // Skip output cleanup so the protocol-ops bundles + ecosystem TOML stay on disk
    // for post-mortem inspection (e.g. when iterating on real-fork failures).
    const keepOutputs = process.env.FORK_KEEP_OUTPUTS === "1";
    if (cleanupUpgradeHarnessInputs && !keepOutputs) cleanupUpgradeHarnessInputs();
    if (!keepChains) {
      await anvilManager.stopAll();
    }
  }
}

main().catch((error) => {
  console.error("Fork-mode upgrade test failed:", error instanceof Error ? error.message : error);
  process.exit(1);
});
