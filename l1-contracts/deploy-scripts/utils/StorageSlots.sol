// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

/// @dev `L1Bridgehub.chainFeatureGate` is the first slot after the inherited BridgehubBase state.
///      Slot 257 is unused in v35, so a v35→v36 prepare reads zero without calling a getter
///      that v35 does not implement. Held by the v36 prepare and its storage-layout test.
bytes32 constant BRIDGEHUB_CHAIN_FEATURE_GATE_SLOT = bytes32(uint256(257));
