// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.10;

import {L2DACommitmentScheme} from "contracts/common/Config.sol";
import {StateTransitionDeployedAddresses, DAContracts} from "contracts/common/StateTransitionTypes.sol";

/// @dev First protocol version whose production verifier exports the testnet-verifier flag
/// (`isTestnetVerifier()`). Earlier production verifiers export no flag; v31/v32/v33 testnet
/// verifiers exported it as the legacy `IS_TESTNET_VERIFIER` constant.
uint32 constant FIRST_PROTOCOL_VERSION_WITH_VERIFIER_FLAG = 34;

struct BridgehubContracts {
    address bridgehub;
    address messageRoot;
    address ctmDeploymentTracker;
    address chainAssetHandler;
    address chainRegistrationSender;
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

struct BridgeContracts {
    address l1AssetRouter;
    address l1Nullifier;
    address l1NativeTokenVault;
    address l1InteropHandler;
}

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
}

struct CTMAdminAddresses {
    address transparentProxyAdmin;
    address governance;
    address accessControlRestrictionAddress;
    address eip7702Checker;
    address chainTypeManagerAdmin;
    address chainTypeManagerOwner;
}

/// @notice Additional verifier addresses for a multiprover CTM deployment.
struct MultiProofAddresses {
    address airbenderVerifier;
    address ziskSnarkVerifier;
    address ziskVerifier;
    address ziskTestnetVerifier;
    /// @notice The registry `gkrWhirVerifier` reports each verified statement to.
    address gkrWhirVerifierRegistry;
    /// @notice The setup data contract `gkrWhirVerifier` reads its setup from.
    address gkrWhirVerifierSetupData;
    /// @notice The vendored Airbender v3 `GkrWhirVerifier`.
    address gkrWhirVerifier;
    /// @notice The `ZKsyncOSAirbenderV3Verifier` that checks a `GkrWhirVerifier` statement.
    address airbenderV3Adapter;
    /// @notice The ZKsync OS verifier holding `airbenderV3Adapter` as its PLONK sub-verifier.
    address airbenderV3Verifier;
    address multiProofVerifier;
}

struct CTMDeployedAddresses {
    StateTransitionDeployedAddresses stateTransition;
    L1SpecificStateTransitionAddresses l1Specific;
    DataAvailabilityDeployedAddresses daAddresses;
    CTMAdminAddresses admin;
    address chainAdmin;
    MultiProofAddresses multiProof;
}

struct ChainCreationParamsConfig {
    bytes32 genesisRoot;
    uint256 genesisRollupLeafIndex;
    bytes32 genesisBatchCommitment;
    // TODO probably move this to separate struct
    uint256 latestProtocolVersion;
}
