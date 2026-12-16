// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.10;

import {L2DACommitmentScheme} from "contracts/common/Config.sol";
import {
    Facets,
    Verifiers,
    StateTransitionContracts,
    StateTransitionDeployedAddresses,
    DAContracts
} from "contracts/common/StateTransitionTypes.sol";

struct BridgehubContracts {
    address bridgehub;
    address messageRoot;
    address ctmDeploymentTracker;
    address chainAssetHandler;
    address chainRegistrationSender;
    address assetTracker;
}

struct BridgehubAddresses {
    BridgehubContracts proxies;
    BridgehubContracts implementations;
}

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

struct L2ERC20BridgeAddresses {
    address l2TokenBeacon;
    address l2Bridge;
    bytes32 l2TokenProxyBytecodeHash;
}

struct BridgeContracts {
    address erc20Bridge;
    address l1AssetRouter;
    address l1Nullifier;
    address l1NativeTokenVault;
}

// solhint-disable-next-line gas-struct-packing
struct BridgesDeployedAddresses {
    BridgeContracts proxies;
    BridgeContracts implementations;
    address bridgedStandardERC20Implementation;
    address bridgedTokenBeacon;
    address l1WethToken;
    bytes32 ethTokenAssetId;
}

struct L1CoreAdminAddresses {
    address transparentProxyAdmin;
    address governance;
    address bridgehubAdmin;
    address accessControlRestrictionAddress;
    address create2Factory;
}

// solhint-disable-next-line gas-struct-packing
struct CoreDeployedAddresses {
    BridgehubAddresses bridgehub;
    BridgesDeployedAddresses bridges;
    L1CoreAdminAddresses shared;
}

/// @notice L1-specific DA addresses that extend the shared `DAContracts`.
struct DataAvailabilityDeployedAddresses {
    DAContracts daContracts;
    address availBridge;
    address availL1DAValidator;
    address l1BlobsDAValidatorZKsyncOS;
}

/// @notice L1-specific state transition addresses that are not used in the Gateway context.
struct L1SpecificStateTransitionAddresses {
    address legacyValidatorTimelock;
    address eraDiamondProxy;
    /// @notice The setup data contract `gkrWhirVerifier` reads.
    address gkrWhirVerifierSetupData;
    /// @notice The `GkrWhirVerifier` that `EraAirbenderV3Verifier` deployed.
    address gkrWhirVerifier;
}

struct CTMAdminAddresses {
    address transparentProxyAdmin;
    address governance;
    address accessControlRestrictionAddress;
    address eip7702Checker;
    address chainTypeManagerAdmin;
    address chainTypeManagerOwner;
}

struct CTMDeployedAddresses {
    StateTransitionDeployedAddresses stateTransition;
    L1SpecificStateTransitionAddresses l1Specific;
    DataAvailabilityDeployedAddresses daAddresses;
    CTMAdminAddresses admin;
    address chainAdmin;
}

struct ChainCreationParamsConfig {
    bytes32 genesisRoot;
    uint256 genesisRollupLeafIndex;
    bytes32 genesisBatchCommitment;
    bytes32 genesisAirbenderBatchCommitment;
    // TODO probably move this to separate struct
    uint256 latestProtocolVersion;
    bytes32 bootloaderHash;
    bytes32 defaultAAHash;
    bytes32 evmEmulatorHash;
}
