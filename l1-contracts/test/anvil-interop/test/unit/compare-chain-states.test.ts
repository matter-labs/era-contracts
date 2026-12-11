import * as assert from "assert/strict";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { constants, utils } from "ethers";
import { compareChainState, compareStateDirectories, ctmVersionKeyedBlockSlots } from "../../compare-chain-states";
import { createSuite } from "./harness";

const { test, run } = createSuite("compare-chain-states");
const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "compare-chain-states-"));
const DIAMOND = "0x00000000000000000000000000000000000000d1";
const OTHER = "0x00000000000000000000000000000000000000e1";
const word = (value: bigint | number) => `0x${BigInt(value).toString(16).padStart(64, "0")}`;

test("accepts fee balance drift for Anvil's default beneficiary", () => {
  const beneficiary = constants.AddressZero;
  const committed = { block: { beneficiary }, accounts: { [beneficiary]: { balance: "0x2a8a0b8fa7a6d00" } } };
  const generated = { block: { beneficiary }, accounts: { [beneficiary]: { balance: "0x325c10cb0ad6500" } } };
  assert.deepEqual(compareChainState(committed, generated, "state.json", { skip: new Set(), diamonds: new Set() }), []);
});

test("checks the zero-address balance when the snapshots disagree on the beneficiary", () => {
  const zero = constants.AddressZero;
  const defaultBeneficiary = { block: { beneficiary: zero }, accounts: { [zero]: { balance: "0x2a8a0b8fa7a6d00" } } };
  const otherBeneficiary = { block: { beneficiary: OTHER }, accounts: { [zero]: { balance: "0x325c10cb0ad6500" } } };
  for (const [committed, generated] of [
    [defaultBeneficiary, otherBeneficiary],
    [otherBeneficiary, defaultBeneficiary],
  ]) {
    const diffs = compareChainState(committed, generated, "state.json", { skip: new Set(), diamonds: new Set() });
    assert.match(diffs.join("\n"), /block\.beneficiary/);
    assert.match(diffs.join("\n"), new RegExp(`account ${zero} balance differs significantly`));
  }
});

type Storage = Record<string, string>;

function writeFixture(root: string, version: string, diamondStorage: Storage, otherStorage: Storage = {}): void {
  const dir = path.join(root, version);
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(
    path.join(dir, "addresses.json"),
    JSON.stringify({ chainAddresses: [{ chainId: 10, diamondProxy: DIAMOND }] })
  );
  fs.writeFileSync(
    path.join(dir, "31337.json"),
    JSON.stringify({
      accounts: {
        [DIAMOND]: { storage: diamondStorage },
        [OTHER]: { storage: otherStorage },
      },
    })
  );
}

function fixturePair(committedStorage: Storage, generatedStorage: Storage): [string, string] {
  const root = fs.mkdtempSync(path.join(tmpRoot, "case-"));
  const committed = path.join(root, "committed");
  const generated = path.join(root, "generated");
  writeFixture(committed, "v0.34.0", committedStorage);
  writeFixture(generated, "v0.34.0", generatedStorage);
  return [committed, generated];
}

test("rejects a generated-only fixture version", () => {
  const [committed, generated] = fixturePair({}, {});
  writeFixture(generated, "v0.35.0", {});
  assert.deepEqual(compareStateDirectories(committed, generated), ["Missing version directory in committed: v0.35.0"]);
});

test("rejects a committed-only fixture version", () => {
  const [committed, generated] = fixturePair({}, {});
  writeFixture(committed, "v0.33.0", {});
  assert.deepEqual(compareStateDirectories(committed, generated), ["Missing version directory in generated: v0.33.0"]);
});

test("compares fixed diamond state, including explicit zero writes", () => {
  const [committed, generated] = fixturePair({ [word(33)]: word(32), [word(58)]: word(0) }, { [word(33)]: word(33) });
  const diffs = compareStateDirectories(committed, generated).join("\n");
  assert.match(diffs, /storage differs in 2 slot\(s\)/);
  assert.match(diffs, new RegExp(`slot ${word(33)}`));
  assert.match(diffs, new RegExp(`slot ${word(58)}`));
});

test("ignores only the diamond's explicitly derived volatile slots", () => {
  const priorityTimestampSlot = utils.keccak256(utils.defaultAbiCoder.encode(["uint256", "uint256"], [2, 65]));
  const sidesStart = BigInt(utils.keccak256(utils.defaultAbiCoder.encode(["uint256"], [55])));
  const fixedShape = { [word(51)]: word(2), [word(54)]: word(1), [word(55)]: word(1) };
  const [committed, generated] = fixturePair(
    { ...fixedShape, [word(67)]: word(76), [priorityTimestampSlot]: word(77), [word(sidesStart)]: word(1) },
    { ...fixedShape, [word(67)]: word(88), [priorityTimestampSlot]: word(89), [word(sidesStart)]: word(2) }
  );
  assert.deepEqual(compareStateDirectories(committed, generated), []);
});

test("compares unrecognized diamond storage", () => {
  const unknownSlot = word(10_000);
  const [committed, generated] = fixturePair({ [unknownSlot]: word(1) }, { [unknownSlot]: word(2) });
  assert.match(compareStateDirectories(committed, generated).join("\n"), new RegExp(unknownSlot));
});

test("compares diamond tree shape and facet membership", () => {
  const facetsLength = BigInt("0xc8fcad8db84d3cc18b4c41d551ea0ee66dd599cde068d998e57d5e09332c131d");
  const facetsStart = BigInt("0xc0d727610ea16241eff4447d08bb1b4595f7d2ec4515282437a13b7d0df4b922");
  const [committed, generated] = fixturePair(
    { [word(54)]: word(3), [word(facetsLength)]: word(1), [word(facetsStart)]: word(1) },
    { [word(54)]: word(4), [word(facetsLength)]: word(1), [word(facetsStart)]: word(2) }
  );
  assert.match(compareStateDirectories(committed, generated).join("\n"), /storage differs in 2 slot\(s\)/);
});

test("continues comparing arbitrary storage on non-diamond accounts", () => {
  const root = fs.mkdtempSync(path.join(tmpRoot, "case-"));
  const committed = path.join(root, "committed");
  const generated = path.join(root, "generated");
  writeFixture(committed, "v0.34.0", {}, { [word(10_000)]: word(1) });
  writeFixture(generated, "v0.34.0", {}, { [word(10_000)]: word(2) });
  assert.match(compareStateDirectories(committed, generated).join("\n"), new RegExp(OTHER));
});

const CTM = "0x79e66ae4354861a4d5a95c80f8a0d933389c6d07";
// newChainCreationParamsBlock for the current OS genesis version; the drift tests below would
// otherwise break on every genesis protocol-version bump.
const [, CREATION_BLOCK_SLOT] = ctmVersionKeyedBlockSlots();

function state(storage: Record<string, string>, code = "0x6000") {
  return { accounts: { [CTM]: { storage, code } } };
}

test("derives CTM version-keyed block slots from the packed protocol version", () => {
  // newChainCreationParamsBlock[SemVer.packSemVer(0, 33, 1)], from the v33.1 CI snapshots.
  assert.equal(
    ctmVersionKeyedBlockSlots({ major: 0, minor: 33, patch: 1 })[1],
    "0x383fd630e996ce1341ac157dd326cc2e0f5b9ded49b0f2fc3179ae92b8f9cfef"
  );
});

test("ignores CTM registration block drift", () => {
  for (const [committed, generated] of [
    ["0x50", "0x28"],
    ["0x102", "0x93"],
  ]) {
    assert.deepEqual(
      compareChainState(
        state({ [CREATION_BLOCK_SLOT]: committed }),
        state({ [CREATION_BLOCK_SLOT]: generated }),
        "state.json",
        { skip: new Set(), diamonds: new Set() }
      ),
      []
    );
  }
});

test("still detects other CTM storage changes alongside block drift", () => {
  const diffs = compareChainState(
    state({ [CREATION_BLOCK_SLOT]: "0x50", "0x01": "0x01" }),
    state({ [CREATION_BLOCK_SLOT]: "0x28", "0x01": "0x02" }),
    "state.json",
    { skip: new Set(), diamonds: new Set() }
  );
  assert.ok(diffs.some((diff) => diff.includes("slot 0x01: 0x01 != 0x02")));
  assert.ok(diffs.every((diff) => !diff.includes(CREATION_BLOCK_SLOT)));
});

test("still detects CTM bytecode changes", () => {
  const diffs = compareChainState(state({}, "0x6000"), state({}, "0x6001"), "state.json", {
    skip: new Set(),
    diamonds: new Set(),
  });
  assert.ok(diffs.some((diff) => diff.includes("code differs")));
});

run();
fs.rmSync(tmpRoot, { recursive: true, force: true });
