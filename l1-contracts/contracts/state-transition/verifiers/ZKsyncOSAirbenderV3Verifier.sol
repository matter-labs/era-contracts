// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IVerifier} from "../chain-interfaces/IVerifier.sol";
import {
    AddressHasNoCode,
    EmptyProofLength,
    InvalidProofFormat,
    UnexpectedVerifierOutputLength,
    ZeroAddress
} from "../../common/L1ContractErrors.sol";
import {PUBLIC_INPUT_SHIFT} from "../../common/Config.sol";

/// @title ZKsync OS Airbender v3 verifier
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Verifies an Airbender v3 proof of a ZKsync OS batch range through the vendored `GkrWhirVerifier`, see
/// {protocol-docs/airbender-v3-verifier.md}. `ZKsyncOSVerifier` holds it as `PLONK_VERIFIER`.
contract ZKsyncOSAirbenderV3Verifier is IVerifier {
    /// @notice Accepted recursion chain hash of a single-batch proof whose batch took no unrolled recursion layer.
    /// TODO: set the four chain hashes from the ZKsync OS program this release proves
    /// (`cli l1-chain-hashes --soundness-mode ethproofs-soundcalc`). A zero hash accepts no proof.
    bytes32 public constant SINGLE_BATCH_CHAIN_HASH_0 = bytes32(0);
    /// @notice Accepted recursion chain hash of a single-batch proof whose batch took one unrolled recursion layer.
    bytes32 public constant SINGLE_BATCH_CHAIN_HASH_1 = bytes32(0);
    /// @notice Accepted recursion chain hash of a single-batch proof whose batch took two or more unrolled layers.
    bytes32 public constant SINGLE_BATCH_CHAIN_HASH_2 = bytes32(0);
    /// @notice Accepted recursion chain hash of a multi-batch proof.
    bytes32 public constant AGGREGATED_CHAIN_HASH = bytes32(0);

    /// @notice The vendored GKR/WHIR L1 wrap verifier.
    address public immutable GKR_WHIR_VERIFIER;

    /// @param _gkrWhirVerifier The deployed `GkrWhirVerifier`.
    constructor(address _gkrWhirVerifier) {
        if (_gkrWhirVerifier == address(0)) {
            revert ZeroAddress();
        }
        if (_gkrWhirVerifier.code.length == 0) {
            revert AddressHasNoCode(_gkrWhirVerifier);
        }
        GKR_WHIR_VERIFIER = _gkrWhirVerifier;
    }

    /// @inheritdoc IVerifier
    /// @param _publicInputs The folded batch-range public input, shifted by `PUBLIC_INPUT_SHIFT`.
    /// @param _proof `[byteLength, data...]`: the raw `GkrWhirVerifier` calldata packed into words, zero-padded.
    function verify(uint256[] calldata _publicInputs, uint256[] calldata _proof) external view returns (bool) {
        if (_publicInputs.length != 1) {
            return false;
        }
        if (_proof.length < 2) {
            revert EmptyProofLength();
        }
        uint256 byteLength = _proof[0];
        if (byteLength == 0 || (byteLength + 31) / 32 != _proof.length - 1) {
            revert InvalidProofFormat();
        }
        bytes memory proofBytes = new bytes(byteLength);
        assembly {
            calldatacopy(add(proofBytes, 0x20), add(_proof.offset, 0x20), byteLength)
        }
        // A low-level call because the generated verifier has no ABI function: its fallback reads the raw proof as
        // calldata. A rejected proof reverts there, and that revert is re-thrown unchanged. Its report to the stateless
        // `ZKsyncOSAirbenderV3Registry` runs under this STATICCALL.
        (bool success, bytes memory result) = GKR_WHIR_VERIFIER.staticcall(proofBytes);
        if (!success) {
            assembly {
                revert(add(result, 0x20), mload(result))
            }
        }
        if (result.length != 64) {
            revert UnexpectedVerifierOutputLength(result.length);
        }
        (bytes32 publicInput, bytes32 chainHash) = abi.decode(result, (bytes32, bytes32));
        return _isAcceptedChainHash(chainHash) && (uint256(publicInput) >> PUBLIC_INPUT_SHIFT) == _publicInputs[0];
    }

    /// @inheritdoc IVerifier
    /// @dev Commits to the verifier code, whose immutables pin the wrap setup (the setup data contract and its runtime
    /// hash), the wrap program's final PC and the registry, and to the accepted chain hashes.
    function verificationKeyHash() external view returns (bytes32) {
        return keccak256(abi.encodePacked(GKR_WHIR_VERIFIER.codehash, _acceptedChainHashes()));
    }

    /// @notice The accepted recursion chain hashes: single-batch with zero, one, two or more unrolled layers, then
    /// multi-batch.
    function _acceptedChainHashes() internal view virtual returns (bytes32[4] memory) {
        return [SINGLE_BATCH_CHAIN_HASH_0, SINGLE_BATCH_CHAIN_HASH_1, SINGLE_BATCH_CHAIN_HASH_2, AGGREGATED_CHAIN_HASH];
    }

    /// @notice Whether `_chainHash` is one of the accepted recursion chain hashes.
    function _isAcceptedChainHash(bytes32 _chainHash) internal view returns (bool) {
        bytes32[4] memory accepted = _acceptedChainHashes();
        uint256 count = accepted.length;
        for (uint256 i = 0; i < count; ++i) {
            if (_chainHash == accepted[i]) {
                return true;
            }
        }
        return false;
    }
}
