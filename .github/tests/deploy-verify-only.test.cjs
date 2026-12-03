const assert = require("node:assert/strict");
const { readFileSync, writeFileSync, mkdtempSync, mkdirSync, rmSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const { spawnSync } = require("node:child_process");
const { test } = require("node:test");
const YAML = require("yaml");

const workflow = YAML.parse(readFileSync(join(__dirname, "../workflows/deploy-ecosystem-upgrade.yaml"), "utf8"));
const steps = workflow.jobs.deploy.steps;
const verification = steps.find((step) => step.name === "Verify contracts on Etherscan");

test("verification-only mode cannot load signing keys, broadcast, or overwrite receipts", () => {
  assert.equal(workflow.on.workflow_dispatch.inputs.verify_only.default, false);
  for (const name of [
    "Select + mask RPC and deployer key (L1 from the bundle)",
    "Broadcast deployer bundles to L1",
    "Initialize or restore the deployment receipt journal",
  ]) {
    assert.equal(steps.find((step) => step.name === name).if, "${{ !inputs.verify_only }}");
  }
  assert.equal(
    steps.find((step) => step.name === "Upload transactions.txt + executed log").if,
    "${{ always() && !inputs.verify_only }}"
  );
  assert.equal(verification["continue-on-error"], "${{ !inputs.verify_only }}");
  const network = steps.find((step) => step.name === "Select Etherscan network for verification only");
  assert.equal(network.if, "${{ inputs.verify_only }}");
  assert.doesNotMatch(network.run, /DEPLOYER_PK|PRIVATE_KEY|upgrade-broadcast/);
});

function runVerification(log, key, { forge = ":", env = {} } = {}) {
  const directory = mkdtempSync(join(tmpdir(), "verify-only-test-"));
  try {
    if (log !== null) writeFileSync(join(directory, "extra-verification-logs.txt"), log);
    mkdirSync(join(directory, "l1-contracts"));
    // No Etherscan: forge is a stub, and sleep is stubbed so retries return at once.
    return spawnSync("bash", ["-c", `forge() { ${forge}; }\nsleep() { :; }\n` + verification.run], {
      encoding: "utf8",
      cwd: join(directory, "l1-contracts"),
      env: { ...process.env, ETHERSCAN_API_KEY: key, ETHERSCAN_CHAIN: "mainnet", DEPLOY_BUNDLE_DIR: directory, ...env },
    });
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

test("missing key, missing log, and empty verification list fail closed", () => {
  for (const [log, key] of [
    ["forge verify-contract good Example\n", ""],
    [null, "test-placeholder"],
    ["", "test-placeholder"],
  ]) {
    assert.equal(runVerification(log, key).status, 1);
  }
});

// Without these two guards a verification-only run would pass with contracts left unverified.
test("a failed verification fails the step", () => {
  const log = "forge verify-contract 0x1 Good\nforge verify-contract 0x2 Bad\n";
  assert.equal(runVerification(log, "test-placeholder", { forge: '[[ "$*" != *Bad* ]]' }).status, 1);
});

test("only a forge-script bundle may come without a verification log", () => {
  for (const kind of ["verifier-only", "prepare-all", ""]) {
    assert.equal(runVerification(null, "test-placeholder", { env: { UPGRADE_KIND: kind } }).status, 1, kind);
  }
  assert.equal(runVerification(null, "test-placeholder", { env: { UPGRADE_KIND: "forge-script" } }).status, 0);
});

test("the deployer key never reaches $GITHUB_ENV, and only the select and broadcast steps read it", () => {
  for (const step of steps.filter((step) => step.run)) {
    assert.doesNotMatch(step.run, /DEPLOYER_PK/, step.name);
    assert.doesNotMatch(step.run, /echo\s+"[A-Z_]+=\$pk"/, step.name);
  }
  const readers = steps
    .filter((step) => Object.values(step.env ?? {}).some((value) => String(value).includes("DEPLOYER_PRIVATE_KEY")))
    .map((step) => step.name);
  assert.deepEqual(readers, [
    "Select + mask RPC and deployer key (L1 from the bundle)",
    "Broadcast deployer bundles to L1",
  ]);
});

test("run scripts take dispatch inputs through env, never by expression expansion", () => {
  for (const step of steps.filter((step) => step.run)) {
    assert.doesNotMatch(step.run, /\$\{\{\s*inputs\./, step.name);
  }
});
