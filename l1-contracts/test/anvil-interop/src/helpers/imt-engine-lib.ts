/**
 * Off-chain port of the on-chain IndexedMerkleTree/FullMerkle plus builders for the {ImtProof}
 * structs that AtomicFlowManager / AtomicInteropProof verify. Must stay bit-for-bit compatible with
 * IndexedMerkleTree.sol / FullMerkle.sol and the on-chain id derivations (flowId / participationValue).
 * See {protocol-docs/atomicity/README.md#off-chain-tooling} and {protocol-docs/message-root.md#indexed-merkle-tree-indexedmerkletree}.
 */

import type { providers, Wallet } from "ethers";
import { BigNumber, Contract, utils } from "ethers";
import { getAbi } from "../core/contracts";

/** Domain tag for participation values: bytes4(keccak256("AtomicInterop.participation.v1")). */
export const ATOMIC_PARTICIPATION_LEAF_TAG: string = utils
  .keccak256(utils.toUtf8Bytes("AtomicInterop.participation.v1"))
  .slice(0, 10);

/** The AtomicFlowPreimage.version new flows are sent in — mirrors ATOMIC_FLOW_PREIMAGE_VERSION_ACCEPTED in
 *  IAtomicInterop.sol. See {protocol-docs/atomicity/acceptance.md}. */
export const ATOMIC_FLOW_PREIMAGE_VERSION_ACCEPTED = "0x02";

/** Indexed-tree leaf, fields as uint256 decimal strings, in the on-chain field order. */
export interface IMTLeaf {
  value: string;
  nextIndex: string;
  nextValue: string;
}

/**
 * Mirror of `ImtProof` in IAtomicInterop.sol, used for both inclusion and non-inclusion. For
 * inclusion `leaf` is the value's own leaf; for non-inclusion it is the low-nullifier (predecessor)
 * leaf. See {protocol-docs/atomicity/proofs.md} for the proof semantics.
 */
export interface ImtProof {
  sourceChainId: string;
  batchNumber: string;
  chainImtRoot: string;
  /** Timeout-branch selector: true authenticates against the batch-BEGIN root, false the batch-END
   * root; ignored by the finality path. */
  provesAgainstBeginRoot: boolean;
  settlementProof: string[];
  leaf: IMTLeaf;
  imtLeafIndex: number;
  imtProof: string[];
}

// ── Leaf / id derivations (must match AtomicInteropProof / AtomicFlowManager) ──────────────

/** The single value `chainId` inserts into its IMT for an accepted flow, as a 0x bytes32 (also a valid uint256). */
export function participationValue(flowId: string, chainId: BigNumber | number | string): string {
  return utils.keccak256(
    utils.defaultAbiCoder.encode(["bytes4", "bytes32", "uint256"], [ATOMIC_PARTICIPATION_LEAF_TAG, flowId, chainId])
  );
}

/** Leaf hash in the engine's canonical layout: keccak256(abi.encode(value, nextIndex, nextValue)). */
export function indexedLeafHash(leaf: IMTLeaf): string {
  return utils.keccak256(
    utils.defaultAbiCoder.encode(["uint256", "uint256", "uint256"], [leaf.value, leaf.nextIndex, leaf.nextValue])
  );
}

/**
 * Mirror of the Solidity `AtomicFlowPreimage` struct. `legBundleHashes` must be strictly ascending; `legSourceChainIds`
 * holds the legs' source chains and `legDestinationChainIds` their destination chains, both aligned with
 * `legBundleHashes` ({protocol-docs/atomicity/acceptance.md#commitments}); `deadline` is a settlement-layer
 * timestamp.
 */
export interface AtomicFlowPreimage {
  version: string;
  deadline: number;
  settlementLayerChainId: BigNumber | number | string;
  legBundleHashes: string[];
  legSourceChainIds: (BigNumber | number | string)[];
  legDestinationChainIds: (BigNumber | number | string)[];
}

/** One leg of an atomic flow: its bundle hash and its source and destination chain ids. */
export interface AtomicFlowLeg {
  hash: string;
  source: BigNumber | number | string;
  dest: BigNumber | number | string;
}

/**
 * Builds an accepted flow's preimage from its legs, sorted by ascending bundle hash so each leg's chain ids stay
 * aligned with it (sorting them independently would misalign them). The only place the preimage layout is built.
 */
export function buildFlowPreimage(
  legs: AtomicFlowLeg[],
  deadline: number,
  settlementLayerChainId: BigNumber | number | string = DEFAULT_SL_CHAIN_ID
): AtomicFlowPreimage {
  const sorted = [...legs].sort((a, b) => (BigNumber.from(a.hash).lt(BigNumber.from(b.hash)) ? -1 : 1));
  return {
    version: ATOMIC_FLOW_PREIMAGE_VERSION_ACCEPTED,
    deadline,
    settlementLayerChainId,
    legBundleHashes: sorted.map((l) => l.hash),
    legSourceChainIds: sorted.map((l) => l.source),
    legDestinationChainIds: sorted.map((l) => l.dest),
  };
}

/** The Solidity tuple type of `AtomicFlowPreimage`, in struct field order. */
const FLOW_PREIMAGE_TUPLE_TYPE = "tuple(bytes1,uint64,uint256,bytes32[],uint256[],uint256[])";

/**
 * flowId = keccak256(abi.encode(preimage)) — the ABI encoding of the whole `AtomicFlowPreimage`
 * struct (version first), matching {AtomicFlowManager._validateAndComputeFlowId}.
 */
export function computeFlowId(preimage: AtomicFlowPreimage): string {
  return utils.keccak256(utils.defaultAbiCoder.encode([FLOW_PREIMAGE_TUPLE_TYPE], [flowPreimageTuple(preimage)]));
}

/**
 * The flow's participating chains: the distinct `legSourceChainIds` then `legDestinationChainIds`, in order of first
 * appearance (finality proof order).
 */
export function participatingChains(preimage: AtomicFlowPreimage): string[] {
  const chains = [...preimage.legSourceChainIds, ...preimage.legDestinationChainIds];
  return [...new Set(chains.map((id) => BigNumber.from(id).toString()))];
}

/**
 * Encode an {AtomicFlowPreimage} as its Solidity tuple: (version, deadline, settlementLayerChainId, legBundleHashes,
 * legSourceChainIds, legDestinationChainIds).
 */
export function flowPreimageTuple(preimage: AtomicFlowPreimage): unknown[] {
  return [
    preimage.version,
    preimage.deadline,
    BigNumber.from(preimage.settlementLayerChainId),
    preimage.legBundleHashes,
    preimage.legSourceChainIds.map((c) => BigNumber.from(c)),
    preimage.legDestinationChainIds.map((c) => BigNumber.from(c)),
  ];
}

// ── Dynamic-height FullMerkle port (leaf hashing / root / path) ───────────────────

/** efficientHash(a, b) = keccak256(a ++ b) over the two 32-byte siblings — matches Merkle.sol. */
function efficientHash(left: string, right: string): string {
  return utils.keccak256(utils.concat([left, right]));
}

/**
 * Dynamic-height Indexed Merkle Tree, a byte-for-byte off-chain port of
 * {FullMerkle}+{IndexedMerkleTree}: it replays the exact on-chain build sequence so `root()` and
 * `merklePath(i)` equal the on-chain values.
 *
 * The constructor takes the index-ordered leaf set (index 0 = the {0,0,0} sentinel head). It does
 * NOT re-derive the sorted linked list: the leaves passed in must already carry their spliced
 * `nextIndex`/`nextValue` (live on-chain preimages); only the FullMerkle node bookkeeping is replayed.
 */
export class IndexedMerkleTree {
  /** Index-ordered leaves (leaf 0 = head). */
  readonly leaves: IMTLeaf[];
  /** _nodes[level][index] — populated node hashes; higher indices are implicitly zeros[level]. */
  private nodes: string[][];
  /** _zeros[level] — zero-subtree hash per level, grown lazily with the tree. */
  private zeros: string[];
  /** _height — current top level. */
  private height: number;
  /** _leafNumber — leaves pushed so far. */
  private leafNumber: number;

  constructor(leaves: IMTLeaf[]) {
    this.leaves = leaves;
    this.nodes = [];
    this.zeros = [];
    this.height = 0;
    this.leafNumber = 0;

    if (leaves.length === 0) {
      throw new Error("IndexedMerkleTree requires at least the sentinel leaf at index 0");
    }

    // Mirror IndexedMerkleTree.setup: the padding is the domain-separated empty-leaf value
    // (IMT_EMPTY_LEAF_HASH in Config.sol), NOT hashLeaf({0,0,0}); must match on-chain.
    const emptyLeafPadding = utils.keccak256(utils.toUtf8Bytes("zkSync:IndexedMerkleTree:emptyLeaf"));
    const sentinelLeafHash = indexedLeafHash({ value: "0", nextIndex: "0", nextValue: "0" });
    this.setup(emptyLeafPadding);
    this.pushNewLeaf(sentinelLeafHash);

    // In a live tree the head leaf has been repointed, so re-write index 0 with its actual
    // on-chain preimage before pushing leaves 1..n-1 in order.
    this.updateLeaf(0, indexedLeafHash(leaves[0]));
    for (let i = 1; i < leaves.length; i++) {
      this.pushNewLeaf(indexedLeafHash(leaves[i]));
    }
  }

  // ── FullMerkle port ───────────────────────────────────────────────────────────────────────

  /** FullMerkle.setup: push the zero value into zeros[0] and seed nodes[0] = [zero]. */
  private setup(zero: string): void {
    this.zeros.push(zero);
    this.nodes.push([zero]);
  }

  /** FullMerkle.pushNewLeaf: append a leaf, growing the tree height when index == 1<<height. */
  private pushNewLeaf(leaf: string): string {
    const index = this.leafNumber;
    this.leafNumber += 1;

    if (index === 1 << this.height) {
      const newHeight = this.height + 1;
      this.height = newHeight;
      const topZero = this.zeros[newHeight - 1];
      const newZero = efficientHash(topZero, topZero);
      this.zeros.push(newZero);
      this.nodes.push([newZero]);
    }
    if (index !== 0) {
      let oldMaxNodeNumber = index - 1;
      let maxNodeNumber = index;
      for (let i = 0; i < this.height; i++) {
        if (oldMaxNodeNumber === maxNodeNumber) {
          break;
        }
        this.nodes[i].push(this.zeros[i]);
        maxNodeNumber = Math.floor(maxNodeNumber / 2);
        oldMaxNodeNumber = Math.floor(oldMaxNodeNumber / 2);
      }
    }
    return this.updateLeaf(index, leaf);
  }

  /** FullMerkle.updateLeaf: set leaf hash at `index` and rehash the populated path to the root. */
  private updateLeaf(startIndex: number, itemHash: string): string {
    let maxNodeNumber = this.leafNumber - 1;
    if (startIndex > maxNodeNumber) {
      throw new Error(`MerkleWrongIndex(${startIndex}, ${maxNodeNumber})`);
    }
    let index = startIndex;
    this.nodes[0][index] = itemHash;
    let currentHash = itemHash;
    for (let i = 0; i < this.height; i++) {
      if (index % 2 === 0) {
        currentHash = efficientHash(currentHash, maxNodeNumber === index ? this.zeros[i] : this.nodes[i][index + 1]);
      } else {
        currentHash = efficientHash(this.nodes[i][index - 1], currentHash);
      }
      index = Math.floor(index / 2);
      maxNodeNumber = Math.floor(maxNodeNumber / 2);
      this.nodes[i + 1][index] = currentHash;
    }
    return currentHash;
  }

  /** FullMerkle.root: the node at the current top level. */
  root(): string {
    return this.nodes[this.height][0];
  }

  /** FullMerkle.merklePath: dynamic-length path (length == current height) for the leaf at `index`. */
  merklePath(startIndex: number): string[] {
    if (this.leafNumber === 0) {
      throw new Error("MerkleNothingToProve");
    }
    let maxNodeNumber = this.leafNumber - 1;
    if (startIndex > maxNodeNumber) {
      throw new Error(`MerkleWrongIndex(${startIndex}, ${maxNodeNumber})`);
    }
    let index = startIndex;
    const proof: string[] = new Array(this.height);
    for (let i = 0; i < this.height; i++) {
      if (index % 2 === 0) {
        proof[i] = maxNodeNumber === index ? this.zeros[i] : this.nodes[i][index + 1];
      } else {
        proof[i] = this.nodes[i][index - 1];
      }
      index = Math.floor(index / 2);
      maxNodeNumber = Math.floor(maxNodeNumber / 2);
    }
    return proof;
  }
}

/** Verify a leaf's Merkle path resolves to `root` — mirrors Merkle.calculateRootMemory. */
export function calculateRoot(path: string[], index: number, leafHash: string): string {
  let current = leafHash;
  let idx = index;
  for (let level = 0; level < path.length; level++) {
    current = idx % 2 === 0 ? efficientHash(current, path[level]) : efficientHash(path[level], current);
    idx = Math.floor(idx / 2);
  }
  return current;
}

// ── Contract handle ────────────────────────────────────────────────────────────────────────

export function commitmentTree(address: string, provider: providers.Provider | Wallet): Contract {
  return new Contract(address, getAbi("L2InteropCommitmentTree"), provider);
}

// ── Chain indexed-tree reconstruction (over RPC) ─────────────────────────────────────────

/**
 * Reconstructs a chain's indexed IMT by reading its live leaf set (`leafCount` + `leafAt`). The
 * engine then reproduces the root / paths, which a caller can assert against `tree.root()` /
 * `tree.merklePath(i)` to confirm the off-chain engine matches the on-chain one.
 */
export async function reconstructChainImt(
  tree: Contract,
  blockTag?: number
): Promise<{ leaves: IMTLeaf[]; engine: IndexedMerkleTree; root: string }> {
  const overrides = blockTag !== undefined ? { blockTag } : {};
  const count: number = (await tree.leafCount(overrides)).toNumber();
  const leaves: IMTLeaf[] = [];
  for (let i = 0; i < count; i++) {
    const l = await tree.leafAt(i, overrides);
    leaves.push({ value: l.value.toString(), nextIndex: l.nextIndex.toString(), nextValue: l.nextValue.toString() });
  }
  const engine = new IndexedMerkleTree(leaves);
  return { leaves, engine, root: engine.root() };
}

/** Index of the low-nullifier leaf for `value`: `L.value < value` and (`L.nextValue == 0` or `value < L.nextValue`). */
export function findLowNullifierIndex(leaves: IMTLeaf[], value: string): number {
  const v = BigNumber.from(value);
  for (let i = 0; i < leaves.length; i++) {
    const lv = BigNumber.from(leaves[i].value);
    const nv = BigNumber.from(leaves[i].nextValue);
    if (lv.lt(v) && (nv.isZero() || v.lt(nv))) return i;
  }
  throw new Error(`no low nullifier for value ${value} (already present or empty tree)`);
}

/** Index of the leaf holding `value`. Returns -1 if absent. */
export function findValueIndex(leaves: IMTLeaf[], value: string): number {
  const v = BigNumber.from(value);
  return leaves.findIndex((l) => BigNumber.from(l.value).eq(v));
}

/** Convenience: low-nullifier index for inserting `value` into the current tree. */
export async function lowNullifierIndexFor(tree: Contract, value: string, blockTag?: number): Promise<number> {
  const imt = await reconstructChainImt(tree, blockTag);
  return findLowNullifierIndex(imt.leaves, value);
}

// ── Proof builders ────────────────────────────────────────────────────────────────────────

/** Default settlement-layer chain id for proof bytes and flow ids. Must equal the L1 chain id the
 * AtomicFlowManager was initialized with; the harness L1 is the default anvil chain (31337). */
export const DEFAULT_SL_CHAIN_ID = 31337;

/** Depth of the chain batch root tree — mirrors ChainBatchRootTree.TREE_DEPTH; the on-chain
 * verifier requires the leaf-to-batch-root proof section to be exactly this long. */
export const CHAIN_BATCH_ROOT_TREE_DEPTH = 3;

/**
 * Builds minimal format-valid proof bytes that the on-chain parsers ({MessageHashing._getProofData}
 * / {MessageHashing.readSettlementLayerReference}) parse into a chosen `l1Timestamp`, SL chain id
 * and SL snapshot block. On the harness {MockL2MessageVerification}
 * accepts any leaf/root, so the siblings are placeholders — only the parsed fields matter.
 *
 * Byte layout (logLeafProofLen=3, the top-tree depth {AtomicInteropProof} enforces):
 *   [0]      metadata = version(0x01) | logLeafProofLen(3) | batchLeafProofLen(n) | finalProofNode(0);
 *            low 28 bytes MUST be zero.
 *   [1..3]   top-tree siblings (placeholders on the harness).
 *   [4]      l1Timestamp — the SL timestamp bound into the batch leaf.
 *   [5]      batchLeafProofMask (`batchLeafMask`).
 *   [6..6+n) batch-leaf path siblings (`batchLeafSiblings`). Empty by default — a zero-length path
 *            makes the timeout protocol's "last batch in root" check trivially pass; supply
 *            non-empty siblings to exercise it.
 *   [last-1] settlementLayerPackedBatchInfo = (slBlock << 128) | mask(0).
 *   [last]   settlementLayerChainId.
 */
export function buildSlProofBytes(
  slBlock: number,
  slChainId: number = DEFAULT_SL_CHAIN_ID,
  l1Timestamp: BigNumber | number | string = 0,
  batchLeafSiblings: string[] = [],
  batchLeafMask: BigNumber | number | string = 0
): string[] {
  const metadata = utils.hexZeroPad(
    BigNumber.from(0x01)
      .shl(248)
      .or(BigNumber.from(CHAIN_BATCH_ROOT_TREE_DEPTH).shl(240))
      .or(BigNumber.from(batchLeafSiblings.length).shl(232))
      .toHexString(),
    32
  );
  const topTreeSiblings = new Array(CHAIN_BATCH_ROOT_TREE_DEPTH).fill(utils.hexZeroPad("0x00", 32));
  const l1TimestampWord = utils.hexZeroPad(BigNumber.from(l1Timestamp).toHexString(), 32);
  const batchLeafProofMask = utils.hexZeroPad(BigNumber.from(batchLeafMask).toHexString(), 32);
  const packedBatchInfo = utils.hexZeroPad(BigNumber.from(slBlock).shl(128).toHexString(), 32);
  const settlementLayerChainId = utils.hexZeroPad(BigNumber.from(slChainId).toHexString(), 32);
  return [
    metadata,
    ...topTreeSiblings,
    l1TimestampWord,
    batchLeafProofMask,
    ...batchLeafSiblings.map((s) => utils.hexZeroPad(s, 32)),
    packedBatchInfo,
    settlementLayerChainId,
  ];
}

/** Settlement proof carrying a chosen `l1Timestamp`, batch number and SL snapshot block. */
function settlementProofForBatch(params: {
  l1Timestamp: BigNumber | number | string;
  batchNumber?: number | string;
  slChainId?: number;
  slBlock?: number;
  batchLeafSiblings?: string[];
  batchLeafMask?: BigNumber | number | string;
}): {
  batchNumber: string;
  settlementProof: string[];
} {
  const {
    l1Timestamp,
    batchNumber = "1",
    slChainId = DEFAULT_SL_CHAIN_ID,
    slBlock = 1,
    batchLeafSiblings = [],
    batchLeafMask = 0,
  } = params;
  return {
    batchNumber: batchNumber.toString(),
    settlementProof: buildSlProofBytes(slBlock, slChainId, l1Timestamp, batchLeafSiblings, batchLeafMask),
  };
}

/**
 * Build an inclusion {ImtProof} for `value` against `chainId`'s live IMT, carrying `l1Timestamp`
 * (must satisfy the finality bound — see AtomicInteropProof.sol).
 */
export async function buildInclusionProof(params: {
  l2Tree: Contract;
  chainId: BigNumber | number | string;
  value: string;
  l1Timestamp: BigNumber | number | string;
  slChainId?: number;
  l2BlockTag?: number;
}): Promise<ImtProof> {
  const { l2Tree, chainId, value, l1Timestamp, slChainId, l2BlockTag } = params;
  const imt = await reconstructChainImt(l2Tree, l2BlockTag);
  const idx = findValueIndex(imt.leaves, value);
  if (idx < 0) throw new Error(`value ${value} not found in chain ${chainId.toString()} IMT`);

  // Sanity: our reconstructed root must equal the on-chain root, else the proof would not verify.
  const onChainRoot: string = await l2Tree.root(l2BlockTag !== undefined ? { blockTag: l2BlockTag } : {});
  if (imt.root.toLowerCase() !== onChainRoot.toLowerCase()) {
    throw new Error(`off-chain IMT root ${imt.root} != on-chain root ${onChainRoot} for chain ${chainId.toString()}`);
  }

  return {
    sourceChainId: BigNumber.from(chainId).toString(),
    chainImtRoot: imt.root,
    // The finality path always authenticates the end root; the branch selector is ignored.
    provesAgainstBeginRoot: false,
    leaf: imt.leaves[idx],
    imtLeafIndex: idx,
    imtProof: imt.engine.merklePath(idx),
    ...settlementProofForBatch({ l1Timestamp, slChainId }),
  };
}

/**
 * Build the timeout absence {ImtProof}: proves `value` is absent from `chainId`'s live IMT. On the
 * harness the live tree root stands in for the batch-begin/batch-end IMT root snapshot; the
 * settlement interop root it resolves against is added via bootloader impersonation.
 */
export async function buildNonInclusionProof(params: {
  l2Tree: Contract;
  chainId: BigNumber | number | string;
  value: string;
  l1Timestamp: BigNumber | number | string;
  /** The declared timeout branch (see {ImtProof.provesAgainstBeginRoot}); an honest prover uses
   * `l1Timestamp > deadline`. */
  provesAgainstBeginRoot: boolean;
  batchNumber?: number | string;
  slChainId?: number;
  slBlock?: number;
  batchLeafSiblings?: string[];
  batchLeafMask?: BigNumber | number | string;
  l2BlockTag?: number;
}): Promise<ImtProof> {
  const {
    l2Tree,
    chainId,
    value,
    l1Timestamp,
    provesAgainstBeginRoot,
    batchNumber = 1,
    slChainId,
    slBlock,
    batchLeafSiblings,
    batchLeafMask,
    l2BlockTag,
  } = params;
  const imt = await reconstructChainImt(l2Tree, l2BlockTag);
  const lowIndex = findLowNullifierIndex(imt.leaves, value); // throws if value present

  const onChainRoot: string = await l2Tree.root(l2BlockTag !== undefined ? { blockTag: l2BlockTag } : {});
  if (imt.root.toLowerCase() !== onChainRoot.toLowerCase()) {
    throw new Error(`off-chain IMT root ${imt.root} != on-chain root ${onChainRoot} for chain ${chainId.toString()}`);
  }

  return {
    sourceChainId: BigNumber.from(chainId).toString(),
    chainImtRoot: imt.root,
    provesAgainstBeginRoot,
    leaf: imt.leaves[lowIndex],
    imtLeafIndex: lowIndex,
    imtProof: imt.engine.merklePath(lowIndex),
    ...settlementProofForBatch({ l1Timestamp, batchNumber, slChainId, slBlock, batchLeafSiblings, batchLeafMask }),
  };
}

// ── Tuple encoders (ordered for ethers contract calls) ────────────────────────────────────

/** IMTLeaf tuple in struct field order (value, nextIndex, nextValue). */
export function leafTuple(l: IMTLeaf): unknown[] {
  return [l.value, l.nextIndex, l.nextValue];
}

/** ImtProof tuple in struct field order (same for inclusion and non-inclusion). */
export function proofTuple(p: ImtProof): unknown[] {
  return [
    p.sourceChainId,
    p.batchNumber,
    p.chainImtRoot,
    p.provesAgainstBeginRoot,
    p.settlementProof,
    leafTuple(p.leaf),
    p.imtLeafIndex,
    p.imtProof,
  ];
}

/**
 * Build the `AtomicFlow` tuple {AtomicFlowManager} consumes (the flow definition). Tuple field order
 * matches the struct: (flowId, preimage).
 */
export function atomicFlowTuple(params: { flowId: string; preimage: AtomicFlowPreimage }): unknown[] {
  return [params.flowId, flowPreimageTuple(params.preimage)];
}

/**
 * Build the `AtomicFinalityProof` tuple {L2InteropHandler.executeAtomicBundle} consumes: the flow
 * definition ({AtomicFlow}) plus one participation inclusion proof per {participatingChains} entry, in that
 * order ({protocol-docs/atomicity/acceptance.md#commitments}).
 * Tuple field order matches the struct: (flow, proofs).
 */
export function atomicFinalityProofTuple(params: {
  flowId: string;
  preimage: AtomicFlowPreimage;
  proofs: ImtProof[];
}): unknown[] {
  return [atomicFlowTuple(params), params.proofs.map(proofTuple)];
}
