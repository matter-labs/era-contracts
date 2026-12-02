// SPDX-License-Identifier: MIT
// We use a floating point pragma here so it can be used within other projects that interact with the ZKsync ecosystem without using our exact pragma version.
pragma solidity ^0.8.21;

import {L2DACommitmentScheme, PubdataContent} from "../../common/Config.sol";

/// @title The changes a scheduled chain configuration update may list
/// @notice Each change is `abi.encodeCall` of one of these functions with the field's new value, the same calldata as
/// the AdminFacet setter of that field. The functions are never called. See
/// {protocol-docs/chain-config.md#scheduled-configuration-updates}.
/// @dev When adding or removing a function here, the ChainConfigFacet must be updated to reflect the change.
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
interface IChainConfigChanges {
    function setDAValidatorPair(address _l1DAValidator, L2DACommitmentScheme _l2DACommitmentScheme) external pure;

    function setPubdataContent(PubdataContent _pubdataContent) external pure;

    function setZKsyncOSMaxTxGasLimit(uint64 _newMaxTxGasLimit) external pure;

    function setZKsyncOSL1TxFiltering(bool _enabled) external pure;

    function setZKsyncOSLargeContractsEnabled(bool _enabled) external pure;
}
