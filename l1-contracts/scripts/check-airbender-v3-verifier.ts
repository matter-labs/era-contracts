/// Checks the imported Airbender v3 L1 verifier artifacts (`deploy-scripts/ctm/airbender-v3/`) and the vendored
/// registry interface (`contracts/vendor/airbender-v3/`) against zksync-airbender at the commit they come from:
///   1. verifier.json, setup.json and IVerificationRegistry.sol are byte-identical to upstream's at that commit, and
///      the latter two have the sha256 verifier.json records;
///   2. upstream's GkrWhirVerifier.sol there has the source sha256 verifier.json records;
///   3. compiling it with the settings verifier.json records yields exactly its creation code and its runtime with
///      the immutables zeroed.
///
/// Usage: yarn check-airbender-v3-verifier
/// Reads upstream from GitHub, or from AIRBENDER_DIR, a local zksync-airbender clone holding the commit. Requires
/// forge, which fetches the recorded solc.

import { execFileSync } from "child_process";
import { createHash } from "crypto";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";

const UPSTREAM_REPO = "matter-labs/zksync-airbender";
// zksync-airbender#612. Re-point to the merge commit once it lands.
const UPSTREAM_COMMIT = "811de37bc703e4a7440fa66a1b41b9dc5fa7d7e0";
const UPSTREAM_DIR = "verifier_evm/generated_contracts/ethproofs_soundcalc/merged";

const ARTIFACTS_DIR = path.join(__dirname, "..", "deploy-scripts", "ctm", "airbender-v3");
const VENDOR_DIR = path.join(__dirname, "..", "contracts", "vendor", "airbender-v3");

interface VerifierJson {
  contract: string;
  source: { path: string; sha256: string };
  interface: { path: string; sha256: string };
  setup: { sha256: string };
  compiler: {
    solc_version: string;
    evm_version: string;
    via_ir: boolean;
    optimizer: boolean;
    optimizer_runs: number;
    cbor_metadata: boolean;
    bytecode_hash: string;
  };
  creation_code: string;
  runtime_code_immutables_zeroed: string;
}

async function fetchUpstream(_file: string): Promise<Buffer> {
  const airbenderDir = process.env.AIRBENDER_DIR;
  if (airbenderDir) {
    return execFileSync("git", ["-C", airbenderDir, "show", `${UPSTREAM_COMMIT}:${UPSTREAM_DIR}/${_file}`]);
  }
  const url = `https://raw.githubusercontent.com/${UPSTREAM_REPO}/${UPSTREAM_COMMIT}/${UPSTREAM_DIR}/${_file}`;
  const response = await fetch(url);
  if (!response.ok) {
    throw new Error(`${url}: HTTP ${response.status}`);
  }
  return Buffer.from(await response.arrayBuffer());
}

function sha256(_data: Buffer): string {
  return createHash("sha256").update(_data).digest("hex");
}

function check(_ok: boolean, _message: string) {
  if (!_ok) {
    console.error(_message);
    process.exit(1);
  }
}

async function main() {
  for (const file of ["verifier.json", "setup.json"]) {
    check(
      (await fetchUpstream(file)).equals(fs.readFileSync(path.join(ARTIFACTS_DIR, file))),
      `${file} differs from ${UPSTREAM_REPO}@${UPSTREAM_COMMIT}:${UPSTREAM_DIR}/${file}`
    );
  }

  const verifier: VerifierJson = JSON.parse(fs.readFileSync(path.join(ARTIFACTS_DIR, "verifier.json"), "utf8"));
  check(
    sha256(fs.readFileSync(path.join(ARTIFACTS_DIR, "setup.json"))) === verifier.setup.sha256,
    "setup.json does not match verifier.json's setup.sha256"
  );

  const source = await fetchUpstream(verifier.source.path);
  const iface = await fetchUpstream(verifier.interface.path);
  const vendored = path.basename(verifier.interface.path);
  check(
    iface.equals(fs.readFileSync(path.join(VENDOR_DIR, vendored))),
    `contracts/vendor/airbender-v3/${vendored} differs from upstream's ${verifier.interface.path}`
  );
  check(
    sha256(iface) === verifier.interface.sha256,
    `${verifier.interface.path} does not match verifier.json's interface.sha256`
  );
  check(
    sha256(source) === verifier.source.sha256,
    `${verifier.source.path} does not match verifier.json's source.sha256`
  );

  const build = fs.mkdtempSync(path.join(os.tmpdir(), "airbender-v3-"));
  process.on("exit", () => fs.rmSync(build, { recursive: true, force: true }));
  const write = (_file: string, _data: Buffer | string) => {
    fs.mkdirSync(path.dirname(path.join(build, _file)), { recursive: true });
    fs.writeFileSync(path.join(build, _file), _data);
  };
  write(verifier.source.path, source);
  write(verifier.interface.path, iface);
  const compiler = verifier.compiler;
  write(
    "foundry.toml",
    `[profile.default]
src = "src"
out = "out"
libs = []
auto_detect_solc = false
solc_version = "${compiler.solc_version}"
evm_version = "${compiler.evm_version}"
via_ir = ${compiler.via_ir}
optimizer = ${compiler.optimizer}
optimizer_runs = ${compiler.optimizer_runs}
cbor_metadata = ${compiler.cbor_metadata}
bytecode_hash = "${compiler.bytecode_hash}"
`
  );
  execFileSync("forge", ["build", "--quiet"], {
    cwd: build,
    env: { ...process.env, FOUNDRY_PROFILE: "default" },
    stdio: "inherit",
  });

  const builtPath = path.join(build, "out", path.basename(verifier.source.path), `${verifier.contract}.json`);
  const built = JSON.parse(fs.readFileSync(builtPath, "utf8"));
  check(
    built.bytecode.object === verifier.creation_code,
    "the rebuilt creation code differs from verifier.json's creation_code"
  );
  check(
    built.deployedBytecode.object === verifier.runtime_code_immutables_zeroed,
    "the rebuilt runtime differs from verifier.json's runtime_code_immutables_zeroed"
  );
  console.log(
    `verifier.json and setup.json are ${UPSTREAM_REPO}@${UPSTREAM_COMMIT}'s, and its source rebuilds to them.`
  );
}

main().catch((error) => {
  console.error(error);
  process.exit(1);
});
