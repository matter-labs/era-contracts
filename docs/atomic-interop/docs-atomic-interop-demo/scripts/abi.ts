import { parseAbi } from "viem";

const structs = [
  "struct FlowPreimage { bytes1 version; uint64 deadline; uint256 settlementLayerChainId; bytes32[] legBundleHashes; uint256[] legSourceChainIds; }",
  "struct Flow { bytes32 flowId; FlowPreimage preimage; }",
  "struct ImtLeaf { uint256 value; uint256 nextIndex; uint256 nextValue; }",
  "struct ImtProof { uint256 sourceChainId; uint256 batchNumber; bytes32 chainImtRoot; bool provesAgainstBeginRoot; bytes32[] settlementProof; ImtLeaf leaf; uint256 imtLeafIndex; bytes32[] imtProof; }",
  "struct FinalityProof { Flow flow; ImtProof[] proofs; }",
  "struct CallStarter { bytes to; bytes data; bytes[] callAttributes; }",
  "struct InteropCall { bytes1 version; bool shadowAccount; address to; address from; uint256 value; bytes data; }",
  "struct BundleAttributes { bytes executionAddress; bytes unbundlerAddress; bool useFixedFee; bytes32 salt; }",
  "struct InteropBundle { bytes1 version; uint256 sourceChainId; uint256 destinationChainId; bytes32 destinationBaseTokenAssetId; bytes32 interopBundleSalt; InteropCall[] calls; BundleAttributes bundleAttributes; }",
] as const;

export const abis = {
  interopCenter: parseAbi([
    ...structs,
    "function interopProtocolFee() view returns (uint256)",
    "function previewMessageHash(bytes recipient, bytes payload, bytes[] attributes)",
    "function previewBundleHash(bytes destination, CallStarter[] calls, bytes[] bundleAttributes)",
    "function sendMessage(bytes recipient, bytes payload, bytes[] attributes) payable returns (bytes32)",
    "function sendBundle(bytes destination, CallStarter[] calls, bytes[] bundleAttributes) payable returns (bytes32)",
    "event InteropBundleSent(bytes32 l2l1MsgHash, bytes32 interopBundleHash, InteropBundle interopBundle)",
    "error InteropPreviewHash(bytes32 bundleHash)",
  ]),
  interopHandler: parseAbi([
    ...structs,
    "function executeAtomicBundle(bytes bundle, FinalityProof finality)",
    "function bundleStatus(bytes32 bundleHash) view returns (uint8)",
    "error BundleAlreadyProcessed(bytes32 bundleHash)",
    "error ManagerProofCountMismatch(uint256 legs, uint256 proofs)", // raised by AtomicFlowManager
  ]),
  flowManager: parseAbi([
    ...structs,
    "function legState(bytes32 flowId, bytes32 bundleHash) view returns (uint8)",
    "function authorizeRefund(Flow flow, uint256 missingLegIndex, ImtProof timeoutProof)",
    "function claimRefund(bytes32 flowId, bytes bundle)",
  ]),
  attributes: parseAbi([
    ...structs,
    "function interopBundleSalt(bytes32 salt)",
    "function interopCallValue(uint256 value)",
    "function indirectCall(uint256 indirectCallMessageValue)",
    "function unbundlerAddress(bytes unbundler)",
    "function atomicBundle(FlowPreimage preimage, uint256 insertionHint)",
  ]),
  tokenVault: parseAbi([
    "function assetId(address token) view returns (bytes32)",
    "function registerToken(address token)",
    "function tokenAddress(bytes32 assetId) view returns (address)",
  ]),
  interopRootStorage: parseAbi([
    "function interopRoots(uint256 chainId, uint256 blockOrBatchNumber) view returns (bytes32 root, uint256 timestamp)",
  ]),
};

export const receiverAbi = parseAbi([
  "function lastMessage() view returns (string)",
  "function lastSourceChainId() view returns (uint256)",
  "function lastSender() view returns (address)",
]);
