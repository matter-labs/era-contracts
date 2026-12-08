// SPDX-License-Identifier: MIT
// We use a floating point pragma here so it can be used within other projects that interact with the ZKsync ecosystem without using our exact pragma version.
pragma solidity ^0.8.21;

/// @dev The ids of the chain features that `ChainRegistrationSender` knows; an id is the `keccak256` of the feature's
/// name. See {protocol-docs/chain-features.md}.

/// @dev Interop for the chain. See {protocol-docs/interop-gating.md#enabling-interop}.
bytes32 constant INTEROP_FEATURE = keccak256("Interop");

/// @dev Lets interop be enabled for the chain although it has not permanently required its second proof system.
/// See {protocol-docs/interop-gating.md#enabling-interop}.
bytes32 constant INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE = keccak256("InteropSecondProofSystemWaiver");
