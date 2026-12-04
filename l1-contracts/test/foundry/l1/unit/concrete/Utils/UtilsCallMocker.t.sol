// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IManifestHash} from "contracts/upgrades/registry/objects/IManifestHash.sol";
import {Test} from "forge-std/Test.sol";
import {Utils} from "./Utils.sol";

import {IL1AssetRouter} from "contracts/bridge/asset-router/IL1AssetRouter.sol";

import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {INativeTokenVaultBase} from "contracts/bridge/ntv/INativeTokenVaultBase.sol";
import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {ICTMRelease} from "contracts/upgrades/registry/objects/ICTMRelease.sol";
import {ETH_TOKEN_ADDRESS} from "contracts/common/Config.sol";
import {L2_ASSET_ROUTER_ADDR, L2_NATIVE_TOKEN_VAULT_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {GenesisFacet} from "../../../../../../contracts/upgrades/registry/RegistryTypes.sol";

// solhint-enable max-line-length

contract UtilsCallMockerTest is Test {
    /// @dev Sentinel for the selector-only (any chain id) shape of the bridgehub mocks.
    uint256 internal constant ANY_CHAIN_ID = 0;

    address private constant DEFAULT_CHAIN_TYPE_MANAGER = address(0x1234567890876543567890);
    uint256 private constant DEFAULT_PROTOCOL_VERSION = 0;

    // Original function for backward compatibility - uses Utils.TEST_CHAIN_TYPE_MANAGER as the CTM
    function mockDiamondInitInteropCenterCallsWithAddress(
        address bridgehub,
        address assetRouter,
        bytes32 baseTokenAssetId
    ) public {
        // Default chainTypeManager address, equal to Utils.TEST_CHAIN_TYPE_MANAGER
        address defaultChainTypeManager = address(0x1234567890876543567890);
        mockDiamondInitInteropCenterCallsWithAddress(bridgehub, assetRouter, baseTokenAssetId, defaultChainTypeManager);
    }

    /// @notice The backward-compatible shape, with the bridgehub's `baseTokenAssetId` mock scoped
    ///         to ONE chain id (see the six-argument overload for why that matters).
    function mockDiamondInitInteropCenterCallsForChain(
        address bridgehub,
        address assetRouter,
        bytes32 baseTokenAssetId,
        uint256 baseTokenAssetIdChainId
    ) public {
        // solhint-disable-next-line func-named-parameters
        mockDiamondInitInteropCenterCallsWithAddress(
            bridgehub,
            assetRouter,
            baseTokenAssetId,
            address(0x1234567890876543567890),
            makeAddr("permissionlessValidator"),
            baseTokenAssetIdChainId
        );
    }

    // Overloaded version that accepts chainTypeManager address
    function mockDiamondInitInteropCenterCallsWithAddress(
        address bridgehub,
        address assetRouter,
        bytes32 baseTokenAssetId,
        address chainTypeManager
    ) public {
        // Default permissionless validator address
        mockDiamondInitInteropCenterCallsWithAddress(
            bridgehub,
            assetRouter,
            baseTokenAssetId,
            chainTypeManager,
            makeAddr("permissionlessValidator")
        );
    }

    // Overloaded version that accepts chainTypeManager and permissionlessValidator addresses
    function mockDiamondInitInteropCenterCallsWithAddress(
        address bridgehub,
        address assetRouter,
        bytes32 baseTokenAssetId,
        address chainTypeManager,
        address permissionlessValidator
    ) public {
        // solhint-disable-next-line func-named-parameters
        mockDiamondInitInteropCenterCallsWithAddress(
            bridgehub,
            assetRouter,
            baseTokenAssetId,
            chainTypeManager,
            permissionlessValidator,
            ANY_CHAIN_ID
        );
    }

    /// @notice As above, but scopes the bridgehub's `baseTokenAssetId` mock to ONE chain id.
    /// @dev Fixtures whose bridgehub is REAL must pass the chain being created: a selector-only
    ///      mock would make every chain id read as registered, and tests that assert an
    ///      unregistered chain reads `bytes32(0)` would silently pass against the mock.
    function mockDiamondInitInteropCenterCallsWithAddress(
        address bridgehub,
        address assetRouter,
        bytes32 baseTokenAssetId,
        address chainTypeManager,
        address permissionlessValidator,
        uint256 baseTokenAssetIdChainId
    ) public {
        // DiamondInit derives everything but (chainId, admin) from the CTM (= the proxy
        // deployer) and the bridgehub; some fixtures pass a zero asset id, which DiamondInit
        // rejects, so substitute the shared test constant.
        if (baseTokenAssetId == bytes32(0)) {
            baseTokenAssetId = Utils.TEST_BASE_TOKEN_ASSET_ID;
        }
        // solhint-disable-next-line func-named-parameters
        mockCtmDerivedInitValues(
            chainTypeManager,
            bridgehub,
            baseTokenAssetId,
            Utils.TEST_VALIDATOR_TIMELOCK,
            Utils.TEST_STORED_BATCH_ZERO,
            baseTokenAssetIdChainId
        );

        address nativeTokenVault = makeAddr("nativeTokenVault");
        if (assetRouter == address(0)) {
            assetRouter = makeAddr("assetRouter");
        } else if (assetRouter == L2_ASSET_ROUTER_ADDR) {
            nativeTokenVault = L2_NATIVE_TOKEN_VAULT_ADDR;
        }

        vm.mockCall(bridgehub, abi.encodeWithSelector(IBridgehubBase.assetRouter.selector), abi.encode(assetRouter));
        vm.mockCall(
            assetRouter,
            abi.encodeWithSelector(IL1AssetRouter.nativeTokenVault.selector),
            abi.encode(nativeTokenVault)
        );
        vm.mockCall(
            nativeTokenVault,
            abi.encodeWithSelector(INativeTokenVaultBase.originChainId.selector, baseTokenAssetId),
            abi.encode(block.chainid)
        );
        vm.mockCall(
            nativeTokenVault,
            abi.encodeWithSelector(INativeTokenVaultBase.originToken.selector, baseTokenAssetId),
            abi.encode(ETH_TOKEN_ADDRESS)
        );

        if (permissionlessValidator == address(0)) {
            permissionlessValidator = Utils.TEST_PERMISSIONLESS_VALIDATOR;
        }
        vm.mockCall(
            chainTypeManager,
            abi.encodeWithSelector(IChainTypeManager.PERMISSIONLESS_VALIDATOR.selector),
            abi.encode(permissionlessValidator)
        );
        mockGenesisRegistry(chainTypeManager);
    }

    /// @notice Mocks the CTM getters DiamondInit derives its initialization values from — the
    ///         CTM is `msg.sender` during the diamond proxy construction, so direct-diamond
    ///         fixtures prank as `chainTypeManager` and mock these on it. Also mocks the
    ///         bridgehub's `baseTokenAssetId` lookup (selector-only: any chain id).
    /// @dev `ANY_CHAIN_ID` selects that selector-only shape; a real chain id scopes the mock.
    /// @dev Call again with different values to override (later mocks win).
    function mockCtmDerivedInitValues(
        address chainTypeManager,
        address bridgehub,
        bytes32 baseTokenAssetId,
        address validatorTimelock,
        bytes32 storedBatchZero
    ) public {
        // solhint-disable-next-line func-named-parameters
        mockCtmDerivedInitValues(
            chainTypeManager,
            bridgehub,
            baseTokenAssetId,
            validatorTimelock,
            storedBatchZero,
            ANY_CHAIN_ID
        );
    }

    /// @notice As above, with the bridgehub's `baseTokenAssetId` mock scoped to one chain id.
    function mockCtmDerivedInitValues(
        address chainTypeManager,
        address bridgehub,
        bytes32 baseTokenAssetId,
        address validatorTimelock,
        bytes32 storedBatchZero,
        uint256 baseTokenAssetIdChainId
    ) public {
        vm.mockCall(
            chainTypeManager,
            abi.encodeWithSelector(IChainTypeManager.BRIDGE_HUB.selector),
            abi.encode(bridgehub)
        );
        vm.mockCall(
            chainTypeManager,
            abi.encodeWithSelector(IChainTypeManager.protocolVersion.selector),
            abi.encode(uint256(0))
        );
        vm.mockCall(
            chainTypeManager,
            abi.encodeWithSelector(IChainTypeManager.validatorTimelockPostV29.selector),
            abi.encode(validatorTimelock)
        );
        vm.mockCall(
            chainTypeManager,
            abi.encodeWithSelector(IChainTypeManager.storedBatchZero.selector),
            abi.encode(storedBatchZero)
        );
        if (baseTokenAssetIdChainId == ANY_CHAIN_ID) {
            vm.mockCall(
                bridgehub,
                abi.encodeWithSelector(IBridgehubBase.baseTokenAssetId.selector),
                abi.encode(baseTokenAssetId)
            );
        } else {
            vm.mockCall(
                bridgehub,
                abi.encodeWithSelector(IBridgehubBase.baseTokenAssetId.selector, baseTokenAssetIdChainId),
                abi.encode(baseTokenAssetId)
            );
        }
    }

    /// @notice Mocks the CTM's genesis registry pointer and the registry itself for DiamondInit.
    function mockGenesisRegistry(address chainTypeManager) public {
        vm.mockCall(
            chainTypeManager,
            abi.encodeWithSelector(IChainTypeManager.currentRelease.selector),
            abi.encode(Utils.TEST_GENESIS_REGISTRY)
        );
        mockGenesisRegistryContract();
    }

    /// @notice Mocks the genesis registry at `Utils.TEST_GENESIS_REGISTRY` for DiamondInit.
    /// @dev The registry is mocked rather than deployed on purpose: these fixtures isolate the
    ///      diamond from the CTM (which is itself mocked or initialized at protocol version 0,
    ///      which a real `GenesisRegistry` cannot pin) and install their facets via the cut's
    ///      own `facetCuts`, often with hand-picked selector subsets. The mocked registry
    ///      therefore pins NO facets (empty list, so DiamondInit installs nothing further) and
    ///      only serves the verifier and genesis params DiamondInit / the CTM read at genesis.
    function mockGenesisRegistryContract() public {
        mockReleaseAt(Utils.TEST_GENESIS_REGISTRY, 0);
    }

    /// @notice The stand-in {mockGenesisRegistryContract} installs, at `_release` and pinning
    ///         `_protocolVersion` — for fixtures that move the CTM to a release of another version.
    function mockReleaseAt(address _release, uint256 _protocolVersion) public {
        address genesisRegistry = _release;
        // The mocked release must carry CODE — a release is called, not just recorded, and a
        // call into a codeless address is rejected before the mock ever answers. The audited
        // `CTMRelease` runtime code is what gets etched (read from the artifacts, since zksolc
        // rejects `type(T).runtimeCode`); its behaviour is then mocked on top.
        vm.etch(genesisRegistry, vm.getDeployedCode("CTMRelease.sol:CTMRelease"));
        vm.mockCall(genesisRegistry, abi.encodeWithSelector(ICTMRelease.validate.selector), bytes(""));
        vm.mockCall(
            genesisRegistry,
            abi.encodeWithSelector(IManifestHash.manifestHash.selector),
            abi.encode(bytes32("mock-genesis-manifest"))
        );
        vm.mockCall(
            genesisRegistry,
            abi.encodeWithSelector(ICTMRelease.protocolVersion.selector),
            abi.encode(_protocolVersion)
        );
        // The mocked registry's `diamondInit()` placeholder is the registry itself.
        vm.mockCall(
            genesisRegistry,
            abi.encodeWithSelector(ICTMRelease.diamondInit.selector),
            abi.encode(genesisRegistry)
        );
        vm.mockCall(
            genesisRegistry,
            abi.encodeWithSelector(ICTMRelease.genesisFacets.selector),
            abi.encode(new GenesisFacet[](0))
        );
        // Genesis params the CTM reads back via `storedBatchZero()` / `l1GenesisUpgrade()`. All
        // non-zero, as a real release requires; fixtures that actually run the genesis upgrade
        // (i.e. create a chain through the CTM) re-mock `genesisParams` with their real
        // genesis-upgrade address.
        vm.mockCall(
            genesisRegistry,
            abi.encodeWithSelector(ICTMRelease.genesisParams.selector),
            abi.encode(
                genesisRegistry, // genesisUpgrade (placeholder non-zero)
                bytes32(uint256(0x01)), // genesisBatchHash
                uint64(0x01) // genesisIndexRepeatedStorageChanges
            )
        );
        // New chains read their force-deployments blob from the registry (empty in fixtures).
        vm.mockCall(
            genesisRegistry,
            abi.encodeWithSelector(ICTMRelease.fixedForceDeploymentsData.selector),
            abi.encode(bytes(""))
        );
        // The verifier is part of the release's installed chain state; `DiamondInit` reads it from
        // here. Fixtures that assert on a specific verifier re-mock it via
        // `mockChainTypeManagerVerifier`.
        vm.mockCall(
            genesisRegistry,
            abi.encodeWithSelector(ICTMRelease.verifier.selector),
            abi.encode(genesisRegistry)
        );
    }

    /// @notice Mocks the verifier `DiamondInit` reads, which lives on the release.
    /// @dev The chainTypeManager address (0x1234567890876543567890) matches
    ///      Utils.TEST_CHAIN_TYPE_MANAGER, which direct-diamond fixtures prank as.
    function mockChainTypeManagerVerifier(address verifier) public {
        mockGenesisRegistry(DEFAULT_CHAIN_TYPE_MANAGER);
        vm.mockCall(
            Utils.TEST_GENESIS_REGISTRY,
            abi.encodeWithSelector(ICTMRelease.verifier.selector),
            abi.encode(verifier)
        );
    }

    /// @notice Mocks the ServerNotifier of the chain type manager, which the chain's configuration setters accept
    /// besides the chain admin; `address(0)` for none.
    function mockServerNotifier(address _chainTypeManager, address _serverNotifier) public {
        vm.mockCall(
            _chainTypeManager,
            abi.encodeWithSelector(IChainTypeManager.serverNotifierAddress.selector),
            abi.encode(_serverNotifier)
        );
    }

    function test() internal virtual {}
}
