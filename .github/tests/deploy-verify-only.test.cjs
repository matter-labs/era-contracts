// Tests for `.github/workflows/deploy-ecosystem-upgrade.yaml`: which job may read a deployer key,
// what the provenance gate accepts, and that bundle text is parsed, never evaluated. Steps run
// here with stubs for forge, curl and protocol_ops; nothing touches a network or a key.
const assert = require("node:assert/strict");
const {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} = require("node:fs");
const { tmpdir } = require("node:os");
const { createRequire } = require("node:module");
const { join } = require("node:path");
const { spawnSync } = require("node:child_process");
const { test } = require("node:test");
const YAML = require("yaml");

const workflowsDir = join(__dirname, "../workflows");
const readWorkflow = (name) => YAML.parse(readFileSync(join(workflowsDir, name), "utf8"));
const workflow = readWorkflow("deploy-ecosystem-upgrade.yaml");
const { resolve, deploy, check, etherscan } = workflow.jobs;
const stepOf = (job, name) => {
  const step = job.steps.find((s) => s.name === name);
  assert.ok(step, `no step '${name}'`);
  return step;
};

const A1 = "0x1111111111111111111111111111111111111111";
const A2 = "0x2222222222222222222222222222222222222222";
const A3 = "0x3333333333333333333333333333333333333333";
const SHA_A = "a".repeat(40);
const SHA_B = "b".repeat(40);

function withDir(prefix, body) {
  const directory = mkdtempSync(join(tmpdir(), prefix));
  try {
    return body(directory);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

function runStep(step, { env = {}, cwd, prelude = "" } = {}) {
  return spawnSync("bash", ["-c", `${prelude}\n${step.run}`], {
    encoding: "utf8",
    cwd,
    env: { ...process.env, ...env },
  });
}

// ─── Which job holds what ─────────────────────────────────────────────────────

test("only the deploy job can sign, with the KMS key of the bundle's L1's environment", () => {
  assert.doesNotMatch(readFileSync(join(workflowsDir, "deploy-ecosystem-upgrade.yaml"), "utf8"), /PRIVATE_KEY/);
  assert.doesNotMatch(JSON.stringify(resolve), /secrets\./, "resolve reads no secret");
  assert.equal(
    deploy.environment,
    "${{ needs.resolve.outputs.l1_network == 'mainnet' && 'deploy-mainnet' || 'deploy-sepolia' }}"
  );
  // GCP grants the key to this job's OIDC token, so no other job may request one.
  assert.equal(workflow.permissions["id-token"], undefined);
  for (const [name, job] of Object.entries(workflow.jobs)) {
    assert.equal(job.permissions?.["id-token"], name === "deploy" ? "write" : undefined, name);
    if (name !== "deploy") assert.doesNotMatch(JSON.stringify(job), /GCP|KMS/, name);
  }
  const auth = stepOf(deploy, "Authenticate to GCP for the deployer KMS key");
  assert.deepEqual(auth.with, {
    workload_identity_provider: "${{ vars.GCP_WORKLOAD_IDENTITY_PROVIDER }}",
    service_account: "${{ vars.GCP_SERVICE_ACCOUNT }}",
  });
  const readers = deploy.steps.filter((s) => JSON.stringify(s.env ?? {}).includes("DEPLOYER_GCP_KMS_KEY"));
  assert.deepEqual(
    readers.map((s) => s.name),
    ["Broadcast deployer bundles to L1"]
  );
  assert.equal(readers[0].env.DEPLOYER_GCP_KMS_KEY, "${{ vars.DEPLOYER_GCP_KMS_KEY }}");
  // Authentication comes right before the broadcast, after every check that needs no key.
  const names = deploy.steps.map((s) => s.name);
  assert.equal(names.indexOf(auth.name) + 1, names.indexOf("Broadcast deployer bundles to L1"));
});

// A computed name (`secrets[...]`, or `toJSON(secrets)`) makes GitHub send the runner every
// repository and organization secret. Comments are not part of the parsed workflow.
test("no workflow computes a secret's name", () => {
  for (const name of readdirSync(workflowsDir).filter((f) => /\.ya?ml$/.test(f))) {
    const text = JSON.stringify(readWorkflow(name));
    assert.doesNotMatch(text, /secrets\s*\[/, name);
    assert.doesNotMatch(text, /toJSON\(\s*secrets\s*\)/, name);
  }
});

test("the deploy job refuses a re-run or a bot, before it downloads anything", () => {
  const step = deploy.steps[0];
  assert.equal(step.name, "Refuse a re-run, or a run a bot started");
  const run = (env) =>
    runStep(step, {
      env: {
        GITHUB_RUN_ATTEMPT: "1",
        GITHUB_RUN_ID: "30",
        GITHUB_ACTOR: "alice",
        GITHUB_TRIGGERING_ACTOR: "alice",
        ...env,
      },
    });
  assert.equal(run({}).status, 0);
  const rerun = run({ GITHUB_RUN_ATTEMPT: "2" });
  assert.equal(rerun.status, 1);
  assert.match(rerun.stdout, /resume_deploy_run_id=30/);
  assert.equal(run({ GITHUB_TRIGGERING_ACTOR: "github-actions[bot]" }).status, 1);
  assert.equal(run({ GITHUB_ACTOR: "matterlabs-bots[bot]" }).status, 1);
  assert.equal(run({ GITHUB_TRIGGERING_ACTOR: "" }).status, 1);
});

test("the deploy job installs, builds and checks out nothing", () => {
  for (const step of deploy.steps) {
    if (step.uses) {
      assert.match(
        step.uses,
        /^(actions\/(download|upload)-artifact|google-github-actions\/auth)@[0-9a-f]{40}$/,
        step.name
      );
    }
    if (step.run) assert.doesNotMatch(step.run, /\b(yarn|npm|npx|cargo|forge|cast|rustup|git)\b/, step.name);
  }
});

test("verification-only mode skips the deploy job and fails on verification errors", () => {
  assert.equal(workflow.on.workflow_dispatch.inputs.verify_only.default, false);
  assert.equal(deploy.if, "${{ !inputs.verify_only }}");
  for (const name of [
    "Download the prior deploy receipt journal",
    "Initialize or restore the deployment receipt journal",
    "Upload the receipt journal for the deploy job",
  ]) {
    assert.match(stepOf(resolve, name).if, /^\$\{\{ !inputs\.verify_only( |\}\})/, name);
  }
  assert.equal(stepOf(deploy, "Upload transactions.txt + executed log").if, "${{ always() }}");
  assert.equal(etherscan["continue-on-error"], "${{ !inputs.verify_only }}");
  assert.match(etherscan.if, /inputs\.verify_only \|\| needs\.deploy\.result == 'success'/);
});

test("actions are pinned, checkouts keep no credentials, and scripts take values through env", () => {
  for (const [name, job] of Object.entries(workflow.jobs)) {
    for (const step of job.steps) {
      if (step.uses && !step.uses.startsWith("./")) assert.match(step.uses, /@[0-9a-f]{40}$/, `${name}: ${step.uses}`);
      if (step.uses?.startsWith("actions/checkout@")) assert.equal(step.with["persist-credentials"], false, name);
      if (step.run) assert.doesNotMatch(step.run, /\$\{\{/, `${name}: ${step.name}`);
    }
  }
});

test("generation reads no deployer key and no typed RPC, and needs the deployer address", () => {
  const generate = readFileSync(join(workflowsDir, "generate-ecosystem-upgrade-calldata.yaml"), "utf8");
  assert.doesNotMatch(generate, /secrets\.DEPLOYER_PRIVATE_KEY/);
  const inputs = YAML.parse(generate).on.workflow_dispatch.inputs;
  assert.equal(inputs.l1_rpc_url, undefined);
  assert.equal(inputs.deployer_address.required, true);
  assert.equal(existsSync(join(workflowsDir, "execute-deployer-safe-bundles.yaml")), false);
});

test("every workflow declares its token permissions", () => {
  for (const name of readdirSync(workflowsDir).filter((f) => f.endsWith(".yaml"))) {
    const parsed = readWorkflow(name);
    const jobs = Object.values(parsed.jobs ?? {});
    assert.ok(parsed.permissions || jobs.every((job) => job.permissions || job.uses), name);
  }
});

// ─── The provenance gate ──────────────────────────────────────────────────────

const GENERATION = ".github/workflows/generate-ecosystem-upgrade-calldata.yaml";
const DEPLOY = ".github/workflows/deploy-ecosystem-upgrade.yaml";
const gateScript = resolve.steps[0].with.script;
const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor;

test("generation and deploy accept only a full governance SHA on the upstream release branch", async (t) => {
  const { regen } = readWorkflow("generate-ecosystem-upgrade-calldata.yaml").jobs;
  const check = stepOf(regen, "Check the governance commit");
  const checkout = stepOf(regen, "Checkout zk-governance at the reviewed commit");
  assert.ok(regen.steps.indexOf(check) < regen.steps.indexOf(checkout));
  assert.equal(check.env.ZK_GOVERNANCE_COMMIT, "${{ inputs.zk_governance_commit }}");
  assert.equal(checkout.with.ref, check.env.ZK_GOVERNANCE_COMMIT);

  const dir = mkdtempSync(join(tmpdir(), "governance-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const workspaceRequire = createRequire(join(workflowsDir, "../../package.json"));
  for (const step of [check, stepOf(resolve, "Check the governance commit")]) {
    const script = new AsyncFunction("github", "process", "require", step.with.script);
    const run = (sha, compare) => {
      writeFileSync(join(dir, "bundle-metadata.json"), JSON.stringify({ zk_governance_commit: sha }));
      const env = step === check ? { ZK_GOVERNANCE_COMMIT: sha } : { DEPLOY_BUNDLE_DIR: dir };
      return script({ rest: { repos: { compareCommitsWithBasehead: compare } } }, { env }, workspaceRequire);
    };
    for (const invalid of ["master", SHA_A.slice(0, 7), SHA_A.toUpperCase(), SHA_A + "\n", undefined, [SHA_A]]) {
      await assert.rejects(run(invalid), /full lowercase commit SHA/);
    }
    let compared = false;
    await run(SHA_A, async ({ owner, repo, basehead }) => {
      assert.equal(`${owner}/${repo}`, checkout.with.repository);
      assert.equal(basehead, `${SHA_A}...master`);
      compared = true;
      return { data: { merge_base_commit: { sha: SHA_A } } };
    });
    assert.ok(compared);
    const diverged = async () => ({ data: { merge_base_commit: { sha: SHA_A } } });
    await assert.rejects(run(SHA_B, diverged), /not on zk-governance/);
    const unavailable = async () => {
      throw new Error("comparison unavailable");
    };
    await assert.rejects(run(SHA_A, unavailable), /comparison unavailable/);
  }
});

async function runGate({ env = {}, runs = {}, jobs, diff, reviews = [] } = {}) {
  const generation = {
    path: GENERATION,
    event: "workflow_dispatch",
    conclusion: "success",
    head_sha: SHA_A,
    head_branch: "release/x",
    html_url: "https://github.com/o/r/actions/runs/10",
    actor: { type: "User", login: "bob" },
    triggering_actor: { type: "User", login: "carol" },
    ...runs[10],
  };
  const allRuns = { ...runs, 10: generation };
  const failures = [];
  const exported = {};
  const github = {
    rest: {
      actions: {
        getWorkflowRun: async ({ run_id }) => {
          if (!allRuns[run_id]) throw new Error(`Not Found: run ${run_id}`);
          return { data: allRuns[run_id] };
        },
        listJobsForWorkflowRun: Symbol("listJobsForWorkflowRun"),
        getReviewsForRun: async () => ({ data: reviews }),
      },
      repos: {
        compareCommitsWithBasehead: async ({ basehead }) => {
          assert.ok(diff, `unexpected compare ${basehead}`);
          return { data: diff };
        },
      },
    },
    paginate: async () => jobs ?? [{ id: 1, name: "verify-bundle-handoff", conclusion: "success", html_url: "u" }],
  };
  const core = {
    setFailed: (message) => failures.push(message),
    exportVariable: (name, value) => (exported[name] = value),
    info: () => {},
  };
  const context = { repo: { owner: "o", repo: "r" } };
  const fakeProcess = {
    env: {
      GENERATE_RUN_ID: "10",
      RESUME_DEPLOY_RUN_ID: "",
      VERIFY_ONLY: "false",
      RUN_VERIFY: "true",
      GITHUB_RUN_ATTEMPT: "1",
      GITHUB_SHA: SHA_A,
      GITHUB_REF_NAME: "release/x",
      GITHUB_ACTOR: "alice",
      GITHUB_TRIGGERING_ACTOR: "alice",
      ...env,
    },
  };
  await new AsyncFunction("github", "context", "core", "process", gateScript)(github, context, core, fakeProcess);
  return { failure: failures.join("\n"), exported };
}

const outputsOnly = {
  status: "ahead",
  total_commits: 1,
  files: [{ filename: "l1-contracts/upgrade-envs/v0.33.0-atomic-interop/output/mainnet/ecosystem.toml" }],
};

test("a generation run of this commit passes the gate", async () => {
  const { failure, exported } = await runGate();
  assert.equal(failure, "");
  assert.equal(exported.GENERATE_HEAD_SHA, SHA_A);
  assert.equal(exported.GENERATE_RUN_URL, "https://github.com/o/r/actions/runs/10");
  assert.equal(exported.GENERATE_ACTOR, "bob");
  assert.equal(exported.GENERATE_TRIGGERING_ACTOR, "carol");
});

test("both the original and triggering generation actors must be people", async () => {
  for (const field of ["actor", "triggering_actor"]) {
    for (const actor of [
      null,
      { type: "Bot", login: "bot" },
      { type: "User", login: "actions[bot]" },
      { type: "User" },
    ]) {
      const { failure } = await runGate({ runs: { 10: { [field]: actor } } });
      assert.match(failure, /generation run 10 must be dispatched and re-run by a person/, field);
    }
  }
});

test("only verification may use a different branch and the commit check still applies", async () => {
  const env = { GITHUB_REF_NAME: "historical", VERIFY_ONLY: "true" };
  assert.equal((await runGate({ env })).failure, "");
  assert.match((await runGate({ env: { ...env, VERIFY_ONLY: "false" } })).failure, /Generate on the branch/);
  const changed = await runGate({ env: { ...env, GITHUB_SHA: SHA_B }, diff: { status: "diverged" } });
  assert.match(changed.failure, /not an ancestor/);
});

test("commits after the generation commit may only add generated outputs", async () => {
  assert.equal((await runGate({ env: { GITHUB_SHA: SHA_B }, diff: outputsOnly })).failure, "");
  const outputFile = (i) => ({ filename: `l1-contracts/upgrade-envs/x/output/${i}` });
  for (const [label, diff, reason] of [
    [
      "a code change",
      { ...outputsOnly, files: [...outputsOnly.files, { filename: "protocol-ops/src/main.rs" }] },
      /change more than generated outputs.*protocol-ops\/src\/main\.rs/,
    ],
    [
      "a rename out of outputs",
      { ...outputsOnly, files: [{ ...outputFile("a"), previous_filename: ".github/workflows/x.yaml" }] },
      /change more than generated outputs/,
    ],
    [
      "a workflow edit",
      { ...outputsOnly, files: [{ filename: ".github/workflows/deploy-ecosystem-upgrade.yaml" }] },
      /change more than generated outputs/,
    ],
    ["a diverged commit", { status: "diverged", files: [] }, /not an ancestor/],
    ["a commit behind the generation", { status: "behind", files: [] }, /not an ancestor/],
    [
      "a truncated file list",
      { status: "ahead", files: Array.from({ length: 300 }, (_, i) => outputFile(i)) },
      /too many files/,
    ],
  ]) {
    const { failure } = await runGate({ env: { GITHUB_SHA: SHA_B }, diff });
    assert.match(failure, reason, label);
  }
});

test("only a successful, proven generation run is accepted", async () => {
  const generation = (fields) => ({ runs: { 10: fields } });
  for (const [options, reason] of [
    [generation({ path: DEPLOY }), /expected .*generate-ecosystem-upgrade-calldata/],
    [generation({ event: "push" }), /successful workflow_dispatch run/],
    [generation({ conclusion: "failure" }), /successful workflow_dispatch run/],
    [generation({ head_branch: "vg/other" }), /ran on 'vg\/other', this deploy on 'release\/x'/],
    [{ env: { GITHUB_REF_NAME: "deploy/x" } }, /Generate on the branch you deploy from/],
    [{ jobs: [] }, /no single successful verify-bundle-handoff/],
    [
      { jobs: [{ id: 1, name: "verify-bundle-handoff", conclusion: "failure" }] },
      /no single successful verify-bundle-handoff/,
    ],
    [{ env: { GENERATE_RUN_ID: "10a" } }, /generate_run_id must be a positive integer/],
    [{ env: { GENERATE_RUN_ID: "11" } }, /Not Found/],
  ]) {
    assert.match((await runGate(options)).failure, reason, JSON.stringify(options));
  }
});

test("a person dispatches, once, and verify-only runs restore nothing", async () => {
  for (const [env, reason] of [
    [{ GITHUB_ACTOR: "matterlabs-bots[bot]" }, /a person must dispatch/],
    [{ GITHUB_TRIGGERING_ACTOR: "github-actions[bot]" }, /a person must dispatch/],
    [{ GITHUB_ACTOR: "" }, /a person must dispatch/],
    [{ GITHUB_RUN_ATTEMPT: "2" }, /Do not re-run/],
    [{ VERIFY_ONLY: "true", RESUME_DEPLOY_RUN_ID: "20" }, /verify_only requires/],
    [{ VERIFY_ONLY: "true", RUN_VERIFY: "false" }, /verify_only requires/],
  ]) {
    assert.match((await runGate({ env })).failure, reason, JSON.stringify(env));
  }
});

test("a resumed journal comes from a deploy run a reviewer approved", async () => {
  const resumeRun = { path: DEPLOY, event: "workflow_dispatch", html_url: "https://github.com/o/r/actions/runs/20" };
  const resume = (reviews, run = resumeRun) =>
    runGate({ env: { RESUME_DEPLOY_RUN_ID: "20" }, runs: { 20: run }, reviews });
  const review = (state, ...names) => ({ state, environments: names.map((name) => ({ name })) });

  const ok = await resume([review("approved", "deploy-mainnet")]);
  assert.equal(ok.failure, "");
  assert.equal(ok.exported.RESUME_RUN_URL, resumeRun.html_url);
  assert.equal(ok.exported.RESUME_APPROVED_ENVIRONMENTS, "deploy-mainnet");

  assert.match((await resume([])).failure, /no approved deploy job/);
  assert.match((await resume([review("rejected", "deploy-mainnet")])).failure, /no approved deploy job/);
  assert.match((await resume([review("approved", "copilot")])).failure, /no approved deploy job/);
  assert.match((await resume([], { ...resumeRun, path: GENERATION })).failure, /must be a workflow_dispatch run of/);
});

test("the resume run's approved environment must be this run's", () => {
  const network = stepOf(resolve, "Select the L1 (and so the deploy environment) from the bundle");
  withDir("network-test-", (directory) => {
    const meta = (chainId, deployer = A1) =>
      writeFileSync(
        join(directory, "bundle-metadata.json"),
        JSON.stringify({ l1: { chain_id: chainId }, deployer_address: deployer })
      );
    const run = (env) => {
      const output = join(directory, "out");
      writeFileSync(output, "");
      const result = runStep(network, {
        env: { DEPLOY_BUNDLE_DIR: directory, GITHUB_OUTPUT: output, ENVIRONMENT: "mainnet", ...env },
      });
      return { ...result, output: readFileSync(output, "utf8") };
    };
    meta(1);
    const plain = run({});
    assert.equal(plain.status, 0, plain.stdout + plain.stderr);
    assert.match(plain.output, /^l1_network=mainnet$/m);
    assert.match(plain.output, new RegExp(`^deployer_address=${A1}$`, "m"));
    assert.equal(run({ RESUME_APPROVED_ENVIRONMENTS: "deploy-mainnet" }).status, 0);
    const other = run({ RESUME_APPROVED_ENVIRONMENTS: "deploy-sepolia" });
    assert.equal(other.status, 1);
    assert.match(other.stdout, /approved for deploy-sepolia, not deploy-mainnet/);
    meta(5);
    assert.equal(run({}).status, 1);
    meta(1, "0x12");
    assert.equal(run({}).status, 1);
  });
});

// ─── What the environment reviewer sees ─────────────────────────────────────

function runSummary(change = () => {}) {
  return withDir("summary-test-", (directory) => {
    const prepare = join(directory, "prepare");
    mkdirSync(prepare, { recursive: true });
    const bundle = {
      metadata: {
        upgrade: "v0.33.0-atomic-interop",
        env: "mainnet",
        zk_governance_commit: SHA_B,
        l1: { chain_id: 1, forked_at_block: 21000000, fork_block_pinned: false },
        toolchain: { forge: "forge 1.0.0 (abc 2026-01-01)", rustc: "rustc 1.91.1", foundry_zksync: "0.0.29" },
      },
      manifest: {
        bundles: [
          { file: "01_deployer.safe.json", index: 1, target: "0x" + "ab".repeat(20) },
          { file: "02_governance.safe.json", index: 2, target: A2 },
        ],
      },
      deployer: {
        transactions: [
          { to: A3, value: "0", data: `0x69340beb${"00".repeat(4)}` },
          { to: A2, value: "1000", data: "0x" },
        ],
      },
      governance: { transactions: [{ to: A3, value: "0", data: "0xdeadbeef" }] },
    };
    change(bundle);
    writeFileSync(join(directory, "bundle-metadata.json"), JSON.stringify(bundle.metadata));
    writeFileSync(join(prepare, "manifest.json"), JSON.stringify(bundle.manifest));
    writeFileSync(join(prepare, "01_deployer.safe.json"), JSON.stringify(bundle.deployer));
    writeFileSync(join(prepare, "02_governance.safe.json"), JSON.stringify(bundle.governance));
    const summary = join(directory, "summary.md");
    writeFileSync(summary, "");
    const result = runStep(stepOf(resolve, "Summarize the bundle for the environment reviewer"), {
      env: {
        DEPLOY_BUNDLE_DIR: directory,
        GITHUB_STEP_SUMMARY: summary,
        RUNNER_TEMP: directory,
        L1_NETWORK: "mainnet",
        DEPLOYER_ADDR: "0x" + "AB".repeat(20),
        BUNDLE_DIGEST: "d".repeat(64),
        PROTOCOL_OPS_SHA256: "e".repeat(64),
        RESUME_RUN_ID: "",
        GENERATE_RUN_URL: "https://github.com/o/r/actions/runs/10",
        GENERATE_HEAD_SHA: SHA_A,
        GENERATE_ACTOR: "bob",
        GENERATE_TRIGGERING_ACTOR: "carol",
      },
    });
    return { ...result, summary: readFileSync(summary, "utf8") };
  });
}

test("the reviewer sees the bundle's provenance and every call the deployer key signs", () => {
  const ok = runSummary();
  assert.equal(ok.status, 0, ok.stdout + ok.stderr);
  for (const expected of [
    "| Generation dispatcher | `bob` (triggered by `carol`) |",
    `| Contracts commit | \`${SHA_A}\` |`,
    `| zk-governance commit | \`${SHA_B}\` |`,
    "| Forked at L1 block | `21000000` (pinned: `false`) |",
    `| \`01_deployer.safe.json\` | \`${A3}\` | \`0\` | \`0x69340beb\` | 8 |`,
    `| \`01_deployer.safe.json\` | \`${A2}\` | \`1000\` | \`none\` | 0 |`,
    "2 call(s) from the deployer, 1 of them sending ETH. 1 bundle(s) for other signers",
  ]) {
    assert.ok(ok.summary.includes(expected), `missing ${expected}\n${ok.summary}`);
  }
  assert.ok(!ok.summary.includes("0xdeadbeef"), "governance calls are not the deployer's");
});

test("the summary follows numeric broadcast indices even when the manifest is out of order", () => {
  const result = runSummary(({ manifest }) => {
    const [later, first] = manifest.bundles;
    later.index = 10;
    first.target = later.target;
  });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.summary, /0xdeadbeef[\s\S]+0x69340beb[\s\S]+3 call\(s\) from the deployer/);
});

test("a field the reviewer could not see as it is stops the run", () => {
  for (const [label, change] of [
    ["markup in metadata", (b) => (b.metadata.zk_governance_commit = "x | ![img](https://e.invalid)")],
    ["a non-address target", (b) => (b.deployer.transactions[0].to = "0x12")],
    ["a non-numeric value", (b) => (b.deployer.transactions[0].value = "1e18")],
    ["non-hex calldata", (b) => (b.deployer.transactions[0].data = "0xzz")],
    ["non-hex calldata after the first 4 bytes", (b) => (b.deployer.transactions[0].data = "0x69340bebzz")],
    ["half a byte of calldata", (b) => (b.deployer.transactions[0].data = "0x69340beb0")],
    ["an odd bundle file name", (b) => (b.manifest.bundles[0].file = "../x.json")],
  ]) {
    assert.notEqual(runSummary(change).status, 0, label);
  }
});

test("a bundle with nothing left to deploy is summarized, not refused", () => {
  const empty = runSummary((b) => (b.deployer.transactions = []));
  assert.equal(empty.status, 0, empty.stdout + empty.stderr);
  assert.match(empty.summary, /No calls for the deployer/);
});

// ─── The bundle the deploy job receives ───────────────────────────────────────

function runProvenance(overrides = {}, metadataOverrides = {}) {
  return withDir("provenance-test-", (workspace) => {
    const bin = join(workspace, "protocol-ops/target/release");
    mkdirSync(bin, { recursive: true });
    writeFileSync(join(bin, "protocol_ops"), '#!/bin/sh\n[ "$1" = dev ] && echo prepare-all\nexit 0\n');
    chmodSync(join(bin, "protocol_ops"), 0o755);
    const bundle = join(workspace, "deploy-inputs/bundle");
    mkdirSync(bundle, { recursive: true });
    const metadata = {
      contracts_commit: SHA_A,
      generated_by: { workflow_run: "https://github.com/o/r/actions/runs/10" },
      env: "stage",
      contracts_worktree_dirty: false,
      upgrade: "v0.33.0-atomic-interop",
      ...metadataOverrides,
    };
    writeFileSync(join(bundle, "bundle-metadata.json"), JSON.stringify(metadata));
    writeFileSync(join(workspace, "out"), "");
    writeFileSync(join(workspace, "env"), "");
    const result = runStep(stepOf(resolve, "Validate the deploy bundle and its provenance"), {
      env: {
        GITHUB_WORKSPACE: workspace,
        GITHUB_OUTPUT: join(workspace, "out"),
        GITHUB_ENV: join(workspace, "env"),
        GENERATE_RUN_URL: metadata.generated_by.workflow_run,
        GENERATE_HEAD_SHA: SHA_A,
        ENVIRONMENT: "stage",
        ...overrides,
      },
    });
    return { ...result, output: readFileSync(join(workspace, "out"), "utf8") };
  });
}

test("the bundle must come from the proven run, commit and environment, from a clean tree", () => {
  const ok = runProvenance();
  assert.equal(ok.status, 0, ok.stdout + ok.stderr);
  assert.match(ok.output, /^bundle_dir=\.\/bundle$/m);
  assert.match(ok.output, /^upgrade_kind=prepare-all$/m);
  assert.match(ok.output, /^bundle_digest=[0-9a-f]{64}$/m);
  for (const [overrides, metadata, reason] of [
    [{ GENERATE_RUN_URL: "https://github.com/o/r/actions/runs/11" }, {}, /does not match proven run/],
    [{ GENERATE_HEAD_SHA: SHA_B }, {}, /does not match generation head/],
    [{ ENVIRONMENT: "mainnet" }, {}, /does not match requested env/],
    [{}, { contracts_worktree_dirty: true }, /dirty or unknown worktree/],
    [{}, { upgrade: "../permanent-values" }, /names no valid upgrade/],
  ]) {
    const result = runProvenance(overrides, metadata);
    assert.equal(result.status, 1, JSON.stringify([overrides, metadata]));
    assert.match(result.stdout, reason);
  }
});

const treeDigest = (directory) =>
  spawnSync(
    "bash",
    ["-c", "find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1"],
    {
      cwd: directory,
      encoding: "utf8",
    }
  ).stdout.trim();

function runDeployCheck(tamper = () => {}) {
  return withDir("deploy-check-test-", (workspace) => {
    const temp = join(workspace, "tmp");
    mkdirSync(join(temp, "bin"), { recursive: true });
    writeFileSync(join(temp, "bin/protocol_ops"), "binary");
    mkdirSync(join(workspace, "deploy-inputs/bundle"), { recursive: true });
    writeFileSync(join(workspace, "deploy-inputs/bundle/bundle-metadata.json"), "{}");
    mkdirSync(join(workspace, "deploy-result"));
    writeFileSync(join(workspace, "deploy-result/resume-metadata.json"), "{}");
    const expected = {
      PROTOCOL_OPS_SHA256: spawnSync("sha256sum", [join(temp, "bin/protocol_ops")], { encoding: "utf8" }).stdout.split(
        " "
      )[0],
      BUNDLE_DIGEST: treeDigest(join(workspace, "deploy-inputs")),
      JOURNAL_DIGEST: treeDigest(join(workspace, "deploy-result")),
    };
    tamper(workspace, temp);
    writeFileSync(join(workspace, "env"), "");
    return runStep(stepOf(deploy, "Check the binary, bundle and journal are the ones resolve checked"), {
      env: {
        GITHUB_WORKSPACE: workspace,
        RUNNER_TEMP: temp,
        GITHUB_ENV: join(workspace, "env"),
        BUNDLE_DIR: "./bundle",
        ...expected,
      },
    });
  });
}

test("the deploy job refuses a binary, bundle or journal other than the ones resolve checked", () => {
  const ok = runDeployCheck();
  assert.equal(ok.status, 0, ok.stdout + ok.stderr);
  for (const [label, tamper] of [
    ["binary", (_, temp) => writeFileSync(join(temp, "bin/protocol_ops"), "other")],
    ["bundle file", (workspace) => writeFileSync(join(workspace, "deploy-inputs/bundle/bundle-metadata.json"), "{ }")],
    ["extra bundle file", (workspace) => writeFileSync(join(workspace, "deploy-inputs/bundle/extra"), "")],
    ["journal", (workspace) => writeFileSync(join(workspace, "deploy-result/deploy-executed.json"), "{}")],
  ]) {
    assert.notEqual(runDeployCheck(tamper).status, 0, label);
  }
});

test("the RPC must serve the bundle's chain", () => {
  withDir("rpc-test-", (directory) => {
    writeFileSync(join(directory, "bundle-metadata.json"), JSON.stringify({ l1: { chain_id: 1 } }));
    const run = (reply, rpc = "https://rpc.invalid/key", network = "mainnet") =>
      runStep(stepOf(deploy, "Check the L1 RPC serves the bundle's chain"), {
        prelude: `curl() { printf '%s' '${reply}'; }`,
        cwd: directory,
        env: {
          DEPLOY_BUNDLE_DIR: directory,
          L1_RPC_URL_MAINNET: rpc,
          L1_RPC_URL_SEPOLIA: "https://sepolia.invalid",
          L1_NETWORK: network,
        },
      });
    assert.equal(run('{"result":"0x1"}').status, 0);
    assert.equal(run('{"result":"0xaa36a7"}').status, 1);
    assert.equal(run('{"error":{"code":-32000}}').status, 1);
    assert.equal(run('{"result":"0x1; touch pwned"}').status, 1);
    assert.equal(existsSync(join(directory, "pwned")), false);
    assert.equal(run('{"result":"0x1"}', "").status, 1);
    // The Sepolia URL is never used for a mainnet bundle, nor a mainnet URL for anything else.
    assert.equal(run('{"result":"0x1"}', "https://rpc.invalid/key", "sepolia-ish").status, 1);
  });
});

test("the broadcast signs as the bundle's deployer with the environment's KMS key", () => {
  withDir("broadcast-test-", (directory) => {
    const stub = join(directory, "protocol_ops");
    writeFileSync(stub, `#!/bin/sh\nprintf '%s\\n' "$@" > "${directory}/argv"\n`);
    chmodSync(stub, 0o755);
    const kmsKey = "projects/p/locations/global/keyRings/r/cryptoKeys/deployer/cryptoKeyVersions/1";
    const run = (deployerKmsKey) =>
      runStep(stepOf(deploy, "Broadcast deployer bundles to L1"), {
        env: {
          PROTOCOL_OPS: stub,
          DEPLOY_BUNDLE_DIR: directory,
          DEPLOY_OUTDIR: directory,
          L1_RPC_URL_MAINNET: "https://rpc.invalid",
          L1_RPC_URL_SEPOLIA: "https://sepolia.invalid",
          L1_NETWORK: "mainnet",
          DEPLOYER_ADDR: A1,
          DEPLOYER_GCP_KMS_KEY: deployerKmsKey,
          MAX_GAS_PRICE_GWEI: "500",
        },
      });
    const result = run(kmsKey);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    const argv = readFileSync(join(directory, "argv"), "utf8").split("\n");
    const signer = argv.indexOf(`${A1}=${kmsKey}`);
    assert.notEqual(signer, -1, argv.join(" "));
    assert.equal(argv[signer - 1], "--gcp-kms-key");
    assert.ok(!argv.includes("--key") && !argv.includes("--key-env"));
    assert.equal(argv[argv.indexOf("--l1-rpc-url") + 1], "https://rpc.invalid");
    assert.equal(run("").status, 1);
  });
});

// ─── Etherscan: bundle text is parsed, never evaluated ────────────────────────

const verification = stepOf(etherscan, "Verify contracts on Etherscan");

function runVerification(log, { key = "test-placeholder", kind } = {}) {
  return withDir("verify-only-test-", (directory) => {
    if (log !== null) writeFileSync(join(directory, "extra-verification-logs.txt"), log);
    mkdirSync(join(directory, "l1-contracts"));
    mkdirSync(join(directory, "da-contracts"));
    // forge records where and how it ran; `flaky` fails once, `bad` always.
    const prelude = `forge() {
      printf '%s|%s\\n' "$(basename "$PWD")" "$*" >> "$DEPLOY_BUNDLE_DIR/calls"
      if [[ "$*" == *flaky* ]] && [ ! -f "$DEPLOY_BUNDLE_DIR/retried" ]; then
        touch "$DEPLOY_BUNDLE_DIR/retried"
        return 1
      fi
      [[ "$*" != *bad* ]]
    }
    sleep() { :; }`;
    const env = {
      ETHERSCAN_API_KEY: key,
      ETHERSCAN_CHAIN: "mainnet",
      DEPLOY_BUNDLE_DIR: directory,
      UPGRADE: "u",
      UPGRADE_KIND: kind ?? "",
    };
    const result = runStep(verification, { cwd: join(directory, "l1-contracts"), prelude, env });
    const calls = join(directory, "calls");
    return {
      ...result,
      pwned: existsSync(join(directory, "pwned")) || existsSync(join(directory, "l1-contracts", "pwned")),
      calls: existsSync(calls) ? readFileSync(calls, "utf8").trim().split("\n") : [],
    };
  });
}

const tail = "--chain mainnet --watch --retries 8 --delay 20";

test("each logged contract is verified once, from the package that builds it", () => {
  const result = runVerification(
    `noise\nforge verify-contract ${A1} Good\n` +
      `[log] forge verify-contract ${A1} Good\n` +
      `forge verify-contract ${A2} RollupL1DAValidator --constructor-args 0x1234\n` +
      `forge verify-contract ${A3} CommitterFacet --constructor-args 0x\n`
  );
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /3 succeeded, 0 failed/);
  assert.deepEqual(result.calls, [
    `l1-contracts|verify-contract ${A1} Good ${tail}`,
    `da-contracts|verify-contract ${A2} RollupL1DAValidator --constructor-args 0x1234 ${tail}`,
    `l1-contracts|verify-contract ${A3} CommitterFacet --constructor-args 0x ${tail}`,
  ]);
});

test("a failure is retried, counted once, and fails the step without skipping the rest", () => {
  const flaky = runVerification(`forge verify-contract ${A1} flaky\n`);
  assert.equal(flaky.status, 0, flaky.stderr);
  assert.equal(flaky.calls.length, 2);
  const bad = runVerification(`forge verify-contract ${A1} bad\nforge verify-contract ${A2} Good\n`);
  assert.equal(bad.status, 1);
  assert.match(bad.stdout, /1 succeeded, 1 failed/);
  assert.equal(bad.calls.filter((call) => call.includes("bad")).length, 3);
  assert.equal(bad.calls.filter((call) => call.includes("Good")).length, 1);
});

test("a log line of any other shape means nothing from the log runs", () => {
  for (const line of [
    `forge verify-contract ${A1} Good; touch "$DEPLOY_BUNDLE_DIR/pwned"`,
    `forge verify-contract ${A1} $(touch "$DEPLOY_BUNDLE_DIR/pwned")`,
    `forge verify-contract ${A1} Good --constructor-args 0x12\`touch pwned\``,
    `forge verify-contract ${A1} Good --constructor-args 0x123`,
    `forge verify-contract ${A1} Good --constructor-args 0x12 --flatten`,
    `forge verify-contract ${A1} Good --verifier zksync`,
    `forge verify-contract Good Example`,
  ]) {
    const result = runVerification(`forge verify-contract ${A2} Good\n${line}\n`);
    assert.equal(result.status, 1, line);
    assert.match(result.stdout, /nothing from this log is run/, line);
    assert.deepEqual(result.calls, [], line);
    assert.equal(result.pwned, false, line);
  }
});

test("a missing key, a missing or empty log fail closed; only a forge-script bundle may log nothing", () => {
  assert.equal(runVerification(`forge verify-contract ${A1} Good\n`, { key: "" }).status, 1);
  assert.equal(runVerification("").status, 1);
  assert.equal(runVerification("no verification lines\n").status, 1);
  for (const kind of ["verifier-only", "prepare-all", ""])
    assert.equal(runVerification(null, { kind }).status, 1, kind);
  assert.equal(runVerification(null, { kind: "forge-script" }).status, 0);
});

test("the post-broadcast check gets no key and runs only for upgrades that declare one", () => {
  assert.equal(check.if, "${{ needs.resolve.outputs.upgrade_kind != 'prepare-all' }}");
  assert.deepEqual(check.needs, ["resolve", "deploy"]);
  assert.doesNotMatch(JSON.stringify(check), /GCP|KMS|PRIVATE_KEY/);
});
