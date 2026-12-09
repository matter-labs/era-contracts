// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IVerifier} from "../chain-interfaces/IVerifier.sol";
import {IVerificationRegistry} from "../../vendor/airbender-v3/IVerificationRegistry.sol";
import {DeployFailed, InvalidProofFormat, UnacceptedChainHash, Unauthorized} from "../../common/L1ContractErrors.sol";
import {PUBLIC_INPUT_SHIFT} from "../../common/Config.sol";
import {
    AIRBENDER_V3_AGGREGATED_CHAIN_HASH_0,
    AIRBENDER_V3_AGGREGATED_CHAIN_HASH_1,
    AIRBENDER_V3_AGGREGATED_CHAIN_HASH_2,
    AIRBENDER_V3_SINGLE_BATCH_CHAIN_HASH_0,
    AIRBENDER_V3_SINGLE_BATCH_CHAIN_HASH_1,
    AIRBENDER_V3_SINGLE_BATCH_CHAIN_HASH_2
} from "./ZKsyncOSAirbenderV3ChainHashes.sol";

/// @title ZKsync OS Airbender v3 verifier
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Deploys the imported `GkrWhirVerifier` with itself as its registry, records the public inputs it verifies
/// under an accepted recursion chain hash, and accepts a recorded public input of a ZKsync OS batch range, see
/// {docs/airbender-v3-verifier.md}. `ZKsyncOSVerifier` holds it as `PLONK_VERIFIER`.
contract ZKsyncOSAirbenderV3Verifier is IVerifier, IVerificationRegistry {
    /// @notice Accepted recursion chain hash of a single-batch proof whose batch took no unrolled recursion layer.
    /// @dev The six values are generated into `ZKsyncOSAirbenderV3ChainHashes.sol` from
    /// `tools/verifier-gen/data/AirbenderV3_chain_hashes.json`, see {docs/airbender-v3-verifier.md}.
    /// TODO: set them from the ZKsync OS and aggregator programs this release proves
    /// (`cli l1-chain-hashes --soundness-mode ethproofs-soundcalc`). A zero hash accepts no proof.
    bytes32 public constant SINGLE_BATCH_CHAIN_HASH_0 = AIRBENDER_V3_SINGLE_BATCH_CHAIN_HASH_0;
    /// @notice Accepted recursion chain hash of a single-batch proof whose batch took one unrolled recursion layer.
    bytes32 public constant SINGLE_BATCH_CHAIN_HASH_1 = AIRBENDER_V3_SINGLE_BATCH_CHAIN_HASH_1;
    /// @notice Accepted recursion chain hash of a single-batch proof whose batch took two or more unrolled layers.
    bytes32 public constant SINGLE_BATCH_CHAIN_HASH_2 = AIRBENDER_V3_SINGLE_BATCH_CHAIN_HASH_2;
    /// @notice Accepted recursion chain hash of an aggregated proof whose aggregator proof took no unrolled recursion
    /// layer.
    bytes32 public constant AGGREGATED_CHAIN_HASH_0 = AIRBENDER_V3_AGGREGATED_CHAIN_HASH_0;
    /// @notice Accepted recursion chain hash of an aggregated proof whose aggregator proof took one unrolled recursion
    /// layer.
    bytes32 public constant AGGREGATED_CHAIN_HASH_1 = AIRBENDER_V3_AGGREGATED_CHAIN_HASH_1;
    /// @notice Accepted recursion chain hash of an aggregated proof whose aggregator proof took two or more unrolled
    /// layers.
    bytes32 public constant AGGREGATED_CHAIN_HASH_2 = AIRBENDER_V3_AGGREGATED_CHAIN_HASH_2;

    /// @notice Emitted when `GKR_WHIR_VERIFIER` records `publicInput`, verified under the accepted chain hash
    /// `auxInput`.
    event MarkedVerified(bytes32 publicInput, bytes32 auxInput);

    /// @notice The imported GKR/WHIR L1 wrap verifier, deployed by this contract's constructor.
    address public immutable GKR_WHIR_VERIFIER;

    /// @dev `verificationKeyHash()`, computed by the constructor from deployment-independent inputs only.
    bytes32 internal immutable VERIFICATION_KEY_HASH;

    /// @dev Whether `GKR_WHIR_VERIFIER` verified a public input under an accepted chain hash.
    mapping(bytes32 publicInput => bool verified) internal verifiedPublicInputs;

    /// @notice Deploys `GKR_WHIR_VERIFIER` with CREATE2 and a zero salt, with this contract as its registry, and
    /// computes the verification key hash.
    /// @param _gkrWhirVerifierCreationCode `GkrWhirVerifier`'s creation code, without constructor arguments.
    /// @param _setupData The setup data contract `GkrWhirVerifier` reads its setup from.
    /// @param _setupRuntimeHash The setup data contract's runtime hash.
    /// @param _finalPc The wrap program's final PC.
    constructor(
        bytes memory _gkrWhirVerifierCreationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc
    ) {
        bytes memory initCode = bytes.concat(
            _gkrWhirVerifierCreationCode,
            abi.encode(address(this), _setupData, _setupRuntimeHash, _finalPc)
        );
        address verifier;
        assembly {
            verifier := create2(0, add(initCode, 0x20), mload(initCode), 0)
        }
        if (verifier == address(0) || verifier.code.length == 0) {
            revert DeployFailed();
        }
        GKR_WHIR_VERIFIER = verifier;
        VERIFICATION_KEY_HASH = keccak256(
            abi.encodePacked(
                keccak256(_gkrWhirVerifierCreationCode),
                _setupRuntimeHash,
                _finalPc,
                _acceptedChainHashes()
            )
        );
    }

    /// @notice Records that `GKR_WHIR_VERIFIER` verified `_publicInput` under the recursion chain hash `_auxInput`,
    /// which must be one of the accepted ones.
    /// @dev Upstream's `IVerificationRegistry`, which `GkrWhirVerifier` reports every statement it accepts to. The
    /// verifier does not check the chain hash, so this does. The accepted chain hashes are fixed for the contract's
    /// lifetime, so the record keeps the public input only. `GkrWhirVerifier` does not catch the revert: a proof of
    /// an unaccepted program fails its own transaction and records nothing.
    /// @param _publicInput The verified public input.
    /// @param _auxInput The verified auxiliary input: the recursion chain hash.
    function markVerified(bytes32 _publicInput, bytes32 _auxInput) external override {
        if (msg.sender != GKR_WHIR_VERIFIER) {
            revert Unauthorized(msg.sender);
        }
        if (!_isAcceptedChainHash(_auxInput)) {
            revert UnacceptedChainHash(_auxInput);
        }
        verifiedPublicInputs[_publicInput] = true;
        emit MarkedVerified(_publicInput, _auxInput);
    }

    /// @notice Whether `GKR_WHIR_VERIFIER` verified `_publicInput` under an accepted chain hash.
    function isVerified(bytes32 _publicInput) public view returns (bool) {
        return verifiedPublicInputs[_publicInput];
    }

    /// @inheritdoc IVerifier
    /// @param _publicInputs The folded batch-range public input, shifted by `PUBLIC_INPUT_SHIFT`.
    /// @param _proof `[publicInput]`: the public input `GKR_WHIR_VERIFIER` verified.
    /// @dev `markVerified` checked the chain hash, and the record does not keep which accepted one it was, so any
    /// accepted chain hash is accepted for any range length: this contract only sees the folded input. A single-batch
    /// proof passes for an N-batch range only if its batch commitment `keccak256(prev || new || config || output)`
    /// equals `keccak256(c_1 || ... || c_N)` (both preimages are 128 bytes when N = 4), and an aggregated proof passes
    /// for one batch only in the reverse case: either needs a keccak preimage, or a collision on the shifted 224-bit
    /// value. Airbender v2 relies on the same property: its single and combined proofs share one chain and one
    /// verification key.
    function verify(uint256[] calldata _publicInputs, uint256[] calldata _proof) external view returns (bool) {
        if (_proof.length != 1) {
            revert InvalidProofFormat();
        }
        if (_publicInputs.length != 1) {
            return false;
        }
        bytes32 publicInput = bytes32(_proof[0]);
        return (uint256(publicInput) >> PUBLIC_INPUT_SHIFT) == _publicInputs[0] && isVerified(publicInput);
    }

    /// @inheritdoc IVerifier
    /// @dev `keccak256(abi.encodePacked(keccak256(creationCode), setupRuntimeHash, finalPc, chainHashes))`: the
    /// 32-byte keccak256 of `GkrWhirVerifier`'s creation code without constructor arguments (`verifier.json`'s
    /// `creation_code_keccak256`), the 32-byte setup data contract runtime hash, the wrap program's final PC as 4
    /// big-endian bytes, and the six accepted chain hashes of `_acceptedChainHashes()`, 32 bytes each in that order:
    /// 260 bytes. Every input is independent of the deployment, so the hash is the same on every network, unlike the
    /// verifier's code hash, whose immutables hold this contract's and the setup data contract's addresses. The
    /// constructor computes it once.
    function verificationKeyHash() external view returns (bytes32) {
        return VERIFICATION_KEY_HASH;
    }

    /// @notice The accepted recursion chain hashes: single-batch with zero, one, two or more unrolled layers, then
    /// aggregated with zero, one, two or more unrolled layers in the aggregator proof.
    /// @dev The constructor reads it for the verification key hash, so an override must not depend on state its own
    /// constructor sets.
    function _acceptedChainHashes() internal view virtual returns (bytes32[6] memory) {
        return
            [
                SINGLE_BATCH_CHAIN_HASH_0,
                SINGLE_BATCH_CHAIN_HASH_1,
                SINGLE_BATCH_CHAIN_HASH_2,
                AGGREGATED_CHAIN_HASH_0,
                AGGREGATED_CHAIN_HASH_1,
                AGGREGATED_CHAIN_HASH_2
            ];
    }

    /// @notice Whether `_chainHash` is one of the accepted recursion chain hashes. A zero hash is never accepted.
    function _isAcceptedChainHash(bytes32 _chainHash) internal view returns (bool) {
        if (_chainHash == bytes32(0)) {
            return false;
        }
        bytes32[6] memory accepted = _acceptedChainHashes();
        uint256 count = accepted.length;
        for (uint256 i = 0; i < count; ++i) {
            if (_chainHash == accepted[i]) {
                return true;
            }
        }
        return false;
    }
}
