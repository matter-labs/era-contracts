import * as assert from "assert/strict";
import { spawnSync } from "child_process";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import { createSuite } from "./harness";

const { test, run } = createSuite("cleanup");

function runCleanup(listenerPid?: number, ignoresTerm = false) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "anvil-cleanup-"));
  const directory = path.join(root, "l1-contracts/test/anvil-interop");
  const eventLog = path.join(root, "events");
  const mocks = path.join(root, "mocks.sh");
  try {
    fs.mkdirSync(path.join(directory, "config"), { recursive: true });
    fs.copyFileSync(path.resolve(__dirname, "../../cleanup.sh"), path.join(directory, "cleanup.sh"));
    fs.writeFileSync(path.join(directory, "config/anvil-config.json"), JSON.stringify({ chains: [{ port: 10000 }] }));
    fs.writeFileSync(eventLog, "");
    // Simulate the listener and record signals and waits without touching real processes.
    fs.writeFileSync(
      mocks,
      `kill() {
  printf 'kill %s\\n' "$*" >> "$EVENT_LOG"
  if [ "$2" = "$LISTENER_PID" ] && { [ "$1" = "-9" ] || [ "$IGNORES_TERM" = "false" ]; }; then
    touch "$STOPPED"
  fi
}
lsof() {
  if [ "$2" = ":10100" ] && [ -n "$LISTENER_PID" ] && [ ! -f "$STOPPED" ]; then
    echo "$LISTENER_PID"
  else
    return 1
  fi
}
sleep() { printf 'sleep %s\\n' "$1" >> "$EVENT_LOG"; }
`
    );
    const result = spawnSync("bash", [path.join(directory, "cleanup.sh")], {
      env: {
        ...process.env,
        BASH_ENV: mocks,
        EVENT_LOG: eventLog,
        IGNORES_TERM: String(ignoresTerm),
        LISTENER_PID: listenerPid?.toString() ?? "",
        STOPPED: path.join(root, "stopped"),
        ANVIL_INTEROP_PORT_OFFSET: "100",
        ANVIL_INTEROP_RUN_SUFFIX: "",
      },
      encoding: "utf8",
    });
    return {
      status: result.status,
      events: fs.readFileSync(eventLog, "utf8").trim().split("\n").filter(Boolean),
    };
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
}

test("stops only the configured offset listener", () => {
  const listenerPid = 2147483646;
  const result = runCleanup(listenerPid);
  assert.equal(result.status, 0);
  assert.deepEqual(result.events, [`kill -TERM ${listenerPid}`, "sleep 2"]);
});

test("waits after SIGKILL when the listener ignores SIGTERM", () => {
  const listenerPid = 2147483646;
  const result = runCleanup(listenerPid, true);
  assert.equal(result.status, 0);
  assert.deepEqual(result.events, [`kill -TERM ${listenerPid}`, "sleep 2", `kill -9 ${listenerPid}`, "sleep 1"]);
});

test("skips signals and waits when configured ports are empty", () => {
  const result = runCleanup();
  assert.equal(result.status, 0);
  assert.deepEqual(result.events, []);
});

run();
