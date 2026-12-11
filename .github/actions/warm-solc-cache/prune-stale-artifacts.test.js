#!/usr/bin/env node
// @ts-check

/**
 * Fixture tests for prune-stale-artifacts.js.
 *
 * This script decides whether restored artifacts are trusted, and every bug found in it so far was
 * invisible to CI: they need a deleted or modified source, a duplicated basename, or a malformed
 * manifest to show up, and none of those occur in an ordinary run. So they are pinned here.
 *
 * Each case builds a throwaway git repo, because identity comes from git blob hashes.
 *
 * Run with: node prune-stale-artifacts.test.js
 */

const assert = require("assert/strict");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { execFileSync } = require("child_process");

const SCRIPT = path.join(__dirname, "prune-stale-artifacts.js");
const MANIFEST_WRITER = path.join(__dirname, "write-source-manifest.js");

const tests = [];
function test(name, fn) {
  tests.push([name, fn]);
}

function git(cwd, args) {
  execFileSync("git", args, { cwd, stdio: "pipe" });
}

/** A repo with sources, artifacts for them, and a manifest recorded at that state. */
function fixture({ sources, artifacts, writeManifest = true }) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "prune-fixture-"));
  git(root, ["init", "-q", "."]);
  git(root, ["config", "user.email", "t@t"]);
  git(root, ["config", "user.name", "t"]);
  git(root, ["config", "commit.gpgsign", "false"]);

  for (const [filePath, contents] of Object.entries(sources)) {
    fs.mkdirSync(path.join(root, path.dirname(filePath)), { recursive: true });
    fs.writeFileSync(path.join(root, filePath), contents);
  }
  git(root, ["add", "-A"]);
  git(root, ["commit", "-qm", "sources"]);

  writeArtifacts(root, artifacts);

  const manifestPath = path.join(root, "l1-contracts/cache-forge/manifest.json");
  if (writeManifest) {
    execFileSync("node", [MANIFEST_WRITER, manifestPath], { cwd: root, stdio: "pipe" });
  }
  return { root, manifestPath };
}

/** artifacts: { "<artifact path>": "<compilationTarget source path>" } */
function writeArtifacts(root, artifacts) {
  for (const [artifactPath, sourcePath] of Object.entries(artifacts)) {
    const full = path.join(root, artifactPath);
    fs.mkdirSync(path.dirname(full), { recursive: true });
    const name = path.basename(artifactPath, ".json");
    fs.writeFileSync(
      full,
      JSON.stringify({
        metadata: JSON.stringify({ settings: { compilationTarget: { [sourcePath]: name } } }),
      })
    );
  }
}

function prune(root, manifestPath) {
  const args = [SCRIPT];
  if (manifestPath) args.push("--manifest", manifestPath);
  args.push("l1-contracts:l1-contracts/out");
  return execFileSync("node", args, { cwd: root, encoding: "utf8" });
}

const survives = (root, artifactPath) => fs.existsSync(path.join(root, artifactPath));

const FRESHNESS_CACHE = "l1-contracts/cache-forge/solidity-files-cache.json";

/**
 * Writes forge's incremental bookkeeping in the shape it really has.
 *
 * entries: { "<source path>": ["<artifact path relative to out/>", ...] }
 */
function writeFreshnessCache(root, entries, extra = {}) {
  const files = {};
  for (const [sourcePath, artifactPaths] of Object.entries(entries)) {
    const artifacts = {};
    for (const artifactPath of artifactPaths) {
      const name = path.basename(artifactPath, ".json");
      artifacts[name] = { "0.8.28": { default: { path: artifactPath, build_id: "b1" } } };
    }
    files[sourcePath] = { contentHash: "h", artifacts };
  }
  const full = path.join(root, FRESHNESS_CACHE);
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, JSON.stringify({ _format: "", builds: ["b1"], files, ...extra }));
  return full;
}

const freshnessCache = (root) => JSON.parse(fs.readFileSync(path.join(root, FRESHNESS_CACHE), "utf8"));

// The reason this matters at all: forge answers "is this compiled?" from this file, and an entry
// pointing at an artifact the prune deleted makes it abandon incremental compilation and rebuild
// everything — 3m23s and 1011 artifacts on l1-contracts, against 10.9s and 24 when the entry goes
// too. Correctness was never at stake here; the whole speedup was.
test("drops the freshness entry for a pruned source, so forge recompiles just that source", () => {
  const { root, manifestPath } = fixture({
    sources: {
      "l1-contracts/contracts/A.sol": "contract A {}",
      "l1-contracts/contracts/B.sol": "contract B {}",
    },
    artifacts: {
      "l1-contracts/out/A.sol/A.json": "contracts/A.sol",
      "l1-contracts/out/B.sol/B.json": "contracts/B.sol",
    },
  });
  writeFreshnessCache(root, {
    "contracts/A.sol": ["A.sol/A.json"],
    "contracts/B.sol": ["B.sol/B.json"],
  });

  fs.writeFileSync(path.join(root, "l1-contracts/contracts/A.sol"), "contract A { uint x; }");
  git(root, ["add", "-A"]);
  git(root, ["commit", "-qm", "change A"]);

  prune(root, manifestPath);
  const cache = freshnessCache(root);
  assert.deepEqual(Object.keys(cache.files), ["contracts/B.sol"], "only the drifted source loses its entry");
  // Forge maintains these; rewriting the file must not disturb them.
  assert.deepEqual(cache.builds, ["b1"]);
  assert.equal(cache._format, "");
});

test("keeps every freshness entry when nothing drifted", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
    artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
  });
  writeFreshnessCache(root, { "contracts/A.sol": ["A.sol/A.json"] });

  prune(root, manifestPath);
  assert.deepEqual(Object.keys(freshnessCache(root).files), ["contracts/A.sol"]);
});

// A file's contracts compile together, so a surviving partial entry would tell forge the rest are
// still fresh — and the one it skips is the artifact that is missing.
test("drops the whole entry when only one of a source's artifacts was pruned", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/Pair.sol": "contract A {} contract B {}" },
    artifacts: {
      "l1-contracts/out/Pair.sol/A.json": "contracts/Pair.sol",
      "l1-contracts/out/Pair.sol/B.json": "contracts/Pair.sol",
    },
  });
  writeFreshnessCache(root, { "contracts/Pair.sol": ["Pair.sol/A.json", "Pair.sol/B.json"] });

  // Only B disappears — as it would when a contract is removed from a file that still exists.
  fs.rmSync(path.join(root, "l1-contracts/out/Pair.sol/B.json"));

  prune(root, manifestPath);
  assert.deepEqual(Object.keys(freshnessCache(root).files), []);
});

// An artifact with no compilationTarget is dropped without any source being known to have drifted,
// so entry removal keys on the disk rather than on which sources the prune decided about.
test("drops the entry for an artifact that was pruned for having no compilation target", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
    artifacts: {},
  });
  const orphan = path.join(root, "l1-contracts/out/A.sol/A.json");
  fs.mkdirSync(path.dirname(orphan), { recursive: true });
  fs.writeFileSync(orphan, JSON.stringify({ abi: [] }));
  writeFreshnessCache(root, { "contracts/A.sol": ["A.sol/A.json"] });

  prune(root, manifestPath);
  assert.equal(survives(root, "l1-contracts/out/A.sol/A.json"), false);
  assert.deepEqual(Object.keys(freshnessCache(root).files), []);
});

test("removes the freshness cache when everything is invalidated", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/A.sol": "contract A {}", "yarn.lock": "old" },
    artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
  });
  writeFreshnessCache(root, { "contracts/A.sol": ["A.sol/A.json"] });

  fs.writeFileSync(path.join(root, "yarn.lock"), "new");
  git(root, ["add", "-A"]);
  git(root, ["commit", "-qm", "bump the lock"]);

  prune(root, manifestPath);
  assert.equal(fs.existsSync(path.join(root, FRESHNESS_CACHE)), false, "nothing survived to describe");
});

// Unreadable bookkeeping cannot be reasoned about: keeping it risks forge skipping a source whose
// artifact is missing, which surfaces much later as a confusing hash or zkstack-out failure.
test("removes an unusable freshness cache instead of trusting it", () => {
  for (const contents of ["{ not json", JSON.stringify([1, 2]), JSON.stringify({ files: "nope" })]) {
    const { root, manifestPath } = fixture({
      sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
      artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
    });
    const cachePath = path.join(root, FRESHNESS_CACHE);
    fs.mkdirSync(path.dirname(cachePath), { recursive: true });
    fs.writeFileSync(cachePath, contents);

    prune(root, manifestPath);
    assert.equal(fs.existsSync(cachePath), false, contents);
  }
});

test("tolerates a cache with no freshness bookkeeping at all", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
    artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
  });

  assert.doesNotThrow(() => prune(root, manifestPath));
  assert.equal(survives(root, "l1-contracts/out/A.sol/A.json"), true);
});

// Forge names artifact directories after the source *basename*, and this repo has 58 duplicated
// basenames — so one directory holds artifacts from different sources and a basename comparison
// keeps stale ones alive.
test("prunes only the deleted source's artifacts when a basename is shared", () => {
  const { root, manifestPath } = fixture({
    sources: {
      "l1-contracts/contracts/bridge/ntv/L1NativeTokenVault.sol": "contract L1NativeTokenVault {}",
      "l1-contracts/test/foundry/NativeTokenVault/L1NativeTokenVault.sol": "contract L1NativeTokenVaultTest {}",
    },
    artifacts: {
      "l1-contracts/out/L1NativeTokenVault.sol/L1NativeTokenVault.json": "contracts/bridge/ntv/L1NativeTokenVault.sol",
      "l1-contracts/out/L1NativeTokenVault.sol/L1NativeTokenVaultTest.json":
        "test/foundry/NativeTokenVault/L1NativeTokenVault.sol",
    },
  });

  fs.rmSync(path.join(root, "l1-contracts/test/foundry/NativeTokenVault/L1NativeTokenVault.sol"));
  git(root, ["add", "-A"]);
  git(root, ["commit", "-qm", "delete the test source"]);

  prune(root, manifestPath);
  assert.equal(survives(root, "l1-contracts/out/L1NativeTokenVault.sol/L1NativeTokenVaultTest.json"), false);
  assert.equal(
    survives(root, "l1-contracts/out/L1NativeTokenVault.sol/L1NativeTokenVault.json"),
    true,
    "the surviving source's artifact is kept, despite sharing the directory"
  );
});

// The per-artifact compilationTarget check still earns its place: a source that git never tracked
// has no manifest entry, so no drift is detected, and only matching artifacts against their own
// compilation target can tell that it is gone. Forge names directories after the *basename*, and
// this repo has 58 duplicates, so the target — not the directory name — is what identifies it.
test("prunes by compilation target when an untracked source disappears", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/Tracked.sol": "contract Tracked {}" },
    artifacts: {
      "l1-contracts/out/Tracked.sol/Tracked.json": "contracts/Tracked.sol",
      // Same directory, different source — the duplicate-basename case — and never tracked.
      "l1-contracts/out/Tracked.sol/Generated.json": "contracts/generated/Tracked.sol",
    },
  });

  prune(root, manifestPath);
  assert.equal(survives(root, "l1-contracts/out/Tracked.sol/Tracked.json"), true, "tracked source still there");
  assert.equal(survives(root, "l1-contracts/out/Tracked.sol/Generated.json"), false, "its source does not exist");
});

// The permanent-failure case: the artifact's target still resolves, so without the manifest it
// would be re-saved under every later SHA and fail check-hashes forever.
test("drops artifacts of a source that changed, not just one that vanished", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/Pair.sol": "contract Kept {}\ncontract Removed {}\n" },
    artifacts: {
      "l1-contracts/out/Pair.sol/Kept.json": "contracts/Pair.sol",
      "l1-contracts/out/Pair.sol/Removed.json": "contracts/Pair.sol",
    },
  });

  fs.writeFileSync(path.join(root, "l1-contracts/contracts/Pair.sol"), "contract Kept {}\n");
  git(root, ["add", "-A"]);
  git(root, ["commit", "-qm", "remove one contract"]);

  prune(root, manifestPath);
  assert.equal(survives(root, "l1-contracts/out/Pair.sol/Removed.json"), false);
  assert.equal(survives(root, "l1-contracts/out/Pair.sol/Kept.json"), false, "the whole file recompiles");
});

// Only the drifted source's artifacts go. Mixing compilations is safe now that the collector matches
// each artifact to its own build-info, so untouched artifacts and the build-info beside them stay.
test("a change to one source leaves unrelated artifacts and build-info alone", () => {
  const { root, manifestPath } = fixture({
    sources: {
      "l1-contracts/contracts/Touched.sol": "contract Touched {}",
      "l1-contracts/contracts/Untouched.sol": "contract Untouched {}",
    },
    artifacts: {
      "l1-contracts/out/Touched.sol/Touched.json": "contracts/Touched.sol",
      "l1-contracts/out/Untouched.sol/Untouched.json": "contracts/Untouched.sol",
    },
  });
  const buildInfo = path.join(root, "l1-contracts/out/build-info/abc.json");
  fs.mkdirSync(path.dirname(buildInfo), { recursive: true });
  fs.writeFileSync(buildInfo, JSON.stringify({ source_id_to_path: { 0: "contracts/Touched.sol" } }));

  fs.writeFileSync(path.join(root, "l1-contracts/contracts/Touched.sol"), "contract Touched { uint x; }");
  git(root, ["add", "-A"]);
  git(root, ["commit", "-qm", "touch one source"]);

  prune(root, manifestPath);
  assert.equal(survives(root, "l1-contracts/out/Touched.sol/Touched.json"), false, "drifted source recompiles");
  assert.equal(survives(root, "l1-contracts/out/Untouched.sol/Untouched.json"), true, "unrelated artifact kept");
  assert.equal(fs.existsSync(buildInfo), true, "build-info kept; the collector selects per artifact");
});

// Adding a source is drift too: forge compiles it into a second build-info whose source IDs are
// incompatible with the retained artifacts'. Walking only the recorded keys missed this.
test("invalidates when a source is added, not only changed or removed", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
    artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
  });

  fs.writeFileSync(path.join(root, "l1-contracts/contracts/B.sol"), "contract B {}");
  git(root, ["add", "-A"]);
  git(root, ["commit", "-qm", "add a source"]);

  const output = prune(root, manifestPath);
  assert.match(output, /1 source\(s\) added, changed or removed/);
  // Nothing to prune for a brand-new source, and A's artifact is still valid.
  assert.equal(survives(root, "l1-contracts/out/A.sol/A.json"), true);
});

test("keeps everything when nothing changed", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
    artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
  });

  prune(root, manifestPath);
  assert.equal(survives(root, "l1-contracts/out/A.sol/A.json"), true);
});

// Solidity also arrives through node_modules and remappings live in foundry.toml, so a dependency
// or config change can alter what compiles with every recorded .sol blob identical.
test("invalidates everything when a lock or config input changed", () => {
  for (const changed of ["yarn.lock", "l1-contracts/foundry.toml", ".github/foundry-versions.env"]) {
    const { root, manifestPath } = fixture({
      sources: {
        "l1-contracts/contracts/A.sol": "contract A {}",
        "yarn.lock": 'resolved "1.0.0"\n',
        "l1-contracts/foundry.toml": '[profile.default]\nsolc_version = "0.8.28"\n',
        ".github/foundry-versions.env": "FOUNDRY_VERSION=v1.8.4\n",
      },
      artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
    });

    fs.writeFileSync(path.join(root, changed), "changed\n");
    git(root, ["add", "-A"]);
    git(root, ["commit", "-qm", `change ${changed}`]);

    prune(root, manifestPath);
    assert.equal(survives(root, "l1-contracts/out/A.sol/A.json"), false, changed);
  }
});

// This file decides whether artifacts are trusted, so anything it cannot vouch for must invalidate.
// `null` used to crash on .submodules; `{}` and a future version reported "nothing changed".
test("invalidates everything for a malformed or unsupported manifest", () => {
  const malformed = [
    "null",
    "{}",
    "[]",
    '"a string"',
    '{"version":2,"sources":{},"submodules":{}}',
    '{"version":1,"sources":null,"submodules":{}}',
    '{"version":1,"sources":{},"submodules":[]}',
    '{"version":1,"sources":{},"submodules":{},"configInputs":5}',
    "{not json at all",
  ];

  for (const body of malformed) {
    const { root, manifestPath } = fixture({
      sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
      artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
    });
    fs.writeFileSync(manifestPath, body);

    const output = prune(root, manifestPath);
    assert.match(output, /treating the whole cache as stale/, body);
    assert.equal(survives(root, "l1-contracts/out/A.sol/A.json"), false, body);
  }
});

// A cache from before the manifest existed cannot be trusted at all: deletion-only detection would
// let a contract removed from a surviving file be rebuilt into a new cache *with* a fresh manifest,
// which then vouches for it on every later commit. One cold rebuild ends that.
test("invalidates everything when the cache has no manifest", () => {
  const { root } = fixture({
    sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
    artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
    writeManifest: false,
  });

  const output = prune(root, undefined);
  assert.match(output, /no source manifest/);
  assert.equal(survives(root, "l1-contracts/out/A.sol/A.json"), false);
});

// Only recorded keys used to be compared, so an added config input or submodule — itself a
// configuration change — was invisible.
test("invalidates when a config input is added or removed, not just changed", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
    artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
  });

  fs.writeFileSync(path.join(root, "l1-contracts/remappings.txt"), "foo/=lib/foo/\n");
  git(root, ["add", "-A"]);
  git(root, ["commit", "-qm", "add remappings"]);

  const output = prune(root, manifestPath);
  assert.match(output, /remappings\.txt was added/);
  assert.equal(survives(root, "l1-contracts/out/A.sol/A.json"), false);
});

// This repo commits generated artifact directories named after their source (zkstack-out/X.sol/), so
// an existence check alone would accept a directory as proof that a deleted source is still there.
test("does not accept a directory as proof that a source exists", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/zkstack-out/Migrator.sol/Migrator.json": "{}" },
    artifacts: { "l1-contracts/out/Migrator.sol/Migrator.json": "zkstack-out/Migrator.sol" },
  });

  prune(root, manifestPath);
  assert.equal(survives(root, "l1-contracts/out/Migrator.sol/Migrator.json"), false);
  assert.equal(survives(root, "l1-contracts/zkstack-out/Migrator.sol/Migrator.json"), true, "left alone");
});

// git quotes and escapes any path containing a non-ASCII character, so `git ls-files -s` reports
// contracts/Ünicode.sol as "contracts/\303\234nicode.sol" — a key that matches nothing on disk and does
// not even end in `.sol`. Before `-z`, such a file was invisible to drift detection: modifying it
// pruned nothing, leaving the permanently stale artifact this whole mechanism exists to prevent.
test("detects drift in a source whose name git would quote", () => {
  const source = "l1-contracts/contracts/Ünicode.sol";
  const { root, manifestPath } = fixture({
    sources: { [source]: "contract Unicode {}" },
    artifacts: { "l1-contracts/out/Ünicode.sol/Unicode.json": "contracts/Ünicode.sol" },
  });

  fs.writeFileSync(path.join(root, source), "contract Unicode { uint x; }");
  git(root, ["add", "-A"]);
  git(root, ["commit", "-qm", "change it"]);

  prune(root, manifestPath);
  assert.equal(survives(root, "l1-contracts/out/Ünicode.sol/Unicode.json"), false, "drifted artifact must be pruned");
});

test("leaves build-info alone when nothing changed", () => {
  const { root, manifestPath } = fixture({
    sources: { "l1-contracts/contracts/A.sol": "contract A {}" },
    artifacts: { "l1-contracts/out/A.sol/A.json": "contracts/A.sol" },
  });
  const buildInfo = path.join(root, "l1-contracts/out/build-info/abc.json");
  fs.mkdirSync(path.dirname(buildInfo), { recursive: true });
  fs.writeFileSync(buildInfo, JSON.stringify({ big: "compiler input" }));

  prune(root, manifestPath);
  assert.equal(fs.existsSync(buildInfo), true);
});

let failed = 0;
for (const [name, fn] of tests) {
  try {
    fn();
    console.log(`  ✓ ${name}`);
  } catch (error) {
    failed++;
    console.error(`  ✗ ${name}`);
    console.error(`    ${error.message}`);
  }
}

console.log(`\n${tests.length - failed}/${tests.length} prune-stale-artifacts tests passed`);
if (failed > 0) {
  process.exit(1);
}
