const assert = require("node:assert/strict");
const { execFileSync, spawnSync } = require("node:child_process");
const { mkdtempSync, readFileSync, rmSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const { test } = require("node:test");
const YAML = require("yaml");

for (const workflow of ["update-hashes-on-demand", "regenerate-chain-states"]) {
  test(`${workflow} checks out the expected PR commit offline and rejects stale refs`, (t) => {
    const file = join(__dirname, "../workflows", workflow + ".yaml");
    const { steps } = Object.values(YAML.parse(readFileSync(file, "utf8")).jobs)[0];
    const checkout = steps.find((s) => s.uses?.startsWith("actions/checkout@"));
    assert.equal(checkout.with["persist-credentials"], false);
    assert.equal(checkout.with["fetch-depth"], 0);
    const step = steps.find((s) => s.name === "Checkout PR branch");
    assert.equal(step.env.PR_HEAD_SHA, "${{ steps.pr.outputs.head_sha }}");
    assert.equal(step.env.PR_HEAD_REF, "${{ steps.pr.outputs.head_ref }}");

    const cwd = mkdtempSync(join(tmpdir(), "regen-checkout-"));
    t.after(() => rmSync(cwd, { recursive: true, force: true }));
    const env = { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" };
    const git = (...args) => execFileSync("git", args, { cwd, env, encoding: "utf8" }).trim();
    const commit = (label) => {
      git("-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "--allow-empty", "-qm", label);
      return git("rev-parse", "HEAD");
    };
    git("init", "-q", "-b", "main");
    const base = commit("base");
    const head = commit("PR");
    const branch = "feature/contract";
    git("update-ref", "refs/remotes/origin/" + branch, head);
    git("checkout", "-q", "--detach", base);
    const run = (ref, sha) =>
      spawnSync("bash", ["-ec", step.run], {
        cwd,
        env: { ...env, PR_HEAD_REF: ref, PR_HEAD_SHA: sha },
        encoding: "utf8",
      });

    for (const [ref, sha] of [
      [branch, base],
      ["missing", head],
    ]) {
      const stale = run(ref, sha);
      assert.equal(stale.status, 1);
      assert.match(stale.stdout, /PR head changed/);
      assert.equal(git("rev-parse", "HEAD"), base);
    }
    const result = run(branch, head);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(git("rev-parse", "HEAD"), head);
    assert.equal(git("rev-parse", "main"), head);
  });
}
