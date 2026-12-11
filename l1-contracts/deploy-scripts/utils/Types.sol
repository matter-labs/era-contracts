// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.10;

import {L2DACommitmentScheme} from "contracts/common/Config.sol";

// Re-export the deployment types for scripts that import them from this path.
// solhint-disable no-unused-import
import {StateTransitionDeployedAddresses, DAContracts} from "contracts/common/StateTransitionTypes.sol";
import {
    BridgehubContracts,
    BridgehubAddresses,
    BridgeContracts,
    BridgesDeployedAddresses,
    L1CoreAdminAddresses,
    CoreDeployedAddresses,
    DataAvailabilityDeployedAddresses,
    CTMAdminAddresses,
    MultiProofAddresses,
    CTMDeployedAddresses,
    ChainCreationParamsConfig
} from "contracts/script-interfaces/DeploymentTypes.sol";
// solhint-enable no-unused-import

struct ZkChainAddresses {
    uint256 chainId;
    address zkChainProxy;
    address chainAdmin;
    address pendingChainAdmin;
    address chainTypeManager;
    address baseToken;
    address transactionFilterer;
    address settlementLayer;
    address l1DAValidator;
    L2DACommitmentScheme l2DAValidatorScheme;
    bytes32 baseTokenAssetId;
    address baseTokenAddress;
    address governance;
    address accessControlRestrictionAddress;
    address diamondProxy;
    address chainProxyAdmin;
    address l2LegacySharedBridge;
}
