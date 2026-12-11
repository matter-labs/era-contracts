import { execFileSync, spawnSync } from "child_process";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import * as parser from "@solidity-parser/parser";
import * as ts from "typescript";
import * as YAML from "yaml";
import { CONTRACTS_DIRECTORIES } from "../l1-contracts/scripts/errors-lint";

// Enforces the repository conventions that used to be prose in AGENTS.md and the review guides.
// Each rule's message says why it exists and what to do instead, so the message is the documentation.
//
// Existing breaks are counted per file in `conventions-lint.json`. A file may not exceed its count,
// and a count the tree no longer reaches fails too, so the baseline only ever shrinks:
//   yarn conventions-lint            check
//   yarn conventions-lint --update   lower ordinary counts after fixing breaks (never raises one)
// Protocol probes need a reviewed, manual baseline edit; --update will not lower those counts.
// A new exception is a hand edit of `conventions-lint.json`, which makes it a visible line in review.
// Run with `--selftest` to exercise the rules against the cases at the bottom of this file.

const BASELINE_FILE = "conventions-lint.json";
const SELF = "scripts/conventions-lint.ts";
// The modules ABIs are imported from: TypeScript's human-readable fragments and Rust's `sol!` blocks.
const ABI_MODULES: ReadonlySet<string> = new Set([
  "docs/atomic-interop/docs-atomic-interop-demo/scripts/abi.ts",
  "l1-contracts/test/anvil-interop/src/core/contracts.ts",
  "protocol-ops/src/common/abi.rs",
  "tools/upgrade-readiness-checker/src/abi.rs",
]);

const PROBE_EXCEPTION =
  "A probe of an arbitrary third-party contract can be an exception where 'unsupported' is a specified answer " +
  "(a base token without `name()`). That needs the PR owner's approval and a comment naming the answer. Never " +
  "remove or rewrite an existing one in a protocol contract to satisfy this rule: that changes protocol behaviour.";

export const RULES = {
  tryCatch:
    "try/catch hides a failure of our own contracts or scripts. A revert means a contract is not initialized or " +
    "the script runs at the wrong time: query the protocol version, check the initialization state, or move the " +
    "call. " +
    PROBE_EXCEPTION,
  staticcall:
    "A low-level `staticcall` that probes for a function can hide a failure: call the typed interface for our own " +
    "contracts. Existing deliberate assembly calls to precompiles are baselined; review any new one. " +
    PROBE_EXCEPTION,
  storageOverride:
    "Writing storage directly (`anvil_setStorageAt`, `vm.store`, `stdstore...checked_write`) skips the flow under " +
    "test, hides bugs in the setup and breaks when a layout changes. Reach the state through real calls; if a " +
    "step of the flow fails, that failure is the bug.",
  unbracedBody: "`if`, `else`, `for` and `while` bodies take braces: `if (cond) { revert X(); }`.",
  paramPrefix: "Function and modifier parameters are prefixed with `_` (`_value`, `_owner`).",
  errorNatspec:
    "An errors file holds each error under its `// 0x<selector>` line only, which `yarn l1 errors-lint --fix` " +
    "writes. Explain an error at the site that reverts with it, not in natspec.",
  errorOutsideErrorsFile:
    "Custom errors are declared in the component's errors file (tests: `l1-contracts/test/foundry/L1TestsErrors.sol`), " +
    "not in a contract, interface or library. A new errors file is registered in `CONTRACTS_DIRECTORIES` in " +
    "`l1-contracts/scripts/errors-lint.ts`; then run `yarn l1 errors-lint --fix`.",
  bareExpectRevert:
    "`vm.expectRevert()` with no argument passes on any revert, including the wrong one. Give it the error's " +
    "selector or the exact revert data.",
  revertFromLengthWord:
    "`revert(x, mload(x))` starts at the length word of `x`, so the caller gets the length followed by truncated " +
    "data. The data of a `bytes memory` value starts at `add(x, 0x20)`.",
  inlineAbi:
    "An ABI declared inline drifts from the contract. Import it from `test/anvil-interop/src/core/contracts.ts` " +
    "in TypeScript and from the crate's `abi.rs` in Rust (`protocol-ops/src/common/abi.rs`), adding it there if " +
    "it is missing.",
  workflowGate:
    "The base branch requires only the `*-verified` job of each workflow, and GitHub counts a skipped required " +
    "check as passed. The gate needs every job and an unconditional `always()` evaluation on PRs so a failed " +
    "dependency cannot skip it.",
} as const;
export type Rule = keyof typeof RULES;

export interface Finding {
  rule: Rule;
  file: string;
  line: number;
  detail: string;
}

export type Baseline = Partial<Record<Rule, Record<string, number>>>;

export function validateBaseline(value: unknown): Baseline {
  const isRecord = (v: unknown): v is Record<string, unknown> =>
    typeof v === "object" && v !== null && !Array.isArray(v);
  if (!isRecord(value)) {
    throw new Error(`${BASELINE_FILE}: expected an object of rule names`);
  }
  for (const [rule, files] of Object.entries(value)) {
    if (!Object.prototype.hasOwnProperty.call(RULES, rule)) {
      throw new Error(`${BASELINE_FILE}: unknown rule ${rule}`);
    }
    if (!isRecord(files)) {
      throw new Error(`${BASELINE_FILE}: ${rule} must map filenames to counts`);
    }
    for (const [file, count] of Object.entries(files)) {
      if (!file || !Number.isSafeInteger(count) || (count as number) <= 0) {
        throw new Error(`${BASELINE_FILE}: ${rule}/${file} must have a positive safe-integer count`);
      }
    }
  }
  return value as Baseline;
}

// ---------- Solidity ----------

// Foundry tests declare their errors in one shared file, which errors-lint doesn't own.
const TEST_ERRORS_FILE = "l1-contracts/test/foundry/L1TestsErrors.sol";

export function registeredErrorFiles(): Set<string> {
  const out = new Set<string>([TEST_ERRORS_FILE]);
  for (const [dir, files] of Object.entries(CONTRACTS_DIRECTORIES)) {
    for (const f of files) {
      out.add(path.posix.normalize(path.posix.join("l1-contracts", dir, f)));
    }
  }
  return out;
}

export function lintSolidity(file: string, src: string, errorFiles: ReadonlySet<string>): Finding[] {
  const findings: Finding[] = [];
  const add = (rule: Rule, node: { loc?: { start: { line: number } } }, detail: string) =>
    findings.push({ rule, file, line: node.loc?.start.line ?? 0, detail });
  // Fails closed: a file the parser rejects throws, it is not skipped.
  const ast = parser.parse(src, { loc: true });
  const checkParams = (params: { name?: string | null; loc?: { start: { line: number } } }[] | null | undefined) => {
    for (const p of params ?? []) {
      if (p.name && !p.name.startsWith("_")) {
        add("paramPrefix", p, p.name);
      }
    }
  };
  const isBlock = (n: { type: string } | null | undefined) => !n || n.type === "Block";
  if (errorFiles.has(file)) {
    src.split("\n").forEach((text, i) => {
      if (/^\s*(?:\/\/\/|\/\*\*)/.test(text)) {
        findings.push({ rule: "errorNatspec", file, line: i + 1, detail: text.trim().slice(0, 60) });
      }
    });
  }
  parser.visit(ast, {
    TryStatement: (n) => add("tryCatch", n, "try"),
    MemberAccess: (n) => {
      if (n.memberName === "staticcall") {
        add("staticcall", n, ".staticcall");
      }
      if (n.memberName === "store" && n.expression.type === "Identifier" && n.expression.name === "vm") {
        add("storageOverride", n, "vm.store");
      }
      if (n.memberName === "checked_write" || n.memberName === "checked_write_int") {
        add("storageOverride", n, n.memberName);
      }
    },
    IfStatement: (n) => {
      if (!isBlock(n.trueBody)) {
        add("unbracedBody", n, "if");
      }
      if (n.falseBody && n.falseBody.type !== "IfStatement" && !isBlock(n.falseBody)) {
        add("unbracedBody", n.falseBody, "else");
      }
    },
    ForStatement: (n) => {
      if (!isBlock(n.body)) {
        add("unbracedBody", n, "for");
      }
    },
    WhileStatement: (n) => {
      if (!isBlock(n.body)) {
        add("unbracedBody", n, "while");
      }
    },
    FunctionCall: (n) => {
      const callee = n.expression;
      if (
        callee.type === "MemberAccess" &&
        callee.memberName === "expectRevert" &&
        callee.expression.type === "Identifier" &&
        callee.expression.name === "vm" &&
        n.arguments.length === 0
      ) {
        add("bareExpectRevert", n, "vm.expectRevert()");
      }
    },
    AssemblyCall: (n) => {
      if (n.functionName === "staticcall") {
        add("staticcall", n, "assembly staticcall");
      }
      // `revert(x, mload(x))` and `return(x, mload(x))`: the offset and the argument of `mload` are the same name.
      const [offset, size] = n.arguments;
      if (
        (n.functionName === "revert" || n.functionName === "return") &&
        n.arguments.length === 2 &&
        offset.type === "AssemblyCall" &&
        offset.arguments.length === 0 &&
        size.type === "AssemblyCall" &&
        size.functionName === "mload" &&
        size.arguments.length === 1 &&
        size.arguments[0].type === "AssemblyCall" &&
        size.arguments[0].arguments.length === 0 &&
        size.arguments[0].functionName === offset.functionName
      ) {
        add("revertFromLengthWord", n, `${n.functionName}(${offset.functionName}, mload(${offset.functionName}))`);
      }
    },
    FunctionDefinition: (n) => checkParams(n.parameters),
    ModifierDefinition: (n) => checkParams(n.parameters),
    CustomErrorDefinition: (n) => {
      if (!errorFiles.has(file)) {
        add("errorOutsideErrorsFile", n, n.name);
      }
    },
  });
  return findings;
}

// ---------- Text rules ----------

const SET_STORAGE_RE = /\b(?:anvil|hardhat)_setStorageAt\b/;
// A static string or template literal whose decoded, trimmed text is one human-readable fragment:
// `"function f(uint256) view returns (address)"`, also across lines or written with escapes.
// A literal that goes on to `{` is Solidity source; a fragment quoted inside a longer message or a comment is not one.
const ABI_FRAGMENT_RE = /^(?:function|event|error)\s+\w+\s*\([^{}]*\)[^{}]*$/;
// A Rust `sol!` block (`alloy::sol! {`) opened on its own line, not one named in a comment.
const SOL_MACRO_RE = /^\s*(?:alloy::)?sol!\s*\{/;

function unwrap(expression: ts.Expression): ts.Expression {
  while (
    ts.isParenthesizedExpression(expression) ||
    ts.isAsExpression(expression) ||
    ts.isSatisfiesExpression(expression) ||
    ts.isTypeAssertionExpression(expression)
  ) {
    expression = expression.expression;
  }
  return expression;
}

// The lines where a JSON ABI entry or a fragment literal starts.
function abiLiteralLines(src: string): Set<number> {
  const lines = new Set<number>();
  const ast = ts.createSourceFile("inline-abi.ts", src, ts.ScriptTarget.Latest, true, ts.ScriptKind.TS);
  const property = (n: ts.ObjectLiteralExpression, key: string) =>
    n.properties.find(
      (p): p is ts.PropertyAssignment =>
        ts.isPropertyAssignment(p) && (ts.isIdentifier(p.name) || ts.isStringLiteral(p.name)) && p.name.text === key
    );
  const visit = (n: ts.Node) => {
    if (ts.isStringLiteralLike(n) && ABI_FRAGMENT_RE.test(n.text.trim())) {
      lines.add(ast.getLineAndCharacterOfPosition(n.getStart(ast)).line + 1);
    }
    if (ts.isObjectLiteralExpression(n)) {
      const type = property(n, "type");
      const inputs = property(n, "inputs");
      if (
        type &&
        inputs &&
        ts.isStringLiteral(unwrap(type.initializer)) &&
        /^(function|event|error|constructor)$/.test((unwrap(type.initializer) as ts.StringLiteral).text) &&
        ts.isArrayLiteralExpression(unwrap(inputs.initializer))
      ) {
        lines.add(ast.getLineAndCharacterOfPosition(type.getStart(ast)).line + 1);
      }
    }
    ts.forEachChild(n, visit);
  };
  visit(ast);
  return lines;
}

export function lintText(file: string, src: string): Finding[] {
  const findings: Finding[] = [];
  const checkTsAbi = /\.(?:ts|mts|cts)$/.test(file) && !ABI_MODULES.has(file);
  const checkRustAbi = file.endsWith(".rs") && !ABI_MODULES.has(file);
  const abiLines = checkTsAbi ? abiLiteralLines(src) : new Set<number>();
  src.split("\n").forEach((text, i) => {
    const line = i + 1;
    if (SET_STORAGE_RE.test(text)) {
      findings.push({ rule: "storageOverride", file, line, detail: "setStorageAt" });
    }
    if ((checkTsAbi && abiLines.has(line)) || (checkRustAbi && SOL_MACRO_RE.test(text))) {
      findings.push({ rule: "inlineAbi", file, line, detail: text.trim().slice(0, 60) });
    }
  });
  return findings;
}

// ---------- Workflows ----------

// The workflow files GitHub runs: those directly in `.github/workflows/`.
const WORKFLOW_FILE = /^\.github\/workflows\/[^/]+\.ya?ml$/;

export function lintWorkflow(file: string, src: string): Finding[] {
  const doc = YAML.parse(src) as {
    on?: unknown;
    jobs?: Record<string, { needs?: string | string[]; if?: unknown }>;
  } | null;
  const jobs = Object.keys(doc?.jobs ?? {});
  // The required check is named for the workflow file (pre-merge is the historical exception).
  const stem = path.basename(file).replace(/\.ya?ml$/, "");
  const gate = stem === "pre-merge-checks" ? "pre-merge-verified" : `${stem}-verified`;
  const findings: Finding[] = [];
  const lineOf = (needle: string) => src.split("\n").findIndex((l) => l.startsWith(`  ${needle}:`)) + 1;
  if (!jobs.includes(gate)) {
    // YAML 1.1 parsers read the `on` key as `true`; the `yaml` package (1.2) keeps it a string.
    const on = doc?.on;
    const onPullRequest =
      on === "pull_request" ||
      (Array.isArray(on) && on.includes("pull_request")) ||
      (typeof on === "object" && on !== null && "pull_request" in on);
    if (onPullRequest && jobs.length > 1) {
      findings.push({
        rule: "workflowGate",
        file,
        line: 1,
        detail: "a pull_request workflow with several jobs has no `*-verified` gate job",
      });
    }
    return findings;
  }
  const needs = ([] as string[]).concat(doc?.jobs?.[gate].needs ?? []);
  const gateIf = doc?.jobs?.[gate].if;
  const gateExpression =
    typeof gateIf === "string"
      ? gateIf
          .trim()
          .replace(/^\$\{\{\s*([\s\S]*?)\s*\}\}$/, "$1")
          .trim()
      : "";
  // Other conjunctions can turn false after a failed dependency and skip the required gate.
  const on = doc?.on;
  const triggers = typeof on === "string" ? [on] : Array.isArray(on) ? on : Object.keys(on ?? {});
  // l1-contracts-ci's aggregate is PR-only even though its workflow also builds push baselines.
  const prOnlyGate =
    (triggers.length === 1 && triggers[0] === "pull_request") ||
    (stem === "l1-contracts-ci" && !triggers.includes("merge_group"));
  const runsAfterFailure =
    gateExpression === "always()" ||
    (prOnlyGate && /^always\(\)\s*&&\s*github\.event_name\s*==\s*(['"])pull_request\1$/.test(gateExpression));
  if (!runsAfterFailure) {
    findings.push({
      rule: "workflowGate",
      file,
      line: lineOf(gate),
      detail: `gate \`${gate}\` needs \`if: always()\` (optionally with the pull_request event guard)`,
    });
  }
  for (const job of jobs) {
    if (job !== gate && !needs.includes(job)) {
      findings.push({
        rule: "workflowGate",
        file,
        line: lineOf(job),
        detail: `job \`${job}\` is not in the \`needs\` of \`${gate}\``,
      });
    }
  }
  return findings;
}

// ---------- Baseline ----------

// A file's count in a table. Only own keys count: a file named `constructor` inherits nothing.
function countOf(table: Record<string, number> | undefined, file: string): number {
  return table && Object.prototype.hasOwnProperty.call(table, file) ? table[file] : 0;
}

export function countByFile(findings: Finding[]): Baseline {
  const counts: Baseline = {};
  for (const f of findings) {
    const perRule = (counts[f.rule] ??= Object.create(null) as Record<string, number>);
    perRule[f.file] = countOf(perRule, f.file) + 1;
  }
  return counts;
}

export interface Entry {
  rule: Rule;
  file: string;
  found: number;
  allowed: number;
}

export function evaluate(baseline: Baseline, findings: Finding[]): { violations: Entry[]; stale: Entry[] } {
  validateBaseline(baseline);
  const counts = countByFile(findings);
  const violations: Entry[] = [];
  const stale: Entry[] = [];
  for (const rule of Object.keys(RULES) as Rule[]) {
    const files = new Set([...Object.keys(counts[rule] ?? {}), ...Object.keys(baseline[rule] ?? {})]);
    for (const file of [...files].sort()) {
      const found = countOf(counts[rule], file);
      const allowed = countOf(baseline[rule], file);
      if (found > allowed) {
        violations.push({ rule, file, found, allowed });
      } else if (found < allowed) {
        stale.push({ rule, file, found, allowed });
      }
    }
  }
  return { violations, stale };
}

// A baselined file that moved is a file over the baseline plus a stale entry at zero with room for its findings.
export function movedEntries(
  violations: Entry[],
  stale: Entry[],
  existingFiles: ReadonlySet<string> = new Set()
): { rule: Rule; from: string; to: string }[] {
  return violations
    .filter((v) => v.allowed === 0)
    .flatMap((v) =>
      stale
        .filter((s) => s.rule === v.rule && s.found === 0 && s.allowed >= v.found && !existingFiles.has(s.file))
        .map((s) => ({ rule: v.rule, from: s.file, to: v.file }))
    );
}

export function isProtocolProbe(rule: Rule, file: string): boolean {
  return (rule === "tryCatch" || rule === "staticcall") && file.startsWith("l1-contracts/contracts/");
}

// Lowers ordinary counts to what the tree has now. Protocol probes need an explicit reviewed edit.
export function tighten(baseline: Baseline, findings: Finding[]): Baseline {
  validateBaseline(baseline);
  const counts = countByFile(findings);
  const out: Baseline = {};
  for (const rule of Object.keys(RULES) as Rule[]) {
    const perRule: Record<string, number> = Object.create(null);
    for (const file of Object.keys(baseline[rule] ?? {}).sort()) {
      const kept = isProtocolProbe(rule, file)
        ? baseline[rule]![file]
        : Math.min(baseline[rule]![file], countOf(counts[rule], file));
      if (kept > 0) {
        perRule[file] = kept;
      }
    }
    if (Object.keys(perRule).length > 0) {
      out[rule] = perRule;
    }
  }
  return out;
}

// ---------- Tree ----------

function tracked(...pathspecs: string[]): string[] {
  // Untracked files count too, so a new file is checked before its first commit.
  const args = ["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", ...pathspecs];
  const out = execFileSync("git", args, { encoding: "utf8", maxBuffer: 1 << 26 });
  // Skips files deleted in the working tree, and symlinks.
  const isFile = (f: string) => fs.lstatSync(f, { throwIfNoEntry: false })?.isFile() ?? false;
  return [...new Set(out.split("\0"))].filter((f) => f && f !== SELF && isFile(f));
}

export function collect(): Finding[] {
  const errorFiles = registeredErrorFiles();
  const findings: Finding[] = [];
  for (const file of tracked("l1-contracts/*.sol")) {
    findings.push(...lintSolidity(file, fs.readFileSync(file, "utf8"), errorFiles));
  }
  for (const file of tracked(
    "*.ts",
    "*.mts",
    "*.cts",
    "*.js",
    "*.mjs",
    "*.cjs",
    "*.sh",
    "*.bash",
    "*.zsh",
    "*.rs",
    "*.yaml",
    "*.yml",
    "*package.json"
  )) {
    findings.push(...lintText(file, fs.readFileSync(file, "utf8")));
  }
  // An extensionless file is read when it starts with a shebang (`.githooks/pre-push`).
  for (const file of tracked(":(glob)**", ":(exclude,glob)**/*.*")) {
    const src = fs.readFileSync(file, "utf8");
    if (src.startsWith("#!")) {
      findings.push(...lintText(file, src));
    }
  }
  for (const file of tracked(".github/workflows/*.yaml", ".github/workflows/*.yml").filter((f) =>
    WORKFLOW_FILE.test(f)
  )) {
    findings.push(...lintWorkflow(file, fs.readFileSync(file, "utf8")));
  }
  return findings;
}

export interface Report {
  code: number;
  errors: string[];
}

// What a run prints and its exit code, for the baseline in force and the tree's findings.
export function report(
  baseline: Baseline,
  findings: Finding[],
  existingFiles: ReadonlySet<string> = new Set()
): Report {
  const { violations, stale } = evaluate(baseline, findings);
  const errors: string[] = [];
  for (const v of violations) {
    const lines = findings.filter((f) => f.rule === v.rule && f.file === v.file).map((f) => `${f.line} (${f.detail})`);
    errors.push(`\n${v.rule}: ${v.file}: ${v.found} found, ${v.allowed} allowed. Lines: ${lines.join(", ")}`);
  }
  for (const rule of new Set(violations.map((v) => v.rule))) {
    errors.push(`\n${rule}: ${RULES[rule]}`);
  }
  for (const s of stale) {
    errors.push(`${s.rule}: ${s.file}: ${BASELINE_FILE} allows ${s.allowed}, the file has ${s.found}.`);
  }
  const moved = movedEntries(violations, stale, existingFiles);
  for (const m of moved) {
    errors.push(
      `\nIf ${m.from} moved to ${m.to}, rename its ${m.rule} key in ${BASELINE_FILE} first: a move is not a new ` +
        "exception, and `--update` drops the old key."
    );
  }
  if (stale.some((s) => !isProtocolProbe(s.rule, s.file))) {
    errors.push(`\nThe baseline is stale. Run \`yarn conventions-lint --update\` and commit ${BASELINE_FILE}.`);
  }
  // A count-only rename guess never proves a protocol probe is preserved.
  for (const s of stale.filter((s) => isProtocolProbe(s.rule, s.file))) {
    errors.push(
      `\nBut ${s.file} lost a ${s.rule}. A try/catch or \`staticcall\` in a protocol contract is deliberate (a ` +
        "probe of a third-party contract, a precompile call), and removing or rewriting it changes protocol " +
        "behaviour. Restore it, or lower its count only with the PR owner's approval."
    );
  }
  return { code: violations.length > 0 || stale.length > 0 ? 1 : 0, errors };
}

function check(update: boolean): number {
  const root = execFileSync("git", ["rev-parse", "--show-toplevel"], { encoding: "utf8" }).trim();
  process.chdir(root);
  // A link would let `--update` write to a file outside the checkout.
  if (!fs.lstatSync(BASELINE_FILE, { throwIfNoEntry: false })?.isFile()) {
    console.error(`conventions-lint: ${BASELINE_FILE} must be a regular file.`);
    return 1;
  }
  const baseline = validateBaseline(JSON.parse(fs.readFileSync(BASELINE_FILE, "utf8")));
  const findings = collect();
  const existingFiles = new Set(
    Object.values(baseline)
      .flatMap((files) => Object.keys(files ?? {}))
      .filter(fs.existsSync)
  );
  if (update) {
    // A new file renamed over the old one, so another link to it keeps its content and no reader sees half a file.
    const next = `${BASELINE_FILE}.${process.pid}.tmp`;
    fs.writeFileSync(next, JSON.stringify(tighten(baseline, findings), null, 2) + "\n", { flag: "wx" });
    fs.renameSync(next, BASELINE_FILE);
  }
  const { code, errors } = report(update ? tighten(baseline, findings) : baseline, findings, existingFiles);
  for (const e of errors) {
    console.error(e);
  }
  if (code === 0) {
    console.log(`conventions-lint: ${findings.length} known breaks in the baseline, none new.`);
  }
  return code;
}

// ---------- Selftest ----------

function selftest(): number {
  process.chdir(execFileSync("git", ["rev-parse", "--show-toplevel"], { encoding: "utf8" }).trim());
  const failures: string[] = [];
  const expect = (name: string, got: unknown, want: unknown) => {
    if (JSON.stringify(got) !== JSON.stringify(want)) {
      failures.push(`${name}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`);
    }
  };
  const rulesOf = (fs_: Finding[]) => fs_.map((f) => `${f.rule}@${f.line}`);
  const errorFiles = new Set(["l1-contracts/contracts/x/XErrors.sol"]);
  const sol = (body: string) => `contract C {\n${body}\n}`;

  expect(
    "try",
    rulesOf(lintSolidity("a.sol", sol("function f(I _i) external { try _i.g() {} catch {} }"), errorFiles)),
    ["tryCatch@2"]
  );
  expect(
    "staticcall and storage writes",
    rulesOf(
      lintSolidity(
        "a.sol",
        sol(
          "function f(address _t) external {\n (bool ok, ) = _t.staticcall(hex'');\n vm.store(_t, 0, 0);\n" +
            " _t.store(0);\n stdstore.target(_t).sig('x()').checked_write(1);\n" +
            " stdstore.target(_t).sig('y()').checked_write_int(-1);\n}"
        ),
        errorFiles
      )
    ),
    ["staticcall@3", "storageOverride@4", "storageOverride@6", "storageOverride@7"]
  );
  expect(
    "assembly staticcall",
    rulesOf(
      lintSolidity(
        "a.sol",
        sol("function f(address _t) external { assembly { let ok := staticcall(gas(), _t, 0, 0, 0, 0) } }"),
        errorFiles
      )
    ),
    ["staticcall@2"]
  );
  expect(
    "unbraced bodies",
    rulesOf(
      lintSolidity(
        "a.sol",
        sol(
          "function f(uint256 _x) external {\n if (_x == 0) revert();\n if (_x == 1) { revert(); } else revert();\n" +
            " for (uint256 i; i < _x; ++i) _x--;\n while (_x > 0) _x--;\n if (_x == 2) { revert(); } else if (_x == 3) { revert(); }\n" +
            " if (_x == 4) { revert(); } else { revert(); }\n}"
        ),
        errorFiles
      )
    ),
    ["unbracedBody@3", "unbracedBody@4", "unbracedBody@5", "unbracedBody@6"]
  );
  expect(
    "parameters, not returns or locals",
    lintSolidity(
      "a.sol",
      sol(
        "modifier m(uint256 a) { _; }\nfunction f(uint256 _ok, uint256 bad, uint256) external returns (uint256 r) { uint256 l; }"
      ),
      errorFiles
    ).map((f) => `${f.rule}@${f.line}:${f.detail}`),
    ["paramPrefix@2:a", "paramPrefix@3:bad"]
  );
  expect(
    "error outside the errors file",
    rulesOf(lintSolidity("l1-contracts/contracts/x/X.sol", "error E();\ncontract C { error F(); }", errorFiles)),
    ["errorOutsideErrorsFile@1", "errorOutsideErrorsFile@2"]
  );
  expect(
    "error inside the errors file",
    rulesOf(lintSolidity("l1-contracts/contracts/x/XErrors.sol", "// 0x92bbf6e8\nerror E();", errorFiles)),
    []
  );
  expect(
    "natspec in the errors file",
    rulesOf(
      lintSolidity(
        "l1-contracts/contracts/x/XErrors.sol",
        "/// @notice why\n// 0x92bbf6e8\nerror E();\n/** why */\nerror F();",
        errorFiles
      )
    ),
    ["errorNatspec@1", "errorNatspec@4"]
  );
  expect(
    "natspec outside the errors files is another rule's",
    rulesOf(lintSolidity("a.sol", sol("/// @notice f\nfunction f() external {}"), errorFiles)),
    []
  );
  expect(
    "expectRevert without and with an argument",
    rulesOf(
      lintSolidity(
        "a.t.sol",
        sol("function test_f() external {\n vm.expectRevert();\n vm.expectRevert(E.selector);\n t.expectRevert();\n}"),
        errorFiles
      )
    ),
    ["bareExpectRevert@3"]
  );
  expect(
    "re-raising from the length word",
    rulesOf(
      lintSolidity(
        "a.sol",
        sol(
          "function f(bytes memory _d) external {\n assembly { revert(_d, mload(_d)) }\n" +
            " assembly { return(_d, mload(_d)) }\n assembly { revert(add(_d, 0x20), mload(_d)) }\n" +
            " assembly { revert(0, returndatasize()) }\n assembly { revert(_a, mload(_b)) }\n" +
            " assembly { revert(_d, sload(_d)) }\n assembly { revert(f(_d), mload(f)) }\n}"
        ),
        errorFiles
      )
    ),
    ["revertFromLengthWord@3", "revertFromLengthWord@4"]
  );
  let threw = false;
  try {
    lintSolidity("a.sol", "contract C { function f( }", errorFiles);
  } catch {
    threw = true;
  }
  expect("an unparsable file fails closed", threw, true);
  expect(
    "tests declare their errors in the shared test errors file",
    rulesOf(lintSolidity(TEST_ERRORS_FILE, "error E();", registeredErrorFiles())),
    []
  );
  expect(
    "the errors lint's files resolve",
    [...registeredErrorFiles()].filter((f) => !fs.existsSync(f)),
    []
  );

  expect("setStorageAt", rulesOf(lintText("a.ts", "await p.send('anvil_setStorageAt', [a, s, v]);")), [
    "storageOverride@1",
  ]);
  expect("inline ABI", rulesOf(lintText("a.ts", "const abi = ['function f(uint256 x) view returns (address)'];")), [
    "inlineAbi@1",
  ]);
  expect(
    "inline JSON ABI",
    rulesOf(lintText("a.ts", "const abi = [\n  {\n    type: 'function',\n    name: 'f',\n    inputs: [],\n  },\n];")),
    ["inlineAbi@3"]
  );
  expect(
    "inline JSON ABI with quoted keys",
    rulesOf(lintText("a.ts", "const abi = [{ 'inputs': [], 'name': 'f', 'type': 'function' }];")),
    ["inlineAbi@1"]
  );
  expect(
    "inline JSON ABI with TypeScript assertions",
    rulesOf(
      lintText(
        "a.ts",
        "const a = [{ type: \u0022function\u0022 as const, inputs: [] }];\n" +
          "const b = [{ type: \u0022event\u0022, inputs: ([] as const) }];\n" +
          "const c = [{ type: (\u0022error\u0022 satisfies string), inputs: [] }];"
      )
    ),
    ["inlineAbi@1", "inlineAbi@2", "inlineAbi@3"]
  );
  for (const [label, source] of [
    ["asserted inputs", "const abi = [{ type: 'event', inputs: ([] as const) }];"],
    ["satisfies type", "const abi = [{ type: ('error' satisfies string), inputs: [] }];"],
    ["angle-bracket type", "const abi = [{ type: <string>'function', inputs: [] }];"],
  ]) {
    expect(`inline JSON ABI with standalone ${label}`, rulesOf(lintText("a.ts", source)), ["inlineAbi@1"]);
  }
  expect(
    "unrelated TypeScript objects do not form one ABI",
    rulesOf(lintText("a.ts", "const result = { type: 'error', message: 'failed' };\nconst options = { inputs: [] };")),
    []
  );
  expect("a `type` field without an ABI's `inputs`", rulesOf(lintText("a.ts", "return { type: 'error', e };")), []);
  expect(
    "a fragment whose parameters span lines",
    rulesOf(lintText("a.ts", "const abi = [\n  `function f(\n    uint256 x\n  ) view returns (uint256)`,\n];")),
    ["inlineAbi@2"]
  );
  expect(
    "a fragment after an escaped line break",
    rulesOf(lintText("a.ts", "const abi = [\n  '\\n  event E(\\n    uint256 indexed x\\n  )',\n];")),
    ["inlineAbi@2"]
  );
  // An ABI is read from the decoded text of its literals, so escapes and line continuations hide none.
  for (const source of [
    "const abi = ['\\\nfunction f(uint256 x) view returns (uint256)'];",
    "const abi = ['func\\\ntion f(uint256 x) view returns (uint256)'];",
    "const abi = ['\\u0065vent E(uint256 x)'];",
    "const abi = [{ 't\\x79pe': 'function', inputs: [] }];",
    "const abi = [{ type: 'function', 'in\\\nputs': [] }];",
  ]) {
    expect(`an ABI written with escapes: ${source}`, rulesOf(lintText("a.ts", source)), ["inlineAbi@1"]);
  }
  expect(
    "Solidity source or a template with a substitution across lines is not an ABI",
    rulesOf(
      lintText("a.ts", "const a = `\nfunction f(\n  uint256 x\n) public {\n}\n`;\nconst b = `function ${n}(\n)`;")
    ),
    []
  );
  expect(
    "inline event and error",
    rulesOf(lintText("a.ts", "const e = 'event E(uint256 indexed x)';\nconst r = \"error F()\";")),
    ["inlineAbi@1", "inlineAbi@2"]
  );
  expect("inline ABI in the ABI module", rulesOf(lintText([...ABI_MODULES][0], "const abi = ['function f()'];")), []);
  expect("inline ABI is a TypeScript rule", rulesOf(lintText("a.sh", "echo 'function f()'")), []);
  expect("a sol! block in Rust", rulesOf(lintText("src/x.rs", "alloy::sol! {\n    function f();\n}")), ["inlineAbi@1"]);
  expect("a sol! block in the Rust ABI module", rulesOf(lintText("protocol-ops/src/common/abi.rs", "sol! {")), []);
  expect("a sol! block named in a comment", rulesOf(lintText("src/x.rs", "/// the `sol!` block")), []);
  expect("a sol! block commented out", rulesOf(lintText("src/x.rs", "// alloy::sol! {")), []);
  expect("Solidity source in a string is not an ABI", rulesOf(lintText("a.ts", "'function f() public pure {',")), []);
  expect(
    "code quoted in a message is not an ABI",
    rulesOf(lintText("a.ts", "throw new Error(`no \\`function f()\\``);")),
    []
  );
  expect(
    "an ABI example in a comment is not an ABI",
    rulesOf(
      lintText("a.ts", "// ABI example: ['function balanceOf(address) view returns (uint256)']\n/* 'event E()' */")
    ),
    []
  );
  expect(
    "the ABI modules exist",
    [...ABI_MODULES].filter((f) => !fs.existsSync(f)),
    []
  );

  const wf = (needs: string) =>
    `on:\n  pull_request:\njobs:\n  a:\n    runs-on: x\n  b:\n    runs-on: x\n  w-verified:\n    needs: ${needs}\n    if: always()\n`;
  expect("gate lists every job", lintWorkflow("w.yaml", wf("[a, b]")), []);
  expect(
    "a required gate without always can be skipped",
    rulesOf(lintWorkflow("w.yaml", wf("[a, b]").replace("    if: always()\n", ""))),
    ["workflowGate@8"]
  );
  expect(
    "a required gate with success() can be skipped",
    rulesOf(lintWorkflow("w.yaml", wf("[a, b]").replace("always()", "success()"))),
    ["workflowGate@8"]
  );
  expect(
    "a required gate conditioned on a successful need can be skipped",
    rulesOf(lintWorkflow("w.yaml", wf("[a, b]").replace("always()", "always() && needs.a.result == 'success'"))),
    ["workflowGate@8"]
  );
  expect(
    "a required gate with a pull_request guard still runs after failed needs",
    lintWorkflow("w.yaml", wf("[a, b]").replace("always()", "${{ always() && github.event_name == 'pull_request' }}")),
    []
  );
  expect(
    "a multi-event artifact gate cannot use the PR-only condition",
    rulesOf(
      lintWorkflow(
        "pre-merge-checks.yaml",
        wf("[a, b]")
          .replace("  pull_request:\n", "  pull_request:\n  merge_group:\n  workflow_dispatch:\n")
          .replace("w-verified", "pre-merge-verified")
          .replace("always()", "always() && github.event_name == 'pull_request'")
      )
    ),
    ["workflowGate@10"]
  );
  expect(
    "the l1 contracts PR-only gate may guard a multi-event workflow",
    lintWorkflow(
      "l1-contracts-ci.yaml",
      wf("[a, b]")
        .replace("  pull_request:\n", "  pull_request:\n  push:\n  workflow_dispatch:\n")
        .replace("w-verified", "l1-contracts-ci-verified")
        .replace("always()", "always() && github.event_name == 'pull_request'")
    ),
    []
  );
  expect(
    "the l1 gate cannot stay PR-only if merge_group is added",
    rulesOf(
      lintWorkflow(
        "l1-contracts-ci.yaml",
        wf("[a, b]")
          .replace("  pull_request:\n", "  pull_request:\n  merge_group:\n")
          .replace("w-verified", "l1-contracts-ci-verified")
          .replace("always()", "always() && github.event_name == 'pull_request'")
      )
    ),
    ["workflowGate@9"]
  );
  expect("gate misses a job", rulesOf(lintWorkflow("w.yaml", wf("[a]"))), ["workflowGate@6"]);
  expect(
    "several jobs on pull_request, no gate",
    rulesOf(lintWorkflow("w.yaml", "on:\n  pull_request:\njobs:\n  a:\n    runs-on: x\n  b:\n    runs-on: x\n")),
    ["workflowGate@1"]
  );
  for (const on of ["pull_request", "[pull_request, push]"]) {
    expect(
      `several jobs on \`on: ${on}\`, no gate`,
      rulesOf(lintWorkflow("w.yaml", `on: ${on}\njobs:\n  a:\n    runs-on: x\n  b:\n    runs-on: x\n`)),
      ["workflowGate@1"]
    );
  }
  expect(
    "the required gate lists even another verified job",
    rulesOf(
      lintWorkflow("w.yaml", wf("[a, b]").replace("  w-verified:", "  x-verified:\n    needs: [a, b]\n  w-verified:"))
    ),
    ["workflowGate@8"]
  );
  expect("one job needs no gate", lintWorkflow("w.yaml", "on: pull_request\njobs:\n  a:\n    runs-on: x\n"), []);
  expect(
    "several jobs off pull_request need no gate",
    lintWorkflow("w.yaml", "on:\n  workflow_dispatch:\njobs:\n  a:\n    runs-on: x\n  b:\n    runs-on: x\n"),
    []
  );

  const f = (rule: Rule, file: string): Finding => ({ rule, file, line: 1, detail: "" });
  const two = [f("tryCatch", "a.sol"), f("tryCatch", "a.sol")];
  expect("within the baseline", evaluate({ tryCatch: { "a.sol": 2 } }, two), { violations: [], stale: [] });
  expect("over the baseline", evaluate({ tryCatch: { "a.sol": 1 } }, two).violations, [
    { rule: "tryCatch", file: "a.sol", found: 2, allowed: 1 },
  ]);
  expect("a new file", evaluate({}, two).violations, [{ rule: "tryCatch", file: "a.sol", found: 2, allowed: 0 }]);
  expect("a stale baseline", evaluate({ tryCatch: { "a.sol": 3 } }, two).stale, [
    { rule: "tryCatch", file: "a.sol", found: 2, allowed: 3 },
  ]);
  expect("a cleaned or deleted file", evaluate({ tryCatch: { "gone.sol": 1 } }, []).stale, [
    { rule: "tryCatch", file: "gone.sol", found: 0, allowed: 1 },
  ]);
  const moved = (allowed: number) => {
    const { violations, stale } = evaluate({ tryCatch: { "old.sol": allowed } }, two);
    return movedEntries(violations, stale);
  };
  expect("a moved file", moved(3), [{ rule: "tryCatch", from: "old.sol", to: "a.sol" }]);
  expect("a moved file that gained a finding", moved(1), []);
  const notMoved = (baseline: Baseline, findings: Finding[], existingFiles: ReadonlySet<string> = new Set()) => {
    const { violations, stale } = evaluate(baseline, findings);
    return movedEntries(violations, stale, existingFiles);
  };
  expect(
    "no move without a new file, an emptied old one and the same rule",
    [
      notMoved({ tryCatch: { "a.sol": 1, "old.sol": 2 } }, two),
      notMoved({ tryCatch: { "old.sol": 3 } }, [...two, f("tryCatch", "old.sol")]),
      notMoved({ staticcall: { "old.sol": 2 } }, two),
      notMoved({ tryCatch: { [SELF]: 2 } }, two, new Set([SELF])),
    ],
    [[], [], [], []]
  );
  const has = (r: Report, part: string) => r.errors.findIndex((e) => e.includes(part));
  expect("a clean run", report({ tryCatch: { "a.sol": 2 } }, two), { code: 0, errors: [] });
  const over = report({ tryCatch: { "a.sol": 1 } }, two);
  expect("a run over the baseline", [over.code, has(over, RULES.tryCatch) >= 0], [1, true]);
  expect("a run on a stale baseline", report({ tryCatch: { "a.sol": 3 } }, two).code, 1);
  const probe = (to: string) => {
    const r = report({ staticcall: { "l1-contracts/contracts/old.sol": 1 } }, [f("staticcall", to)]);
    const hint = has(r, "moved to");
    return [r.code, hint >= 0, has(r, "lost a") >= 0];
  };
  expect("a protocol probe moved with its file still needs review", probe("l1-contracts/contracts/new.sol"), [
    1,
    true,
    true,
  ]);
  expect("a protocol probe gone, a test probe new", probe("l1-contracts/test/new.t.sol"), [1, true, true]);
  expect("tighten lowers", tighten({ tryCatch: { "a.sol": 3, "b.sol": 1 } }, two), { tryCatch: { "a.sol": 2 } });
  expect(
    "tighten leaves a protocol probe for explicit review",
    tighten({ staticcall: { "l1-contracts/contracts/Probe.sol": 2 } }, [
      f("staticcall", "l1-contracts/contracts/Probe.sol"),
    ]),
    { staticcall: { "l1-contracts/contracts/Probe.sol": 2 } }
  );
  expect(
    "a protocol contract's probes",
    [
      isProtocolProbe("tryCatch", "l1-contracts/contracts/a.sol"),
      isProtocolProbe("staticcall", "l1-contracts/contracts/a.sol"),
      isProtocolProbe("tryCatch", "l1-contracts/deploy-scripts/a.sol"),
      isProtocolProbe("paramPrefix", "l1-contracts/contracts/a.sol"),
    ],
    [true, true, false, false]
  );
  expect(
    "a file named like an Object property still counts",
    [
      evaluate({}, [f("tryCatch", "constructor")]).violations.length,
      evaluate({ tryCatch: { "a.sol": 1 } }, [f("tryCatch", "a.sol"), f("tryCatch", "constructor")]).violations.length,
      evaluate({ tryCatch: { constructor: 1 } }, [f("tryCatch", "constructor")]).violations.length,
      countByFile([f("tryCatch", "__proto__")]).tryCatch?.["__proto__"],
      tighten({ tryCatch: { ["__proto__"]: 2 } }, [f("tryCatch", "__proto__")]),
    ],
    [1, 1, 0, 1, { tryCatch: { ["__proto__"]: 1 } }]
  );
  expect("tighten never raises or adds", tighten({ tryCatch: { "a.sol": 1 } }, [...two, f("staticcall", "c.sol")]), {
    tryCatch: { "a.sol": 1 },
  });
  const invalidBaselines: unknown[] = [
    null,
    [],
    { missingRule: { "a.sol": 1 } },
    { tryCatch: [] },
    { tryCatch: { "a.sol": "2" } },
    { tryCatch: { "a.sol": 0 } },
    { tryCatch: { "a.sol": -1 } },
    { tryCatch: { "a.sol": Number.MAX_SAFE_INTEGER + 1 } },
  ];
  for (const [i, baseline] of invalidBaselines.entries()) {
    let failed = false;
    try {
      report(baseline as Baseline, two);
    } catch {
      failed = true;
    }
    expect(`invalid baseline ${i} fails closed`, failed, true);
  }

  // Exercise the same entry point as `yarn conventions-lint --update` in a scratch Git tree.
  // Outside the checkout, so a concurrent `yarn lint:check` there never sees its files.
  const cliRoot = fs.mkdtempSync(path.join(os.tmpdir(), "conventions-lint-cli-"));
  expect("the CLI tree is outside the checkout", path.relative(process.cwd(), cliRoot).startsWith(".."), true);
  try {
    execFileSync("git", ["init", "-q", cliRoot]);
    const probeFile = "l1-contracts/contracts/Probe.sol";
    fs.mkdirSync(path.join(cliRoot, "l1-contracts/contracts"), { recursive: true });
    fs.writeFileSync(
      path.join(cliRoot, probeFile),
      "contract Probe { function f(address t) external { t.staticcall(hex''); } }\n"
    );
    // A config there, as a stray one in a shared temp directory would be, is not ts-node's.
    fs.writeFileSync(path.join(cliRoot, "tsconfig.json"), JSON.stringify({ extends: "./missing.json" }));
    const initial = { staticcall: { [probeFile]: 2 }, paramPrefix: { [probeFile]: 2 } };
    const elsewhere = path.join(cliRoot, "elsewhere.json");
    const readJson = (file: string) => JSON.parse(fs.readFileSync(file, "utf8")) as unknown;
    fs.writeFileSync(elsewhere, JSON.stringify(initial));
    fs.linkSync(elsewhere, path.join(cliRoot, BASELINE_FILE));
    const run = (arg: string, preload?: string) =>
      spawnSync(
        process.execPath,
        [...(preload ? ["-r", preload] : []), "-r", require.resolve("ts-node/register"), __filename, arg],
        {
          cwd: cliRoot,
          encoding: "utf8",
          // ts-node finds its config and the compiler from the checkout, not from the shared temp directory.
          env: { ...process.env, TS_NODE_CWD: __dirname },
        }
      );
    const updated = run("--update");
    expect(
      "CLI update lowers an ordinary count but retains a lost protocol probe",
      [
        updated.status,
        updated.stderr.includes("lost a staticcall"),
        readJson(path.join(cliRoot, BASELINE_FILE)),
        readJson(elsewhere),
      ],
      [1, true, { staticcall: { [probeFile]: 2 }, paramPrefix: { [probeFile]: 1 } }, initial]
    );
    const preload = path.join(cliRoot, "preload.cjs");
    fs.writeFileSync(
      preload,
      "const fs = require('fs'); const path = require('path'); " +
        "fs.symlinkSync('elsewhere.json', path.join(process.cwd(), 'conventions-lint.json.' + process.pid + '.tmp'));"
    );
    const linkedTemp = run("--update", preload);
    expect("CLI never follows a pre-existing temp link", [linkedTemp.status, readJson(elsewhere)], [1, initial]);
    fs.rmSync(path.join(cliRoot, BASELINE_FILE));
    fs.symlinkSync("elsewhere.json", path.join(cliRoot, BASELINE_FILE));
    const symlinked = run("--update");
    expect(
      "CLI refuses a symlinked baseline",
      [symlinked.status, symlinked.stderr.includes("must be a regular file"), readJson(elsewhere)],
      [1, true, initial]
    );
    fs.rmSync(path.join(cliRoot, BASELINE_FILE));
    fs.writeFileSync(path.join(cliRoot, BASELINE_FILE), JSON.stringify({ staticcall: { [probeFile]: "invalid" } }));
    const malformed = run("--check");
    expect(
      "CLI rejects malformed counts",
      [malformed.status, malformed.stderr.includes("positive safe-integer")],
      [1, true]
    );
    fs.writeFileSync(
      path.join(cliRoot, BASELINE_FILE),
      JSON.stringify({ staticcall: { [probeFile]: 1 }, paramPrefix: { [probeFile]: 1 } })
    );
    // GitHub runs only the workflows directly in `.github/workflows/`.
    const ungated = "on: pull_request\njobs:\n  a: {}\n  b: {}\n";
    fs.mkdirSync(path.join(cliRoot, ".github/workflows/fixtures"), { recursive: true });
    fs.writeFileSync(path.join(cliRoot, ".github/workflows/ungated.yml"), ungated);
    fs.writeFileSync(path.join(cliRoot, ".github/workflows/fixtures/sample.yml"), ungated);
    fs.mkdirSync(path.join(cliRoot, "scripts"), { recursive: true });
    fs.writeFileSync(path.join(cliRoot, "scripts/reset.sh"), "cast rpc anvil_setStorageAt $A $S $V\n");
    fs.writeFileSync(path.join(cliRoot, "scripts/reset.zsh"), "cast rpc anvil_setStorageAt $A $S $V\n");
    fs.writeFileSync(
      path.join(cliRoot, "scripts/reset-slot"),
      "#!/usr/bin/env bash\ncast rpc anvil_setStorageAt $A $S $V\n"
    );
    fs.writeFileSync(path.join(cliRoot, "scripts/NOTES"), "anvil_setStorageAt is not called here\n");
    fs.mkdirSync(path.join(cliRoot, "test/interop"), { recursive: true });
    fs.writeFileSync(
      path.join(cliRoot, "test/interop/package.json"),
      JSON.stringify({ scripts: { "test:upgrade": "cast rpc anvil_setStorageAt $A $S $V && mocha" } })
    );
    const gate = run("--check");
    expect(
      "CLI reports a workflow without a gate only where GitHub runs it, and reads scripts and package manifests",
      [
        gate.status,
        gate.stderr.includes("workflowGate: .github/workflows/ungated.yml"),
        gate.stderr.includes("sample.yml"),
        gate.stderr.includes("storageOverride: scripts/reset.sh"),
        gate.stderr.includes("storageOverride: scripts/reset.zsh"),
        gate.stderr.includes("storageOverride: scripts/reset-slot"),
        gate.stderr.includes("NOTES"),
        gate.stderr.includes("storageOverride: test/interop/package.json"),
      ],
      [1, true, false, true, true, true, false, true]
    );
  } finally {
    fs.rmSync(cliRoot, { recursive: true, force: true });
  }

  if (failures.length > 0) {
    console.error(`conventions-lint --selftest: ${failures.length} failure(s):`);
    for (const failure of failures) {
      console.error(`  ${failure}`);
    }
    return 1;
  }
  console.log("conventions-lint --selftest: rule tests pass.");
  return 0;
}

function main(): void {
  if (process.argv.includes("--selftest")) {
    process.exit(selftest());
  }
  process.exit(check(process.argv.includes("--update")));
}

if (require.main === module) {
  main();
}
