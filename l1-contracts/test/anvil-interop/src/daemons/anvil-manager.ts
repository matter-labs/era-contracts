import { spawn, execSync } from "child_process";
import type { providers } from "ethers";
import * as fs from "fs";
import * as path from "path";
import { AMSTERDAM_L1_BLOCK_GAS_LIMIT } from "../core/const";
import { L1_GAS_RULES } from "../core/glamsterdam-gas";
import type { AnvilChain } from "../core/types";
import { waitForChainReady, formatChainInfo, createProvider } from "../core/utils";
import { assertAmsterdamL1, resolveAmsterdamAnvilBinary, writeAmsterdamStateDump } from "./amsterdam-l1";

export class AnvilManager {
  private chains: Map<number, AnvilChain> = new Map();

  /**
   * Kill any existing process listening on the given port.
   * Prevents stale anvil instances (e.g. from KEEP_CHAINS=1) from poisoning a fresh run.
   */
  private killProcessOnPort(port: number): void {
    try {
      const output = execSync(`lsof -ti :${port}`, { encoding: "utf-8" }).trim();
      if (output) {
        const pids = output
          .split("\n")
          .map((p) => p.trim())
          .filter(Boolean);
        for (const pid of pids) {
          try {
            process.kill(Number(pid), "SIGKILL");
          } catch {
            // Process may have already exited
          }
        }
        console.log(`   Killed stale process(es) on port ${port}: ${pids.join(", ")}`);
      }
    } catch {
      // lsof exits non-zero when no process is found — that's fine
    }
  }

  private resolveAnvilBinary(): string {
    const envBinary = process.env.ANVIL_BIN?.trim();
    if (envBinary) {
      return envBinary;
    }

    const homeDir = process.env.HOME;
    const knownPaths = [
      homeDir ? path.join(homeDir, ".foundry/bin/anvil") : "",
      "/opt/homebrew/bin/anvil",
      "/usr/local/bin/anvil",
    ];

    for (const binaryPath of knownPaths) {
      if (binaryPath && fs.existsSync(binaryPath)) {
        return binaryPath;
      }
    }

    return "anvil";
  }

  async startChain(
    config: Omit<AnvilChain, "rpcUrl" | "process"> & {
      blockTime?: number;
      timestamp?: number;
      dumpStatePath?: string;
      loadStatePath?: string;
      forkUrl?: string;
      forkBlockNumber?: number;
    }
  ): Promise<void> {
    const { chainId, port, role, blockTime, timestamp, dumpStatePath, loadStatePath, forkUrl, forkBlockNumber } =
      config;
    if (loadStatePath && forkUrl) {
      throw new Error(`Chain ${chainId}: loadStatePath and forkUrl are mutually exclusive`);
    }
    const isL1 = role === "l1";
    const amsterdamL1 = isL1 && L1_GAS_RULES === "amsterdam";
    if (amsterdamL1 && dumpStatePath) {
      throw new Error("L1_GAS_RULES=amsterdam is a measurement mode: chain states are dumped by the pinned anvil");
    }
    const rpcUrl = `http://127.0.0.1:${port}`;

    // Kill any stale process (e.g. from a previous KEEP_CHAINS run) on this port
    this.killProcessOnPort(port);

    console.log(`🚀 Starting ${formatChainInfo(chainId, port, isL1)}...`);
    const anvilBinary = amsterdamL1 ? resolveAmsterdamAnvilBinary() : this.resolveAnvilBinary();

    // Log resolved binary for debugging CI issues
    const binaryExists = fs.existsSync(anvilBinary);
    console.log(`   anvil binary: ${anvilBinary} (exists: ${binaryExists})`);
    if (!binaryExists && anvilBinary !== "anvil") {
      console.error(`❌ Anvil binary not found at ${anvilBinary}`);
    }

    const homeDir = process.env.HOME;
    const foundryBinPath = homeDir ? path.join(homeDir, ".foundry/bin") : "";
    const enrichedPath = foundryBinPath ? `${foundryBinPath}:${process.env.PATH || ""}` : process.env.PATH;

    // Interval mining is required so the interop relayers keep progressing. It is not what
    // paces the suite, though: 0.2s blocks moved it by ~5%, because the specs wait on receipts
    // rather than on blocks — see createProvider in core/utils.ts for what actually cost the time.
    const effectiveBlockTime = blockTime ?? 1;
    const args = [
      "--port",
      port.toString(),
      "--chain-id",
      chainId.toString(),
      "--accounts",
      "10",
      "--balance",
      "10000",
      "--gas-limit",
      // 100M accommodates the L2 genesis upgrade.
      amsterdamL1 ? AMSTERDAM_L1_BLOCK_GAS_LIMIT.toString() : "100000000",
      // Pin the base fee to zero: EIP-1559's multiplicative update keeps zero at zero forever, so
      // `eth_gasPrice` (and with it every broadcast tx's effective gas price) is a constant suggested
      // tip. A live, block-height-dependent gas price leaks into governance operation calldata and
      // into canonical priority-tx hashes (via `_deriveL2GasPrice(tx.gasprice, ..)`), which makes the
      // generated chain state depend on wall-clock block timing and breaks state-generation determinism.
      "--block-base-fee-per-gas",
      "0",
      "--auto-impersonate", // Allow impersonating any address without signatures
      ...(amsterdamL1 ? ["--hardfork", "amsterdam"] : []),
    ];

    // Enable step-level tracing when running in coverage mode.
    // This is required for debug_traceTransaction to return non-empty structLogs.
    if (process.env.ANVIL_COVERAGE_MODE === "1") {
      args.push("--steps-tracing");
    }

    if (effectiveBlockTime > 0) {
      args.push("--block-time", effectiveBlockTime.toString());
    }

    if (timestamp !== undefined) {
      args.push("--timestamp", timestamp.toString());
    }

    if (dumpStatePath) {
      args.push("--dump-state", dumpStatePath);
    }

    const amsterdamStatePath = amsterdamL1 && loadStatePath ? writeAmsterdamStateDump(loadStatePath, port) : undefined;
    if (loadStatePath) {
      args.push("--load-state", amsterdamStatePath ?? loadStatePath);
    }

    if (forkUrl) {
      args.push("--fork-url", forkUrl);
      if (forkBlockNumber !== undefined) {
        args.push("--fork-block-number", forkBlockNumber.toString());
      }
    }

    // Use pipe for stderr to capture error output, ignore stdin/stdout for detach
    const childProcess = spawn(anvilBinary, args, {
      stdio: ["ignore", "ignore", "pipe"],
      detached: true, // Detach from parent process
      env: {
        ...process.env,
        PATH: enrichedPath,
        ...(amsterdamL1 ? { FOUNDRY_DISABLE_NIGHTLY_WARNING: "1" } : {}),
      },
    });

    // Collect stderr output for diagnostics
    let stderrOutput = "";
    if (childProcess.stderr) {
      childProcess.stderr.on("data", (data: Buffer) => {
        stderrOutput += data.toString();
      });
    }

    // Track early exit
    let exitCode: number | null = null;
    childProcess.once("exit", (code) => {
      exitCode = code;
    });

    await new Promise<void>((resolve, reject) => {
      childProcess.once("spawn", resolve);
      childProcess.once("error", (error) => {
        reject(new Error(`Failed to spawn anvil (${anvilBinary}): ${error.message}`));
      });
    });

    // Unref the process so the parent can exit while child continues
    childProcess.unref();

    const chain: AnvilChain = {
      chainId,
      port,
      role,
      rpcUrl,
      process: childProcess,
    };

    this.chains.set(chainId, chain);

    const isReady = await waitForChainReady(rpcUrl);
    if (!isReady) {
      // Log diagnostics to help debug CI failures
      if (exitCode !== null) {
        console.error(`   anvil process exited early with code ${exitCode}`);
      }
      if (stderrOutput) {
        console.error(`   anvil stderr: ${stderrOutput.trim()}`);
      }
      console.error(`   anvil command: ${anvilBinary} ${args.join(" ")}`);
      throw new Error(`Failed to start ${formatChainInfo(chainId, port, isL1)}`);
    }
    if (amsterdamStatePath) {
      fs.rmSync(amsterdamStatePath);
    }
    if (loadStatePath) {
      // Anvil resumes a loaded chain's clock at its last block, minutes after 1970 in the fixtures
      // (setup-and-dump-state.ts), and committing a batch subtracts 30 days from the L1's (`Committer`).
      await createProvider(rpcUrl).send("anvil_setTime", [Math.floor(Date.now() / 1000)]);
    }
    if (amsterdamL1) {
      await assertAmsterdamL1(createProvider(rpcUrl), anvilBinary);
    }

    console.log(`✅ ${formatChainInfo(chainId, port, isL1)} started successfully`);
  }

  async stopChain(chainId: number): Promise<void> {
    const chain = this.chains.get(chainId);
    if (!chain || !chain.process) {
      console.warn(`⚠️  No process found for chain ${chainId}`);
      return;
    }

    console.log(`🛑 Stopping chain ${chainId}...`);

    return new Promise((resolve) => {
      if (chain.process) {
        chain.process.on("exit", () => {
          console.log(`✅ Chain ${chainId} stopped`);
          resolve();
        });

        chain.process.kill("SIGTERM");

        setTimeout(() => {
          if (chain.process && !chain.process.killed) {
            console.log(`   Force killing chain ${chainId}...`);
            chain.process.kill("SIGKILL");
          }
          resolve();
        }, 5000);
      } else {
        resolve();
      }
    });
  }

  async stopAll(): Promise<void> {
    console.log("🛑 Stopping all Anvil chains...");
    const stopPromises = Array.from(this.chains.keys()).map((chainId) => this.stopChain(chainId));
    await Promise.all(stopPromises);
    this.chains.clear();

    console.log("✅ All chains stopped");
  }

  getProvider(chainId: number): providers.JsonRpcProvider {
    const chain = this.chains.get(chainId);
    if (!chain) {
      throw new Error(`Chain ${chainId} not found`);
    }
    return createProvider(chain.rpcUrl);
  }

  getL1Chain(): AnvilChain | undefined {
    return Array.from(this.chains.values()).find((chain) => chain.role === "l1");
  }

  getL2Chains(): AnvilChain[] {
    return Array.from(this.chains.values()).filter((chain) => chain.role !== "l1");
  }
}
