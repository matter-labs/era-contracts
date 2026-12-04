import * as assert from "assert/strict";
import { upgradeAnvilStateDump } from "../../src/core/state-dump-compat";
import { createSuite } from "./harness";

const { test, run } = createSuite("state-dump-compat");

function dumpWith(transaction: Record<string, unknown>): Record<string, unknown> {
  return { blocks: [{ transactions: [{ transaction, impersonated_sender: null }] }] };
}

test("rewrites an EIP-1559 variant to the typed form", () => {
  const dump = dumpWith({ EIP1559: { chainId: "0x1", nonce: "0x5", yParity: "0x1" } });
  assert.equal(upgradeAnvilStateDump(dump), 1);
  assert.deepEqual(dump, dumpWith({ type: "0x2", chainId: "0x1", nonce: "0x5", yParity: "0x1" }));
});

test("rewrites a legacy variant with an EIP-155 v", () => {
  // chain id 31337 (0x7a69), odd parity: v = 31337 * 2 + 35 + 1.
  const dump = dumpWith({ Legacy: { chainId: "0x7a69", nonce: "0x0", yParity: "0x1" } });
  assert.equal(upgradeAnvilStateDump(dump), 1);
  assert.deepEqual(dump, dumpWith({ type: "0x0", chainId: "0x7a69", nonce: "0x0", v: "0xf4f6" }));
});

test("rewrites a pre-EIP-155 legacy variant with v 27 or 28", () => {
  const dump = dumpWith({ Legacy: { nonce: "0x0", yParity: "0x0" } });
  upgradeAnvilStateDump(dump);
  assert.deepEqual(dump, dumpWith({ type: "0x0", nonce: "0x0", v: "0x1b" }));
});

test("leaves typed transactions and dumps without history alone", () => {
  const typed = dumpWith({ type: "0x2", chainId: "0x1" });
  assert.equal(upgradeAnvilStateDump(typed), 0);
  assert.deepEqual(typed, dumpWith({ type: "0x2", chainId: "0x1" }));
  const accountsOnly = { accounts: {} };
  assert.equal(upgradeAnvilStateDump(accountsOnly), 0);
  assert.deepEqual(accountsOnly, { accounts: {} });
});

run();
