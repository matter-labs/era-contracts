# Era execution multisig (2FA)

`EraMultisigValidator` sits between an Era chain's executor and its `ValidatorTimelock`. Commit, prove
and revert calls pass through. `executeBatchesSharedBridge` passes only once `threshold` members have
approved the EIP-712 hash of its exact arguments (`calculateHash`). Each member runs an independent
node that rebuilds the execute calldata from its own state and approves the hash only if it matches.

## One-time keys

Members sign approvals with one-time ECDSA keys, so that the multisig keeps working if secp256k1 keys
can be derived from public keys, by a quantum computer or a new classical algorithm. An address is a
hash of a public key: a key that has not signed yet exposes nothing to attack, and once it has signed,
the contract never accepts it again.

- A member is the Merkle root of its pool of key addresses (`executionMultisigMember`). The tree is
  OpenZeppelin's `StandardMerkleTree` of `address` values: leaf `keccak256(bytes.concat(keccak256(abi.encode(key))))`,
  sorted pair hashing. Anyone can check a root with
  `StandardMerkleTree.of(keys.map(k => [k]), ["address"]).root`.
- `approveHash(keysRoot, hash, signature, proof)` takes a 65-byte low-s signature of `hash` by a key
  and the proof that the key is in the member's pool. It marks the key as used (`usedKeys`), across all
  pools, and records one approval for the member. A member approves a hash at most once, whichever of
  its keys signs.
- The signature authorizes the approval, so anyone can submit it. A member's node sends it from a
  separate account that only pays gas.
- `getApprovals` counts approvals from current members only. To rotate to a new pool before the old
  one runs out, the owner removes the old root and adds the new one in one
  `changeExecutionMultisigMember` call. The old root's approvals stop counting, and the node approves
  pending hashes again with the new pool.

## Rules for members

- Derive the pool on hardened paths and never share an extended public key above them, or one key
  reveals the others. The en-2fa server uses `m/44'/60'/<account>'/0/0` with one account per key.
- Use a pool only for one validator: never send a transaction from its keys, and never reuse them on
  another contract or chain.
- A key is exposed from the moment its signature leaves the node until the approval is mined. Submit
  approvals through a private RPC, and keep signing with a key until one of its approvals lands, so
  that no exposed key stays unused.

## Upgrading from address members

Earlier versions counted approvals from member addresses. Their storage is kept but unused: after an
upgrade, the owner registers the members' roots, and pending hashes need new approvals.
