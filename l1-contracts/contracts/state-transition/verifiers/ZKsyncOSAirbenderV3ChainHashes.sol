// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

// GENERATED FILE, DO NOT EDIT. `cargo run -- --variant airbender-v3` in `tools/verifier-gen/` generates it from
// `tools/verifier-gen/data/AirbenderV3_chain_hashes.json`: edit that file and regenerate, see
// `docs/airbender-v3-verifier.md#updating-the-chain-hashes`.
//
// The recursion chain hashes `ZKsyncOSAirbenderV3Verifier` accepts. A zero hash accepts no proof. Computed with
// zksync-airbender's `cli l1-chain-hashes --zk-compression-exit`, so they accept only proofs made with the ZK
// compression exit, on:
// - ZKsync OS release: v0.7.0-v3-rc1
// - multiblock_batch program sha256: 9cd0729004a0a5f8cd0fa49e3e3bee5833de7c924f076e17a835e1ae69a4861c
// - aggregator program sha256: f02440f357d9a1f635ea3a0459d2830dd1fffb35f21a67ebb7a00006154e6017
// - zksync-airbender commit: b18faac88d4e50c3badb10bd98eab1dc9d50f3a7
// - soundness mode: ethproofs-soundcalc

/// @dev `ZKsyncOSAirbenderV3Verifier.SINGLE_BATCH_CHAIN_HASH_0`.
bytes32 constant AIRBENDER_V3_SINGLE_BATCH_CHAIN_HASH_0 = 0x53c48411c19b5d7e88f368b9647b19cc504d3eac9e12b8fd5483ba0f7e2c2492;
/// @dev `ZKsyncOSAirbenderV3Verifier.SINGLE_BATCH_CHAIN_HASH_1`.
bytes32 constant AIRBENDER_V3_SINGLE_BATCH_CHAIN_HASH_1 = 0x49f99fa652dbc3d4f6bc3171eb72cadf1d629b024bee319eb4592baa6526b17b;
/// @dev `ZKsyncOSAirbenderV3Verifier.SINGLE_BATCH_CHAIN_HASH_2`.
bytes32 constant AIRBENDER_V3_SINGLE_BATCH_CHAIN_HASH_2 = 0x97db890d014b6f0a9737863fdd173299db9c0a7dac2709f7848f0b7eb811d0c6;
/// @dev `ZKsyncOSAirbenderV3Verifier.AGGREGATED_CHAIN_HASH_0`.
bytes32 constant AIRBENDER_V3_AGGREGATED_CHAIN_HASH_0 = 0xef8df5b6f009ce0d67c6ab1d7bfee28a85893af20bc7998c492b08a34bfecc05;
/// @dev `ZKsyncOSAirbenderV3Verifier.AGGREGATED_CHAIN_HASH_1`.
bytes32 constant AIRBENDER_V3_AGGREGATED_CHAIN_HASH_1 = 0x69673b3921905b2fe2a542fd366a77d54132b98dc2a48bb895bf0204c966e473;
/// @dev `ZKsyncOSAirbenderV3Verifier.AGGREGATED_CHAIN_HASH_2`.
bytes32 constant AIRBENDER_V3_AGGREGATED_CHAIN_HASH_2 = 0x560adc9f7f6266187cd511582039d206a77130e223686b027420645a5b2e4533;
