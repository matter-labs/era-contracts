#![allow(clippy::too_many_arguments)]

pub mod testnet_erc20_token {
    alloy::sol!(
        #[sol(rpc)]
        TestnetERC20TokenAbi,
        "../l1-contracts/zkstack-out/TestnetERC20Token.sol/TestnetERC20Token.json"
    );
}
pub use testnet_erc20_token::TestnetERC20TokenAbi;

pub mod bridgehub {
    alloy::sol!(
        #[sol(rpc)]
        BridgehubAbi,
        "../l1-contracts/zkstack-out/L1Bridgehub.sol/L1Bridgehub.json"
    );
}
pub use bridgehub::BridgehubAbi;

pub mod message_root {
    alloy::sol!(
        #[sol(rpc)]
        MessageRootAbi,
        "../l1-contracts/zkstack-out/MessageRootBase.sol/MessageRootBase.json"
    );
}
pub use message_root::MessageRootAbi;

pub mod i_chain_type_manager {
    alloy::sol!(
        #[sol(rpc)]
        IChainTypeManagerAbi,
        "../l1-contracts/zkstack-out/IChainTypeManager.sol/IChainTypeManager.json"
    );
}
pub use i_chain_type_manager::IChainTypeManagerAbi;

pub mod i_ctm_release {
    alloy::sol!(
        #[sol(rpc)]
        ICTMReleaseAbi,
        "../l1-contracts/zkstack-out/ICTMRelease.sol/ICTMRelease.json"
    );
}
pub use i_ctm_release::ICTMReleaseAbi;

pub mod zk_chain {
    alloy::sol!(
        #[sol(rpc)]
        ZkChainAbi,
        "../l1-contracts/zkstack-out/IZKChain.sol/IZKChain.json"
    );
}
pub use zk_chain::ZkChainAbi;

pub mod validator_timelock {
    alloy::sol!(
        #[sol(rpc)]
        ValidatorTimelockAbi,
        "../l1-contracts/zkstack-out/IValidatorTimelock.sol/IValidatorTimelock.json"
    );
}
pub use validator_timelock::ValidatorTimelockAbi;

pub mod i_chain_asset_handler {
    alloy::sol!(
        #[sol(rpc)]
        IChainAssetHandlerAbi,
        "../l1-contracts/zkstack-out/IChainAssetHandler.sol/IChainAssetHandlerBase.json"
    );
}
pub use i_chain_asset_handler::IChainAssetHandlerAbi;

pub mod admin {
    alloy::sol!(
        #[sol(rpc)]
        AdminAbi,
        "../l1-contracts/zkstack-out/IAdmin.sol/IAdmin.json"
    );
}
pub use admin::AdminAbi;

pub mod diamond_cut {
    alloy::sol!(
        #[sol(rpc)]
        DiamondCutAbi,
        "../l1-contracts/zkstack-out/IDiamondCut.sol/IDiamondCut.json"
    );
}
pub use diamond_cut::DiamondCutAbi;

pub mod chain_admin_ownable {
    alloy::sol!(
        #[sol(rpc)]
        ChainAdminOwnableAbi,
        "../l1-contracts/zkstack-out/IChainAdminOwnable.sol/IChainAdminOwnable.json"
    );
}
pub use chain_admin_ownable::ChainAdminOwnableAbi;

pub mod i_register_zk_chain {
    alloy::sol!(
        #[sol(rpc)]
        IRegisterZKChainAbi,
        "../l1-contracts/zkstack-out/IRegisterZKChain.sol/IRegisterZKChain.json"
    );
}
pub use i_register_zk_chain::IRegisterZKChainAbi;

pub mod admin_functions {
    alloy::sol!(
        #[sol(rpc)]
        AdminFunctionsAbi,
        "../l1-contracts/zkstack-out/AdminFunctions.s.sol/AdminFunctions.json"
    );
}
pub use admin_functions::AdminFunctionsAbi;

pub mod i_deploy_ctm {
    alloy::sol!(
        #[sol(rpc)]
        IDeployCTMAbi,
        "../l1-contracts/zkstack-out/IDeployCTM.sol/IDeployCTM.json"
    );
}
pub use i_deploy_ctm::IDeployCTMAbi;

pub mod i_register_ctm {
    alloy::sol!(
        #[sol(rpc)]
        IRegisterCTMAbi,
        "../l1-contracts/zkstack-out/IRegisterCTM.sol/IRegisterCTM.json"
    );
}
pub use i_register_ctm::IRegisterCTMAbi;

pub mod i_deploy_l1_core_contracts {
    alloy::sol!(
        #[sol(rpc)]
        IDeployL1CoreContractsAbi,
        "../l1-contracts/zkstack-out/IDeployL1CoreContracts.sol/IDeployL1CoreContracts.json"
    );
}
pub use i_deploy_l1_core_contracts::IDeployL1CoreContractsAbi;

pub mod il1_native_token_vault {
    alloy::sol!(
        #[sol(rpc)]
        IL1NativeTokenVaultAbi,
        "../l1-contracts/zkstack-out/IL1NativeTokenVault.sol/IL1NativeTokenVault.json"
    );
}
pub use il1_native_token_vault::IL1NativeTokenVaultAbi;

pub mod il2_native_token_vault {
    alloy::sol!(
        #[sol(rpc)]
        IL2NativeTokenVaultAbi,
        "../l1-contracts/zkstack-out/IL2NativeTokenVault.sol/IL2NativeTokenVault.json"
    );
}
pub use il2_native_token_vault::IL2NativeTokenVaultAbi;

pub mod il1_asset_router {
    alloy::sol!(
        #[sol(rpc)]
        IL1AssetRouterAbi,
        "../l1-contracts/zkstack-out/IL1AssetRouter.sol/IL1AssetRouter.json"
    );
}
pub use il1_asset_router::IL1AssetRouterAbi;

pub mod il2_asset_router {
    alloy::sol!(
        #[sol(rpc)]
        IL2AssetRouterAbi,
        "../l1-contracts/zkstack-out/IL2AssetRouter.sol/IL2AssetRouter.json"
    );
}
pub use il2_asset_router::IL2AssetRouterAbi;

pub mod ctm_ext {
    alloy::sol!(
        #[sol(rpc)]
        interface IChainTypeManagerExt {
            function L1_BYTECODES_SUPPLIER() external view returns (address);
        }
    );
}
pub use ctm_ext::IChainTypeManagerExt;

pub mod testnet_verifier {
    alloy::sol!(
        #[sol(rpc)]
        interface ITestnetVerifier {
            function isTestnetVerifier() external view returns (bool);
            // Legacy pre-v34 name (a public constant on testnet verifiers of those versions).
            function IS_TESTNET_VERIFIER() external view returns (bool);
        }
    );
}
pub use testnet_verifier::ITestnetVerifier;

// `zkstack-out` does not export `RollupDAManager`, so only the getter protocol-ops reads is mirrored.
pub mod rollup_da_manager {
    alloy::sol!(
        #[sol(rpc)]
        interface RollupDAManagerAbi {
            function isPairAllowed(address _l1DAValidator, uint8 _l2DACommitmentScheme) external view returns (bool);
        }
    );
}
pub use rollup_da_manager::RollupDAManagerAbi;

pub mod i_core_upgrade_prepare {
    alloy::sol!(
        #[sol(rpc)]
        ICoreUpgradePrepareAbi,
        "../l1-contracts/zkstack-out/IUpgradePrepare.sol/ICoreUpgradePrepare.json"
    );
}
pub use i_core_upgrade_prepare::ICoreUpgradePrepareAbi;

pub mod i_ctm_upgrade_prepare {
    alloy::sol!(
        #[sol(rpc)]
        ICTMUpgradePrepareAbi,
        "../l1-contracts/zkstack-out/IUpgradePrepare.sol/ICTMUpgradePrepare.json"
    );
}
pub use i_ctm_upgrade_prepare::ICTMUpgradePrepareAbi;

pub mod i_finalize_chain_init {
    // Hand-declared: the artifact JSON's `enum L2DACommitmentScheme`
    // internalType breaks sol!'s JSON path, so the struct is declared inline
    // with `uint8` (identical ABI encoding). Field order verified against
    // zkstack-out/IFinalizeChainInit.sol/IFinalizeChainInit.json.
    alloy::sol!(
        interface IFinalizeChainInitAbi {
            struct FinalizeChainInitParams {
                address chainAdmin;
                address diamondProxy;
                address bridgehub;
                uint256 chainId;
                address l1DaValidator;
                address tokenMultiplierSetter;
                uint8 l2DaCommitmentScheme;
                uint8 pubdataContent;
                bool shouldUnpauseDeposits;
                bool shouldSetDaValidatorPair;
                bool shouldSetPubdataContent;
                bool shouldMakePermanentRollup;
            }

            function finalizeChainInit(FinalizeChainInitParams _params) external;
        }
    );
}
pub use i_finalize_chain_init::IFinalizeChainInitAbi;

pub(crate) mod simulator {
    alloy::sol! {
        struct ChainAdminCall {
            address target;
            uint256 value;
            bytes data;
        }

        #[sol(rpc)]
        interface ICtmOwner {
            function owner() external view returns (address);
        }

        interface ChainAdminAbi {
            function multicall(ChainAdminCall[] _calls, bool _requireSuccess) external payable;
        }
    }
}

#[cfg(test)]
pub(crate) mod simulator_test {
    alloy::sol! {
        function setUpgradeTimestamp(uint256 chainId, uint256 timestamp);
        struct FacetCut { address facet; uint8 action; bool isFreezable; bytes4[] selectors; }
        struct DiamondCutData { FacetCut[] facetCuts; address initAddress; bytes initCalldata; }
        function upgradeChainFromVersion(address chain, uint256 oldProtocolVersion, DiamondCutData diamondCut);
    }
}

pub(crate) mod verifier_only {
    alloy::sol! {
        #[sol(rpc)]
        interface IVerifierOnlyCtm {
            function owner() external view returns (address);
            function BRIDGE_HUB() external view returns (address);
            function protocolVersion() external view returns (uint256);
            function protocolVersionVerifier(uint256 _protocolVersion) external view returns (address);
            function protocolVersionIsActive(uint256 _protocolVersion) external view returns (bool);
            function upgradeCutHash(uint256 _protocolVersion) external view returns (bytes32);
            function initialCutHash() external view returns (bytes32);
            function initialForceDeploymentHash() external view returns (bytes32);
            function newChainCreationParamsBlock(uint256 _protocolVersion) external view returns (uint256);
            function defaultUpgrade() external view returns (address);
        }

        #[sol(rpc)]
        interface IVerifierOnlyVerifier {
            function verificationKeyHash() external view returns (bytes32);
            function PLONK_VERIFIER() external view returns (address);
            function IS_TESTNET_VERIFIER() external view returns (bool);
        }

        #[sol(rpc)]
        interface IVerifierOnlyStageValidator {
            function CHAIN_TYPE_MANAGER() external view returns (address);
            function NEW_PROTOCOL_VERSION() external view returns (uint256);
        }

        #[sol(rpc)]
        interface IVerifierOnlyTimer {
            function TIMER_GOVERNANCE() external view returns (address);
            function INITIAL_DELAY() external view returns (uint256);
            function deadline() external view returns (uint256);
        }

        #[sol(rpc)]
        interface IVerifierOnlyBridgehub {
            function chainAssetHandler() external view returns (address);
            function getZKChain(uint256 _chainId) external view returns (address);
        }

        #[sol(rpc)]
        interface IVerifierOnlyChainAssetHandler {
            function migrationPaused() external view returns (bool);
        }

        #[sol(rpc)]
        interface IVerifierOnlyChain {
            function getProtocolVersion() external view returns (uint256);
            function getVerifier() external view returns (address);
        }

        /// The two ways the governance stages are executed by hand.
        interface IVerifierOnlyExecution {
            struct Call {
                address target;
                uint256 value;
                bytes data;
            }
            struct Operation {
                Call[] calls;
                bytes32 predecessor;
                bytes32 salt;
            }
            /// `Governance.execute`, once per stage.
            function execute(Operation calldata _operation) external payable;
            /// `EmergencyUpgradeBoard.executeEmergencyUpgrade`, once per stage.
            function executeEmergencyUpgrade(
                Call[] calldata _calls,
                bytes32 _salt,
                bytes calldata _guardiansSignatures,
                bytes calldata _securityCouncilSignatures,
                bytes calldata _zkFoundationSignatures
            ) external;
        }
    }
}

#[cfg(test)]
pub(crate) mod description_test {
    alloy::sol! {
        struct Call { address target; uint256 value; bytes data; }
        function multicall(Call[] calls, bool requireSuccess);
        function setUpgradeTimestamp(uint256 first, uint256 timestamp);
        function pauseMigration();
        function startTimer();
        function createNewVerifierOnlyUpgrade(uint256 oldVersion, uint256 deadline, uint256 newVersion, address verifier);
        function setAddresses();
        function upgrade(address proxy, address implementation);
    }
}

pub(crate) mod tx_origin {
    alloy::sol! {
        #[sol(rpc)]
        interface ITxOriginAsserter {
            function assertTxOrigin() external view;
            function authority() external view returns (address);
        }

        #[sol(rpc)]
        interface IAuthoritySafe {
            function getOwners() external view returns (address[] memory);
        }
    }
}
