import * as fs from "fs";
import { join, relative } from "path";

// Starts the next Era protocol release on the current branch. Usage, from the repository root of the new
// `draft/v0.<minor>.0-era` branch:
//
//   yarn new-release [--dry-run]
//
// What it changes:
//   1. `configs/genesis/era/latest.{json,toml}`: minor + 1, patch 0. The genesis root and commitments are left
//      as they are, which is right only while the server gates nothing on the new minor.
//   2. `l1-contracts/upgrade-envs/v0.31.0-interopB/foundry-upgrade.toml`: the local upgrade fixture goes from the
//      new genesis version to the minor above it.
//   3. `l1-contracts/test/anvil-interop/chain-states/<current>` is renamed to the new version.
//
// What it leaves to you (printed at the end): regenerating the chain states, regenerating the genesis when the
// server gates behaviour on the new minor, and the release's upgrade script and `upgrade-envs/` inputs.

const ROOT = join(__dirname, "..");
const GENESIS_JSON_PATH = join(ROOT, "configs/genesis/era/latest.json");
const GENESIS_TOML_PATH = join(ROOT, "configs/genesis/era/latest.toml");
const UPGRADE_FIXTURE_PATH = join(ROOT, "l1-contracts/upgrade-envs/v0.31.0-interopB/foundry-upgrade.toml");
const CHAIN_STATES_DIR = join(ROOT, "l1-contracts/test/anvil-interop/chain-states");

// Mirrors `SEMVER_MINOR_OFFSET` and `SEMVER_MAJOR_OFFSET` in `l1-contracts/contracts/common/libraries/SemVer.sol`.
const SEMVER_MINOR_OFFSET = 32n;
const SEMVER_MAJOR_OFFSET = 64n;

const VERSION_BLOCK_RE =
  /("protocol_semantic_version":\s*\{\s*"major":\s*)(\d+)(,\s*"minor":\s*)(\d+)(,\s*"patch":\s*)(\d+)/;

type SemVer = { major: number; minor: number; patch: number };

function versionString(version: SemVer): string {
  return `v${version.major}.${version.minor}.${version.patch}`;
}

function packedVersion(version: SemVer): bigint {
  return (
    (BigInt(version.major) << SEMVER_MAJOR_OFFSET) |
    (BigInt(version.minor) << SEMVER_MINOR_OFFSET) |
    BigInt(version.patch)
  );
}

function hexVersion(version: SemVer): string {
  return `0x${packedVersion(version).toString(16)}`;
}

/** Replaces the single match of `pattern`, failing loudly when the file no longer has the expected shape. */
function replaceOnce(contents: string, pattern: RegExp, replacement: string, file: string): string {
  const matches = contents.match(new RegExp(pattern.source, pattern.flags.replace("g", "") + "g"));
  if (matches?.length !== 1) {
    throw new Error(`${relative(ROOT, file)}: expected exactly one match of ${pattern}, found ${matches?.length ?? 0}`);
  }
  return contents.replace(pattern, replacement);
}

function main(): void {
  const args = process.argv.slice(2);
  const dryRun = args.includes("--dry-run");
  if (args.some((arg) => arg !== "--dry-run")) {
    throw new Error("usage: yarn new-release [--dry-run]");
  }

  const genesisJson = fs.readFileSync(GENESIS_JSON_PATH, "utf8");
  const block = genesisJson.match(VERSION_BLOCK_RE);
  if (!block) {
    throw new Error(`${relative(ROOT, GENESIS_JSON_PATH)}: protocol_semantic_version not found`);
  }
  const current: SemVer = { major: Number(block[2]), minor: Number(block[4]), patch: Number(block[6]) };
  const next: SemVer = { major: current.major, minor: current.minor + 1, patch: 0 };
  const fixtureTarget: SemVer = { major: next.major, minor: next.minor + 1, patch: 0 };

  const currentStates = join(CHAIN_STATES_DIR, versionString(current));
  const nextStates = join(CHAIN_STATES_DIR, versionString(next));
  if (fs.existsSync(nextStates)) {
    throw new Error(`${relative(ROOT, nextStates)} already exists`);
  }

  const writes: [string, string][] = [];

  writes.push([
    GENESIS_JSON_PATH,
    genesisJson.replace(VERSION_BLOCK_RE, `$1${next.major}$3${next.minor}$5${next.patch}`),
  ]);

  const genesisToml = fs.readFileSync(GENESIS_TOML_PATH, "utf8");
  writes.push([
    GENESIS_TOML_PATH,
    replaceOnce(
      genesisToml,
      /^protocol_semantic_version = \d+$/m,
      `protocol_semantic_version = ${packedVersion(next)}`,
      GENESIS_TOML_PATH
    ),
  ]);

  let fixture = fs.readFileSync(UPGRADE_FIXTURE_PATH, "utf8");
  fixture = replaceOnce(
    fixture,
    /^# Genesis is at .*$/m,
    `# Genesis is at ${versionString(next)}, so the fixture exercises a ${versionString(next)} -> ${versionString(
      fixtureTarget
    )} upgrade.`,
    UPGRADE_FIXTURE_PATH
  );
  fixture = replaceOnce(
    fixture,
    /^old_protocol_version = .*$/m,
    `old_protocol_version = ${hexVersion(next)}  # ${versionString(next)} (current genesis)`,
    UPGRADE_FIXTURE_PATH
  );
  fixture = replaceOnce(
    fixture,
    /^new_protocol_version = .*$/m,
    `new_protocol_version = ${hexVersion(fixtureTarget)}  # ${versionString(fixtureTarget)} (target for upgrade)`,
    UPGRADE_FIXTURE_PATH
  );
  fixture = replaceOnce(
    fixture,
    /^latest_protocol_version = .*$/m,
    `latest_protocol_version = ${hexVersion(fixtureTarget)}  # ${versionString(fixtureTarget)}`,
    UPGRADE_FIXTURE_PATH
  );
  writes.push([UPGRADE_FIXTURE_PATH, fixture]);

  console.log(`Era release ${versionString(current)} -> ${versionString(next)}${dryRun ? " (dry run)" : ""}`);
  for (const [file, contents] of writes) {
    console.log(`  update ${relative(ROOT, file)}`);
    if (!dryRun) {
      fs.writeFileSync(file, contents);
    }
  }
  if (fs.existsSync(currentStates)) {
    console.log(`  rename ${relative(ROOT, currentStates)} -> ${relative(ROOT, nextStates)}`);
    if (!dryRun) {
      fs.renameSync(currentStates, nextStates);
    }
  } else {
    console.log(`  no ${relative(ROOT, currentStates)} to rename; the regeneration below creates the new states`);
  }

  console.log(`
Still to do:
  - Open the PR, then dispatch "Regenerate Anvil Interop Chain States" for it.
  - If the server gates behaviour on ${versionString(next)}, regenerate the genesis root and commitments with the
    server's genesis_generator from CI Linux artifacts.
  - Add the release's upgrade script (deploy-scripts/upgrade/v${next.minor}-era/) and its
    upgrade-envs/${versionString(next)}-era/ inputs with the features.`);
}

main();
