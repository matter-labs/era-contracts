// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IVerifier} from "../chain-interfaces/IVerifier.sol";
import {AddressHasNoCode, InvalidProofFormat, ZeroAddress} from "../../common/L1ContractErrors.sol";
import {PUBLIC_INPUT_SHIFT} from "../../common/Config.sol";
import {ZKsyncOSAirbenderV3Registry} from "./ZKsyncOSAirbenderV3Registry.sol";

/// @title ZKsync OS Airbender v3 verifier
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Accepts an Airbender v3 statement of a ZKsync OS batch range that the vendored `GkrWhirVerifier` recorded in
/// its registry, see {docs/airbender-v3-verifier.md}. `ZKsyncOSVerifier` holds it as `PLONK_VERIFIER`.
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

    /// @notice The vendored GKR/WHIR L1 wrap verifier, the only reporter whose records count.
    address public immutable GKR_WHIR_VERIFIER;
    /// @notice The registry `GKR_WHIR_VERIFIER` records the statements it accepts in.
    ZKsyncOSAirbenderV3Registry public immutable REGISTRY;

    /// @param _gkrWhirVerifier The deployed `GkrWhirVerifier`.
    /// @param _registry The `ZKsyncOSAirbenderV3Registry` that `_gkrWhirVerifier` was constructed with.
    constructor(address _gkrWhirVerifier, address _registry) {
        if (_gkrWhirVerifier == address(0) || _registry == address(0)) {
            revert ZeroAddress();
        }
        if (_gkrWhirVerifier.code.length == 0) {
            revert AddressHasNoCode(_gkrWhirVerifier);
        }
        if (_registry.code.length == 0) {
            revert AddressHasNoCode(_registry);
        }
        GKR_WHIR_VERIFIER = _gkrWhirVerifier;
        REGISTRY = ZKsyncOSAirbenderV3Registry(_registry);
    }

    /// @inheritdoc IVerifier
    /// @param _publicInputs The folded batch-range public input, shifted by `PUBLIC_INPUT_SHIFT`.
    /// @param _proof `[publicInput, chainHash]`: the statement `GKR_WHIR_VERIFIER` recorded.
    function verify(uint256[] calldata _publicInputs, uint256[] calldata _proof) external view returns (bool) {
        if (_proof.length != 2) {
            revert InvalidProofFormat();
        }
        if (_publicInputs.length != 1) {
            return false;
        }
        bytes32 publicInput = bytes32(_proof[0]);
        bytes32 chainHash = bytes32(_proof[1]);
        return
            (uint256(publicInput) >> PUBLIC_INPUT_SHIFT) == _publicInputs[0] &&
            _isAcceptedChainHash(chainHash) &&
            REGISTRY.isVerified(keccak256(abi.encode(GKR_WHIR_VERIFIER, publicInput, chainHash)));
    }

    /// @inheritdoc IVerifier
    /// @dev Commits to the verifier code, whose immutables pin the registry, the wrap setup (the setup data contract
    /// and its runtime hash) and the wrap program's final PC, to the registry read, and to the accepted chain hashes.
    function verificationKeyHash() external view returns (bytes32) {
        return keccak256(abi.encodePacked(GKR_WHIR_VERIFIER.codehash, address(REGISTRY), _acceptedChainHashes()));
    }

    /// @notice The accepted recursion chain hashes: single-batch with zero, one, two or more unrolled layers, then
    /// multi-batch.
    function _acceptedChainHashes() internal view virtual returns (bytes32[4] memory) {
        return [SINGLE_BATCH_CHAIN_HASH_0, SINGLE_BATCH_CHAIN_HASH_1, SINGLE_BATCH_CHAIN_HASH_2, AGGREGATED_CHAIN_HASH];
    }

    /// @notice Whether `_chainHash` is one of the accepted recursion chain hashes. A zero hash is never accepted.
    function _isAcceptedChainHash(bytes32 _chainHash) internal view returns (bool) {
        if (_chainHash == bytes32(0)) {
            return false;
        }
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
