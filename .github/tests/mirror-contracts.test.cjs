const assert = require("node:assert/strict");
const { execFileSync, spawnSync } = require("node:child_process");
const { mkdtempSync, rmSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const { test } = require("node:test");

const script = join(__dirname, "../scripts/mirror-contracts.sh");
const mirrors = ["main", "draft/v0.34.0", "draft-v34-era-only"];
const development = "draft/v0.35.0";

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), "contracts-mirror-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const env = { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" };
  const git = (repo, ...args) =>
    execFileSync("git", ["-C", join(root, repo), ...args], { env, encoding: "utf8" }).trim();
  git(".", "init", "-q", "-b", "main", "source");
  const commit = (message) => {
    git(
      "source",
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.org",
      "commit",
      "-q",
      "--allow-empty",
      "-m",
      message
    );
    return git("source", "rev-parse", "HEAD");
  };
  const start = commit("base");
  for (const branch of [...mirrors.slice(1), development]) git("source", "branch", branch);
  git(".", "clone", "-q", "--bare", "source", "destination");
  git(".", "clone", "-q", "destination", "runner");
  git("runner", "remote", "add", "public", join(root, "source"));
  const run = () => spawnSync("bash", [script], { cwd: join(root, "runner"), env, encoding: "utf8" });
  const tip = (branch) => git("destination", "rev-parse", "refs/heads/" + branch);
  return { start, git, commit, run, tip };
}

test("mirrors exact source SHAs, skips development branches and tags, and is idempotent", (t) => {
  const { start, git, commit, run, tip } = fixture(t);
  const head = commit("main");
  git("source", "tag", "v1");
  for (const branch of [...mirrors.slice(1), development]) git("source", "update-ref", "refs/heads/" + branch, head);
  for (let attempt = 0; attempt < 2; attempt++) {
    const result = run();
    assert.equal(result.status, 0, result.stderr);
    for (const branch of mirrors) assert.equal(tip(branch), head);
    assert.equal(tip(development), start);
    assert.equal(git("destination", "tag"), "");
  }
});

test("a divergent V34 branch stops all updates", (t) => {
  const { start, git, commit, run, tip } = fixture(t);
  commit("main");
  git("source", "checkout", "-q", mirrors[1]);
  const ahead = commit("destination ahead");
  git("source", "push", "-q", "../destination", "HEAD:refs/heads/" + mirrors[1]);
  git("runner", "fetch", "-q", "origin");
  git("source", "checkout", "-q", "--detach", start);
  const other = commit("different release");
  git("source", "update-ref", "refs/heads/" + mirrors[1], other);
  const result = run();
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Cannot fast-forward/);
  assert.equal(tip("main"), start);
  assert.equal(tip(mirrors[1]), ahead);
});

test("a missing source branch leaves every destination untouched", (t) => {
  const { start, git, commit, run, tip } = fixture(t);
  commit("main");
  git("source", "branch", "-d", mirrors[2]);
  assert.notEqual(run().status, 0);
  for (const branch of mirrors) assert.equal(tip(branch), start);
});
