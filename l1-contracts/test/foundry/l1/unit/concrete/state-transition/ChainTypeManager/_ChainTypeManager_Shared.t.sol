// SPDX-License-Identifier: MIT

pragma solidity ^0.8.21;

import {StdStorage, stdStorage} from "forge-std/Test.sol";

import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";
import {Ownable2Step} from "@openzeppelin/contracts-v4/access/Ownable2Step.sol";
import {Call} from "contracts/governance/Common.sol";
import {IUpgradeExecutorBase} from "contracts/governance/IUpgradeExecutorBase.sol";
import {ServerNotifier} from "contracts/governance/ServerNotifier.sol";

import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";

import {L2_DA_COMMITMENT_SCHEME, Utils} from "foundry-test/l1/unit/concrete/Utils/Utils.sol";
import {ISelfDescribingFacet} from "contracts/state-transition/chain-interfaces/ISelfDescribingFacet.sol";
import {L1Bridgehub} from "contracts/core/bridgehub/L1Bridgehub.sol";
import {IL1AssetRouter} from "contracts/bridge/asset-router/IL1AssetRouter.sol";

import {UtilsFacet} from "foundry-test/l1/unit/concrete/Utils/UtilsFacet.sol";
import {AdminFacet} from "contracts/state-transition/chain-deps/facets/Admin.sol";
import {ExecutorFacet} from "contracts/state-transition/chain-deps/facets/Executor.sol";
import {GettersFacet} from "contracts/state-transition/chain-deps/facets/Getters.sol";
import {MailboxFacet} from "contracts/state-transition/chain-deps/facets/Mailbox.sol";
import {MigratorFacet} from "contracts/state-transition/chain-deps/facets/Migrator.sol";
import {CommitterFacet} from "contracts/state-transition/chain-deps/facets/Committer.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";
import {DiamondInit} from "contracts/state-transition/chain-deps/DiamondInit.sol";
import {L1GenesisUpgrade} from "contracts/upgrades/L1GenesisUpgrade.sol";
import {ChainTypeManager} from "contracts/state-transition/ChainTypeManager.sol";
import {IChainTypeManager, ChainTypeManagerInitializeData} from "contracts/state-transition/IChainTypeManager.sol";
import {ICTMRelease} from "contracts/upgrades/registry/objects/ICTMRelease.sol";
import {ICTMTransition} from "contracts/upgrades/registry/objects/ICTMTransition.sol";
import {ICommittedUpgrade} from "contracts/upgrades/registry/objects/ICommittedUpgrade.sol";
import {L2UpgradePlan} from "contracts/upgrades/registry/RegistryTypes.sol";
import {ZKsyncOSTestnetVerifier} from "contracts/state-transition/verifiers/ZKsyncOSTestnetVerifier.sol";
import {BytecodesSupplier} from "contracts/upgrades/BytecodesSupplier.sol";

import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {ZeroAddress} from "contracts/common/L1ContractErrors.sol";
import {ICTMDeploymentTracker} from "contracts/core/ctm-deployment/ICTMDeploymentTracker.sol";
import {L1MessageRoot} from "contracts/core/message-root/L1MessageRoot.sol";

import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {IERC20Metadata} from "@openzeppelin/contracts-v4/token/ERC20/extensions/IERC20Metadata.sol";
import {IEIP7702Checker} from "contracts/state-transition/chain-interfaces/IEIP7702Checker.sol";

import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {UtilsCallMockerTest} from "foundry-test/l1/unit/concrete/Utils/UtilsCallMocker.t.sol";
import {L1ChainAssetHandler} from "contracts/core/chain-asset-handler/L1ChainAssetHandler.sol";
import {IL1MessageRoot} from "contracts/core/message-root/IL1MessageRoot.sol";
import {PermissionlessValidator} from "contracts/state-transition/validators/PermissionlessValidator.sol";
import {GenesisFacet} from "../../../../../../../contracts/upgrades/registry/RegistryTypes.sol";

contract ChainTypeManagerTest is UtilsCallMockerTest {
    using stdStorage for StdStorage;

    ChainTypeManager internal chainTypeManager;
    ChainTypeManager internal chainContractAddress;
    /// @dev The CTM's `L1_BYTECODES_SUPPLIER`: a real supplier, so the registry objects' publication
    ///      checks run against the same contract the prepare pipeline publishes factory deps to.
    BytecodesSupplier internal bytecodesSupplier;
    L1GenesisUpgrade internal genesisUpgradeContract;
    L1Bridgehub internal bridgehub;
    L1ChainAssetHandler internal chainAssetHandler;
    L1MessageRoot internal messageroot;
    PermissionlessValidator internal permissionlessValidator;
    address internal rollupL1DAValidator;
    RollupDAManager internal rollupDAManager;
    address internal diamondInit;
    address internal governor;
    address internal admin;
    address internal baseToken;
    address internal sharedBridge;
    address internal validator;
    address internal l1Nullifier;
    address internal serverNotifier;
    bytes32 internal baseTokenAssetId = DataEncoding.encodeNTVAssetId(block.chainid, baseToken);
    address internal newChainAdmin;
    uint256 internal l1ChainId = 5;
    uint256 internal chainId = 112;
    address internal testnetVerifier = address(new ZKsyncOSTestnetVerifier(IVerifier(address(this))));
    bytes internal forceDeploymentsData = hex"";

    uint256 internal zkChainId = 9;
    uint256 internal constant MAX_NUMBER_OF_ZK_CHAINS = 10;

    Diamond.FacetCut[] internal facetCuts;

    function deploy() public {
        // Avoid block.timestamp == 0 to keep paused-deposits sentinel semantics stable in tests.
        vm.warp(1);

        governor = makeAddr("governor");
        admin = makeAddr("admin");
        baseToken = makeAddr("baseToken");
        sharedBridge = makeAddr("sharedBridge");
        validator = makeAddr("validator");
        l1Nullifier = makeAddr("l1Nullifier");
        serverNotifier = makeAddr("serverNotifier");
        bridgehub = new L1Bridgehub(governor, MAX_NUMBER_OF_ZK_CHAINS);
        chainAssetHandler = new L1ChainAssetHandler(governor, address(bridgehub));
        permissionlessValidator = new PermissionlessValidator();
        messageroot = L1MessageRoot(
            address(
                new TransparentUpgradeableProxy(
                    address(new L1MessageRoot(address(bridgehub), address(chainAssetHandler))),
                    address(uint160(1)),
                    abi.encodeCall(L1MessageRoot.initialize, ())
                )
            )
        );
        stdstore
            .target(address(messageroot))
            .sig(IL1MessageRoot.v31UpgradeChainBatchNumber.selector)
            .with_key(chainId)
            .checked_write(uint256(1));
        // No chain here enables interop: the sender is mocked to report every feature off.
        address chainRegistrationSender = makeAddr("chainRegistrationSender");
        vm.mockCall(
            chainRegistrationSender,
            abi.encodeWithSelector(IChainRegistrationSender.isChainFeatureEnabled.selector),
            abi.encode(false)
        );
        vm.prank(governor);
        bridgehub.setAddresses(
            sharedBridge,
            ICTMDeploymentTracker(address(0)),
            messageroot,
            address(chainAssetHandler),
            chainRegistrationSender
        );
        vm.prank(governor);
        chainAssetHandler.setAddresses();

        newChainAdmin = makeAddr("chainadmin");

        bytecodesSupplier = new BytecodesSupplier();
        chainTypeManager = new ChainTypeManager(
            address(bridgehub),
            address(bytecodesSupplier),
            address(permissionlessValidator),
            address(0)
        );
        diamondInit = address(new DiamondInit());
        genesisUpgradeContract = new L1GenesisUpgrade();
        rollupDAManager = new RollupDAManager();

        facetCuts.push(
            Diamond.FacetCut({
                facet: address(new UtilsFacet()),
                action: Diamond.Action.Add,
                isFreezable: true,
                selectors: Utils.getUtilsFacetSelectors()
            })
        );
        facetCuts.push(
            Diamond.FacetCut({
                facet: address(new AdminFacet(block.chainid, rollupDAManager)),
                action: Diamond.Action.Add,
                isFreezable: false,
                selectors: Utils.getAdminSelectors()
            })
        );
        facetCuts.push(
            Diamond.FacetCut({
                facet: address(new ExecutorFacet()),
                action: Diamond.Action.Add,
                isFreezable: true,
                selectors: Utils.getExecutorSelectors()
            })
        );
        facetCuts.push(
            Diamond.FacetCut({
                facet: address(new GettersFacet()),
                action: Diamond.Action.Add,
                isFreezable: false,
                selectors: Utils.getGettersSelectors()
            })
        );
        facetCuts.push(
            Diamond.FacetCut({
                facet: address(
                    new MailboxFacet(block.chainid, address(0), IEIP7702Checker(makeAddr("eip7702Checker")), false)
                ),
                action: Diamond.Action.Add,
                isFreezable: false,
                selectors: Utils.getMailboxSelectors()
            })
        );
        facetCuts.push(
            Diamond.FacetCut({
                facet: address(new MigratorFacet(block.chainid, false)),
                action: Diamond.Action.Add,
                isFreezable: false,
                selectors: Utils.getMigratorSelectors()
            })
        );
        facetCuts.push(
            Diamond.FacetCut({
                facet: address(new CommitterFacet(block.chainid)),
                action: Diamond.Action.Add,
                isFreezable: true,
                selectors: Utils.getCommitterSelectors()
            })
        );

        // The fixture's CTM runs at protocol version 0, which a real `GenesisRegistry` cannot
        // pin (zero doubles as its init guard), so the registry the CTM reads is mocked: base
        // system hashes + genesis params here, and the diamond facet set is mocked per chain
        // creation from the cut the test passes to `createNewChain` (see `_mockGenesisRegistryFacets`).
        mockGenesisRegistryContract();
        // Re-mock `genesisParams` with the fixture's real genesis-upgrade contract (the CTM calls
        // it while creating a chain) and pin this fixture's `DiamondInit` in the registry.
        vm.mockCall(
            Utils.TEST_GENESIS_REGISTRY,
            abi.encodeWithSelector(ICTMRelease.genesisParams.selector),
            abi.encode(address(genesisUpgradeContract), bytes32(uint256(0x01)), uint64(0x01))
        );
        vm.mockCall(
            Utils.TEST_GENESIS_REGISTRY,
            abi.encodeWithSelector(ICTMRelease.diamondInit.selector),
            abi.encode(diamondInit)
        );

        ChainTypeManagerInitializeData memory ctmInitializeDataNoGovernor = ChainTypeManagerInitializeData({
            owner: address(0),
            validatorTimelock: validator,
            currentRelease: Utils.TEST_GENESIS_REGISTRY,
            serverNotifier: serverNotifier
        });

        vm.expectRevert(ZeroAddress.selector);
        new TransparentUpgradeableProxy(
            address(chainTypeManager),
            admin,
            abi.encodeCall(IChainTypeManager.initialize, ctmInitializeDataNoGovernor)
        );

        ChainTypeManagerInitializeData memory ctmInitializeData = ChainTypeManagerInitializeData({
            owner: governor,
            validatorTimelock: validator,
            currentRelease: _fixtureGenesisRelease(),
            serverNotifier: serverNotifier
        });

        TransparentUpgradeableProxy transparentUpgradeableProxy = new TransparentUpgradeableProxy(
            address(chainTypeManager),
            admin,
            abi.encodeCall(IChainTypeManager.initialize, ctmInitializeData)
        );
        chainContractAddress = ChainTypeManager(address(transparentUpgradeableProxy));

        // A real ecosystem always has its CTM registered on the Bridgehub, and the
        // ChainAssetHandler now relies on it: the authority to pause a CTM's migrations is
        // derived from `chainTypeManagerIsRegistered` plus that CTM's own owner.
        // Guarded: some suites register it themselves, and `addChainTypeManager` refuses a repeat.
        if (!bridgehub.chainTypeManagerIsRegistered(address(chainContractAddress))) {
            vm.prank(governor);
            bridgehub.addChainTypeManager(address(chainContractAddress));
        }

        rollupL1DAValidator = Utils.deployL1RollupDAValidatorBytecode();
        rollupDAManager.updateDAPair(rollupL1DAValidator, L2_DA_COMMITMENT_SCHEME, true);
    }

    /// @dev The release the fixture CTM is initialized with — and so the version it starts at and
    ///      the release its first chain is created from. The mocked stand-in at version 0 by
    ///      default ({mockGenesisRegistryContract}); a suite whose transitions depart from a REAL
    ///      release starts its CTM on one, since a release only ever changes at a version edge.
    ///      Called by {deploy} once the facets, `diamondInit`, the genesis upgrade and the verifier
    ///      exist.
    function _fixtureGenesisRelease() internal virtual returns (address) {
        return Utils.TEST_GENESIS_REGISTRY;
    }

    /// @dev A mocked release pinning `_protocolVersion` (see {mockReleaseAt}): what a mocked
    ///      transition ({_mockTransition}) names and installs.
    function _releaseAt(uint256 _protocolVersion) internal returns (address release) {
        release = makeAddr(string.concat("release-", vm.toString(_protocolVersion)));
        mockReleaseAt(release, _protocolVersion);
    }

    /// @dev A stand-in transition answering exactly the reads `setNewVersionUpgradeFromTransition`
    ///      makes, so each test can make one of them disagree with the CTM. A real `CTMTransition`
    ///      is covered in `Upgrades/registry/CTMUpgradeExecutor.t.sol`; here the subject is the
    ///      CTM's bookkeeping, not the object.
    function _mockTransition(
        address _fromRelease,
        uint256 _oldVersion,
        uint256 _newVersion,
        address _newRelease,
        uint256 _oldVersionDeadline
    ) internal returns (ICTMTransition transition) {
        transition = ICTMTransition(
            makeAddr(string.concat("transition-", vm.toString(_oldVersion), "-", vm.toString(_newVersion)))
        );
        vm.etch(address(transition), hex"00");
        vm.mockCall(address(transition), abi.encodeCall(ICTMTransition.fromRelease, ()), abi.encode(_fromRelease));
        vm.mockCall(
            address(transition),
            abi.encodeCall(ICTMTransition.oldProtocolVersion, ()),
            abi.encode(_oldVersion)
        );
        vm.mockCall(
            address(transition),
            abi.encodeCall(ICTMTransition.newProtocolVersion, ()),
            abi.encode(_newVersion)
        );
        vm.mockCall(address(transition), abi.encodeCall(ICTMTransition.newRelease, ()), abi.encode(_newRelease));
        vm.mockCall(
            address(transition),
            abi.encodeCall(ICTMTransition.oldProtocolVersionDeadline, ()),
            abi.encode(_oldVersionDeadline)
        );
        vm.mockCall(
            address(transition),
            abi.encodeCall(ICTMTransition.chainUpgradeEngine, ()),
            abi.encode(makeAddr("chainUpgradeEngine"))
        );
        // The commit's own checks: the code the transition names, and an L2 plan with nothing to
        // publish.
        vm.mockCall(address(transition), abi.encodeCall(ICTMTransition.validate, ()), "");
        L2UpgradePlan memory emptyPlan;
        vm.mockCall(address(transition), abi.encodeCall(ICommittedUpgrade.l2Plan, ()), abi.encode(emptyPlan));
    }

    /// @dev Moves the fixture CTM from its current version to `_newVersion` through a mocked
    ///      transition departing its current release, with `_oldVersionDeadline` pinned for the
    ///      departed version. Returns the release it installed.
    function _commitMockedEdge(uint256 _newVersion, uint256 _oldVersionDeadline) internal returns (address newRelease) {
        newRelease = _releaseAt(_newVersion);
        ICTMTransition transition = _mockTransition(
            chainContractAddress.currentRelease(),
            chainContractAddress.protocolVersion(),
            _newVersion,
            newRelease,
            _oldVersionDeadline
        );
        vm.prank(governor);
        chainContractAddress.setNewVersionUpgradeFromTransition(transition);
    }

    function getDiamondCutData(address _diamondInit) internal view returns (Diamond.DiamondCutData memory) {
        // The committed cut carries no init payload: DiamondInit reads everything it needs from
        // the CTM and its (mocked) genesis registry. The fixture facets still ride in the cut's
        // own `facetCuts` since the mocked registry pins none.
        return Diamond.DiamondCutData({facetCuts: facetCuts, initAddress: _diamondInit, initCalldata: ""});
    }

    function getDiamondCutDataWithCustomFacets(
        address _diamondInit,
        Diamond.FacetCut[] memory _facetCuts
    ) internal pure returns (Diamond.DiamondCutData memory) {
        return Diamond.DiamondCutData({facetCuts: _facetCuts, initAddress: _diamondInit, initCalldata: bytes("")});
    }

    function getCTMInitData() internal view returns (bytes memory) {
        return abi.encode(abi.encode(getDiamondCutData(diamondInit)), forceDeploymentsData);
    }

    function createNewChain(Diamond.DiamondCutData memory _diamondCut) internal returns (address) {
        vm.mockCall(
            address(sharedBridge),
            abi.encodeWithSelector(IL1AssetRouter.L1_NULLIFIER.selector),
            abi.encode(l1Nullifier)
        );

        vm.mockCall(
            address(bridgehub),
            abi.encodeWithSelector(IBridgehubBase.baseToken.selector, chainId),
            abi.encode(baseToken)
        );
        vm.mockCall(address(baseToken), abi.encodeWithSelector(IERC20Metadata.name.selector), abi.encode("TestToken"));
        vm.mockCall(address(baseToken), abi.encodeWithSelector(IERC20Metadata.symbol.selector), abi.encode("TT"));
        vm.mockCall(address(baseToken), abi.encodeWithSelector(IERC20Metadata.decimals.selector), abi.encode(18));

        mockDiamondInitInteropCenterCallsWithAddress(address(bridgehub), sharedBridge, baseTokenAssetId);

        // From v32 the CTM builds the genesis cut from its registry, not from a passed cut: mock
        // the registry so `DiamondInit` installs exactly the facets this test wants.
        _mockGenesisRegistryFacets(_diamondCut.facetCuts);

        vm.prank(address(bridgehub));
        return chainContractAddress.createNewChain({_chainId: chainId, _admin: newChainAdmin});
    }

    /// @notice Routing is read from each facet's own self-description; the fixture's test facets
    ///         (e.g. UtilsFacet) do not implement it, so describe them with the cut's routing —
    ///         sorted, since self-described lists are strictly ascending by contract.
    function _mockFacetSelfDescriptions(Diamond.FacetCut[] memory _facetCuts) internal {
        for (uint256 i = 0; i < _facetCuts.length; ++i) {
            vm.mockCall(
                _facetCuts[i].facet,
                abi.encodeWithSelector(ISelfDescribingFacet.selectors.selector),
                abi.encode(_sortSelectors(_facetCuts[i].selectors))
            );
        }
    }

    /// @dev Insertion sort (fixture-sized lists) into a fresh ascending array.
    function _sortSelectors(bytes4[] memory _selectors) internal pure returns (bytes4[] memory sorted) {
        sorted = new bytes4[](_selectors.length);
        for (uint256 i = 0; i < _selectors.length; ++i) {
            uint256 j = i;
            while (j > 0 && sorted[j - 1] > _selectors[i]) {
                sorted[j] = sorted[j - 1];
                --j;
            }
            sorted[j] = _selectors[i];
        }
    }

    /// @notice Mocks the release's typed genesis facet rows from the requested cut.
    function _mockGenesisRegistryFacets(Diamond.FacetCut[] memory _facetCuts) internal {
        GenesisFacet[] memory facets = new GenesisFacet[](_facetCuts.length);
        for (uint256 i = 0; i < _facetCuts.length; ++i) {
            facets[i] = GenesisFacet({facet: _facetCuts[i].facet, isFreezable: _facetCuts[i].isFreezable});
        }
        _mockFacetSelfDescriptions(_facetCuts);
        vm.mockCall(
            Utils.TEST_GENESIS_REGISTRY,
            abi.encodeWithSelector(ICTMRelease.genesisFacets.selector),
            abi.encode(facets)
        );
        // The generic mocker (re-invoked via `mockDiamondInitInteropCenterCallsWithAddress`) resets
        // `diamondInit()` to a self-referential placeholder; re-mock it here, last, so the diamond
        // is initialized against the fixture's real `DiamondInit` rather than the registry mock.
        vm.mockCall(
            Utils.TEST_GENESIS_REGISTRY,
            abi.encodeWithSelector(ICTMRelease.diamondInit.selector),
            abi.encode(diamondInit)
        );
        // `createNewChain` runs the genesis upgrade against `genesisParams.genesisUpgrade`, so it
        // must be the fixture's real upgrade contract. The generic mocker pins a placeholder there;
        // re-mock it here, last, so the real contract is what `createNewChain` reads. Commitment ==
        // 1 keeps both Era and ZKsyncOS genesis validation happy.
        vm.mockCall(
            Utils.TEST_GENESIS_REGISTRY,
            abi.encodeWithSelector(ICTMRelease.genesisParams.selector),
            abi.encode(address(genesisUpgradeContract), bytes32(uint256(0x01)), uint64(0x01))
        );
        // Same reason: the verifier `DiamondInit` installs comes off the release, and the generic
        // mocker resets it to a codeless placeholder. Re-mock the fixture's real verifier last.
        vm.mockCall(
            Utils.TEST_GENESIS_REGISTRY,
            abi.encodeWithSelector(ICTMRelease.verifier.selector),
            abi.encode(testnetVerifier)
        );
    }

    function createNewChainWithId(Diamond.DiamondCutData memory _diamondCut, uint256 id) internal {
        vm.mockCall(
            address(sharedBridge),
            abi.encodeWithSelector(IL1AssetRouter.L1_NULLIFIER.selector),
            abi.encode(l1Nullifier)
        );

        vm.mockCall(
            address(bridgehub),
            abi.encodeWithSelector(IBridgehubBase.baseToken.selector, chainId),
            abi.encode(baseToken)
        );
        vm.mockCall(address(baseToken), abi.encodeWithSelector(IERC20Metadata.name.selector), abi.encode("TestToken"));
        vm.mockCall(address(baseToken), abi.encodeWithSelector(IERC20Metadata.symbol.selector), abi.encode("TT"));
        vm.mockCall(address(baseToken), abi.encodeWithSelector(IERC20Metadata.decimals.selector), abi.encode(18));

        _mockGenesisRegistryFacets(_diamondCut.facetCuts);

        vm.prank(address(bridgehub));
        chainContractAddress.createNewChain({_chainId: id, _admin: newChainAdmin});
    }

    function _mockGetZKChainFromBridgehub(address _chainAddress) internal {
        // We have to mock the call to the bridgehub's getZKChain since we are mocking calls in the ChainTypeManagerTest.createNewChain() as well...
        // So, although ideally the bridgehub SHOULD have responded with the correct address for the chain when we call getZKChain(chainId), in our case it will not
        // So, we mock that behavior again.
        vm.mockCall(address(bridgehub), abi.encodeCall(IBridgehubBase.getZKChain, chainId), abi.encode(_chainAddress));
    }

    /// @notice Points `_ctm` at a real ServerNotifier (the suite's `serverNotifier` is codeless) and
    ///         hands it to `_executor`, as on a live CTM domain. Call while `governor` owns `_ctm`
    ///         and `_executor`.
    /// @param _ctm The CTM the notifier serves.
    /// @param _executor The CTM executor that takes the notifier.
    /// @param _proxyAdmin The admin of the notifier's proxy.
    /// @return notifier The notifier, owned by `_executor`.
    function _handARealServerNotifierTo(
        ChainTypeManager _ctm,
        IUpgradeExecutorBase _executor,
        address _proxyAdmin
    ) internal returns (ServerNotifier notifier) {
        notifier = ServerNotifier(
            address(
                new TransparentUpgradeableProxy(
                    address(new ServerNotifier()),
                    _proxyAdmin,
                    abi.encodeCall(ServerNotifier.initialize, (governor))
                )
            )
        );
        Call[] memory accept = new Call[](1);
        accept[0] = Call({target: address(notifier), value: 0, data: abi.encodeCall(Ownable2Step.acceptOwnership, ())});
        vm.startPrank(governor);
        notifier.setChainTypeManager(IChainTypeManager(address(_ctm)));
        _ctm.setServerNotifier(address(notifier));
        notifier.transferOwnership(address(_executor));
        _executor.forward(accept);
        vm.stopPrank();
    }

    ////////////////////////////////////////////////////////////////////////////////////////////
    // Functions that have been migrated from the erstwhile StateTransitionManager to Bridgehub
    ////////////////////////////////////////////////////////////////////////////////////////////

    function _getAllZKChainIDs() internal view returns (uint256[] memory chainIDs) {
        chainIDs = bridgehub.getAllZKChainChainIDs();
    }

    function _getAllZKChains() internal view returns (address[] memory chainAddresses) {
        chainAddresses = bridgehub.getAllZKChains();
    }

    function _registerAlreadyDeployedZKChain(uint256 _chainId, address _zkChain) internal {
        bridgehub.registerAlreadyDeployedZKChain(_chainId, _zkChain);
    }
}
