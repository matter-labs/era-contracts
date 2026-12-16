// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import {SafeCast} from "@openzeppelin/contracts-v4/utils/math/SafeCast.sol";
import {SemVer} from "contracts/common/libraries/SemVer.sol";

/// @notice The features of deployed contracts that the scripts branch on, each with the protocol minor version that
/// introduced it (like anvil-zksync's `BUILTIN_CONTRACT_LOCATIONS`). A script meeting contracts from before and after
/// a feature checks `has(<their protocol version>, <feature>)` instead of comparing minor versions itself; a new such
/// feature gets a row here.
library ProtocolVersionFeatures {
    /// @dev The CTM exposes its current release (`currentRelease()`).
    uint32 internal constant CTM_RELEASE_REGISTRY = 35;

    /// @dev The CTM exposes the L1 interop fee manager (`L1_INTEROP_FEE_MANAGER()`).
    uint32 internal constant CTM_INTEROP_FEE_MANAGER = 35;

    /// @dev The CTM, its ValidatorTimelock and its ServerNotifier upgrade chains only through committed transitions.
    uint32 internal constant CTM_COMMITTED_TRANSITIONS_ONLY = 36;

    /// @dev The AdminFacet checks an interop chain's DA validator pair after every diamond cut.
    ///      See {docs/interop-gating.md#publishing-da-requirement}.
    uint32 internal constant ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS = 36;

    /// @dev The chain keeps no state or message format older than the L1 code of this line reads, so a core upgrade
    ///      can swap that code in under it.
    ///      See {docs/registry-driven-upgrades.md#preconditions-checked-against-live-state}.
    uint32 internal constant CHAIN_ON_CURRENT_L1_FORMATS = 33;

    /// @notice Whether contracts on `_protocolVersion` have `_feature`.
    /// @param _protocolVersion A packed protocol version, as the CTM and the chains report it.
    /// @param _feature One of the constants above.
    function has(uint256 _protocolVersion, uint32 _feature) internal pure returns (bool) {
        (, uint32 minor, ) = SemVer.unpackSemVer(SafeCast.toUint96(_protocolVersion));
        return minor >= _feature;
    }

    /// @notice Whether an edge from `_oldProtocolVersion` to `_newProtocolVersion` brings in `_feature`.
    /// @param _oldProtocolVersion The packed protocol version the edge departs from.
    /// @param _newProtocolVersion The packed protocol version it lands on.
    /// @param _feature One of the constants above.
    function introduces(
        uint256 _oldProtocolVersion,
        uint256 _newProtocolVersion,
        uint32 _feature
    ) internal pure returns (bool) {
        return !has(_oldProtocolVersion, _feature) && has(_newProtocolVersion, _feature);
    }
}
