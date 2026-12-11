// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

// GENERATED FILE, DO NOT EDIT. `cargo run -- --variant era-airbender-v3` in `tools/verifier-gen/` generates it from
// `tools/verifier-gen/data/EraAirbenderV3_chain_hashes.json`, see `docs/era-airbender-v3-verifier.md`.
//
// The recursion chain hashes `EraAirbenderV3Verifier` accepts. A zero hash accepts no proof. Computed with
// zksync-airbender's `cli l1-chain-hashes`.
//
// `CHAIN_HASH_0..2`, single-batch proofs, on the EraVM program:
// - eravm-airbender-verifier release: eravm-airbender-verifier-v31.7.0-alpha.3
// - program sha256: 2e74fc6692a4fa3c375f7596c32f97e50f2cf7bf914f476a1025d2a2b51e1bcc
// - zksync-airbender commit: b18faac88d4e50c3badb10bd98eab1dc9d50f3a7
// - soundness mode: ethproofs-soundcalc
// - --zk-compression-exit: true
//
// `AGGREGATED_CHAIN_HASH_0..2`, aggregated proofs, on the aggregator program:
// - eravm-airbender-verifier release: unreleased-aggregator-for-eravm-airbender-verifier-v31.7.0-alpha.3
// - program sha256: 6b31b671ba30bbceaa0857eadd948baa5090dd82084f1bd93b5573590b8de163
// - zksync-airbender commit: b18faac88d4e50c3badb10bd98eab1dc9d50f3a7
// - soundness mode: ethproofs-soundcalc
// - --zk-compression-exit: true

/// @dev `EraAirbenderV3Verifier.CHAIN_HASH_0`.
bytes32 constant ERA_AIRBENDER_V3_CHAIN_HASH_0 = 0x378fe8c6bd2f1e90ff0ff042274cb750a68e92cb143fae9669c96268e82b81a3;
/// @dev `EraAirbenderV3Verifier.CHAIN_HASH_1`.
bytes32 constant ERA_AIRBENDER_V3_CHAIN_HASH_1 = 0x0a8bb0dafe77d5b93404119bd0e84304237bf74c27ac14a049d6a88741cdb1b2;
/// @dev `EraAirbenderV3Verifier.CHAIN_HASH_2`.
bytes32 constant ERA_AIRBENDER_V3_CHAIN_HASH_2 = 0xbb92347f5020604a19f69265a7c3ff8e9bef415dfb9b12962c1c8e88d7ab605f;

/// @dev `EraAirbenderV3Verifier.AGGREGATED_CHAIN_HASH_0`.
bytes32 constant ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_0 = 0x51af69171b8be2faa0f56445793c616c7da050aa43a8fee0098fcebc87e2f6ed;
/// @dev `EraAirbenderV3Verifier.AGGREGATED_CHAIN_HASH_1`.
bytes32 constant ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_1 = 0xbc8035cded558cb346460c2b74a4db62f32868a28c77c1791dc906693ca351b9;
/// @dev `EraAirbenderV3Verifier.AGGREGATED_CHAIN_HASH_2`.
bytes32 constant ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_2 = 0x2bcb8d09bdec9b0467658c7b5f0af85d213ca74c952ff049feebf7bc3c2fe089;
