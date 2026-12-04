/**
 * Anvil v1.5.1 dumped each block transaction as a single-key variant (`{"EIP1559": {...}}`), with `yParity` on
 * legacy ones. The pinned anvil reads the typed form (`{"type": "0x2", ...}`) and an EIP-155 `v` on legacy ones,
 * so committed dumps written by v1.5.1 are rewritten when they are loaded; the files themselves stay as dumped.
 */

const TX_TYPE_BY_V151_VARIANT: Record<string, string> = {
  Legacy: "0x0",
  EIP2930: "0x1",
  EIP1559: "0x2",
  EIP4844: "0x3",
  EIP7702: "0x4",
};

type Json = Record<string, unknown>;

function toTypedTransaction(variant: string, fields: Json): Json {
  const typed: Json = { type: TX_TYPE_BY_V151_VARIANT[variant], ...fields };
  if (variant === "Legacy") {
    const parity = BigInt((typed.yParity as string | undefined) ?? "0x0");
    delete typed.yParity;
    const chainId = typed.chainId as string | undefined;
    const v = chainId !== undefined ? BigInt(chainId) * 2n + 35n + parity : 27n + parity;
    typed.v = `0x${v.toString(16)}`;
  }
  return typed;
}

/**
 * Rewrites the v1.5.1 transaction encoding in `dump`'s block history to the typed form, in place, and returns how
 * many transactions it rewrote. Dumps already in the typed form are left as they are.
 */
export function upgradeAnvilStateDump(dump: Json): number {
  let rewritten = 0;
  for (const block of (dump.blocks as Json[] | undefined) ?? []) {
    for (const entry of (block.transactions as Json[] | undefined) ?? []) {
      const transaction = entry.transaction as Json | undefined;
      if (transaction === undefined) {
        continue;
      }
      const keys = Object.keys(transaction);
      if (keys.length === 1 && keys[0] in TX_TYPE_BY_V151_VARIANT) {
        entry.transaction = toTypedTransaction(keys[0], transaction[keys[0]] as Json);
        rewritten += 1;
      }
    }
  }
  return rewritten;
}
