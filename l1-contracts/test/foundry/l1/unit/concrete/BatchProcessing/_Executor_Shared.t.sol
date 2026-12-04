// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {Vm} from "forge-std/Test.sol";
import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ValidatorTimelock} from "contracts/state-transition/validators/ValidatorTimelock.sol";
import {ICTMRelease} from "contracts/upgrades/registry/objects/ICTMRelease.sol";
import {
    Utils,
    DEFAULT_L2_LOGS_TREE_ROOT_HASH,
    L2_DA_COMMITMENT_SCHEME,
    TEST_ROLLUP_DA_MANAGER_OWNER
} from "../Utils/Utils.sol";
import {
    ETH_TOKEN_ADDRESS,
    TESTNET_COMMIT_TIMESTAMP_NOT_OLDER,
    REQUIRED_L2_GAS_PRICE_PER_PUBDATA
} from "contracts/common/Config.sol";
import {DummyBaseTokenBridge} from "contracts/dev-contracts/test/DummyBaseTokenBridge.sol";
import {IAssetRouterShared} from "contracts/bridge/asset-router/IAssetRouterShared.sol";
import {DummyChainTypeManagerForValidatorTimelock as DummyCTM} from "contracts/dev-contracts/test/DummyChainTypeManagerForValidatorTimelock.sol";
import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {DiamondInit} from "contracts/state-transition/chain-deps/DiamondInit.sol";
import {DiamondProxy} from "contracts/state-transition/chain-deps/DiamondProxy.sol";
import {FeeParams, PubdataPricingMode} from "contracts/state-transition/chain-deps/ZKChainStorage.sol";
import {TestExecutor} from "contracts/dev-contracts/test/TestExecutor.sol";
import {TestCommitter} from "contracts/dev-contracts/test/TestCommitter.sol";
import {L1InteropFeeManager} from "contracts/core/interop-fee/L1InteropFeeManager.sol";
import {UtilsFacet} from "../Utils/UtilsFacet.sol";

import {GettersFacet} from "contracts/state-transition/chain-deps/facets/Getters.sol";
import {AdminFacet} from "contracts/state-transition/chain-deps/facets/Admin.sol";
import {ChainConfigFacet} from "contracts/state-transition/chain-deps/facets/ChainConfig.sol";
import {MailboxFacet} from "contracts/state-transition/chain-deps/facets/Mailbox.sol";
import {MigratorFacet} from "contracts/state-transition/chain-deps/facets/Migrator.sol";
import {IEIP7702Checker} from "contracts/state-transition/chain-interfaces/IEIP7702Checker.sol";
import {IExecutor} from "contracts/state-transition/chain-interfaces/IExecutor.sol";
import {CommitBatchInfoZKsyncOS, ICommitter} from "contracts/state-transition/chain-interfaces/ICommitter.sol";
import {IL1DAValidator, L1DAValidatorOutput} from "contracts/state-transition/chain-interfaces/IL1DAValidator.sol";
import {TOTAL_BLOBS_IN_COMMITMENT} from "contracts/state-transition/chain-interfaces/IExecutor.sol";

import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";
import {AcceptingVerifier} from "contracts/dev-contracts/test/AcceptingVerifier.sol";
import {DummyBridgehub} from "contracts/dev-contracts/test/DummyBridgehub.sol";
import {L1MessageRoot} from "contracts/core/message-root/L1MessageRoot.sol";
import {MessageRootBase} from "contracts/core/message-root/MessageRootBase.sol";
import {L1ChainAssetHandler} from "contracts/core/chain-asset-handler/L1ChainAssetHandler.sol";
import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";

import {IBridgehubBase, L2TransactionRequestDirect} from "contracts/core/bridgehub/IBridgehubBase.sol";

import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {VALIDIUM_FEATURE, ZKSYNC_OS_L1_TX_FILTERING_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";
import {UtilsCallMockerTest} from "foundry-test/l1/unit/concrete/Utils/UtilsCallMocker.t.sol";
import {PermissionlessValidator} from "contracts/state-transition/validators/PermissionlessValidator.sol";

import {TEST_PRIORITY_TX_L2_GAS_LIMIT, TEST_PRIORITY_TX_L1_GAS_PRICE} from "foundry-test/TestConstants.sol";

bytes32 constant EMPTY_PREPUBLISHED_COMMITMENT = 0x0000000000000000000000000000000000000000000000000000000000000000;
bytes constant POINT_EVALUATION_PRECOMPILE_RESULT = hex"000000000000000000000000000000000000000000000000000000000000100073eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001";

contract ExecutorTest is UtilsCallMockerTest {
    address internal owner;
    address internal validator;
    address internal randomSigner;
    address internal l1DAValidator;
    AdminFacet internal admin;
    ChainConfigFacet internal chainConfig;
    TestExecutor internal executor;
    TestCommitter internal committer;
    L1InteropFeeManager internal interopFeeManager;
    GettersFacet internal getters;
    MailboxFacet internal mailbox;
    MigratorFacet internal migrator;
    // UtilsFacet is attached to every diamond by default (see constructor) so tests can manipulate chain state.
    UtilsFacet internal utilsFacet;
    bytes32 internal newCommittedBlockBatchHash;
    bytes32 internal newCommittedBlockCommitment;
    uint256 internal currentTimestamp;
    CommitBatchInfoZKsyncOS internal newCommitBatchInfoZKsyncOS;
    IExecutor.StoredBatchInfo internal newStoredBatchInfo;
    DummyBaseTokenBridge internal sharedBridge;
    ValidatorTimelock internal validatorTimelock;
    PermissionlessValidator internal permissionlessValidator;
    address internal rollupL1DAValidator;
    L1MessageRoot internal messageRoot;
    DummyBridgehub internal dummyBridgehub;
    L1ChainAssetHandler internal chainAssetHandler;
    RollupDAManager internal rollupDAManager;
    bytes32 internal baseTokenAssetId = DataEncoding.encodeNTVAssetId(block.chainid, ETH_TOKEN_ADDRESS);

    uint256 internal l2ChainId;

    IExecutor.StoredBatchInfo internal genesisStoredBatchInfo;
    uint256[] internal proofInput;

    function getAdminSelectors() private view returns (bytes4[] memory) {
        bytes4[] memory selectors = new bytes4[](18);
        uint256 i = 0;
        selectors[i++] = admin.setPendingAdmin.selector;
        selectors[i++] = admin.acceptAdmin.selector;
        selectors[i++] = admin.setValidator.selector;
        selectors[i++] = admin.setPriorityTxMaxGasLimit.selector;
        selectors[i++] = admin.setZKsyncOSL1TxFiltering.selector;
        selectors[i++] = admin.setZKsyncOSLargeContractsEnabled.selector;
        selectors[i++] = admin.setZKsyncOSMaxTxGasLimit.selector;
        selectors[i++] = admin.setPubdataContent.selector;
        selectors[i++] = admin.changeFeeParams.selector;
        selectors[i++] = admin.setTokenMultiplier.selector;
        selectors[i++] = admin.upgradeChainFromVersion.selector;
        selectors[i++] = admin.executeUpgrade.selector;
        selectors[i++] = admin.freezeDiamond.selector;
        selectors[i++] = admin.unfreezeDiamond.selector;
        selectors[i++] = admin.setDAValidatorPair.selector;
        selectors[i++] = admin.makePermanentRollup.selector;
        selectors[i++] = admin.permanentlyAllowPriorityMode.selector;
        selectors[i++] = admin.activatePriorityMode.selector;
        return selectors;
    }

    function getChainConfigSelectors() private view returns (bytes4[] memory) {
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = chainConfig.validateChainConfigUpdate.selector;
        return selectors;
    }

    function getExecutorSelectors() private view returns (bytes4[] memory) {
        bytes4[] memory selectors = new bytes4[](6);
        uint256 i = 0;
        selectors[i++] = executor.proveBatchesSharedBridge.selector;
        selectors[i++] = executor.executeBatchesSharedBridge.selector;
        selectors[i++] = executor.revertBatchesSharedBridge.selector;
        selectors[i++] = executor.setPriorityTreeStartIndex.selector;
        selectors[i++] = executor.setPriorityTreeHistoricalRoot.selector;
        selectors[i++] = executor.appendPriorityOp.selector;
        return selectors;
    }

    function getCommitterSelectors() private view returns (bytes4[] memory) {
        bytes4[] memory selectors = new bytes4[](1);
        uint256 i = 0;
        selectors[i++] = committer.commitBatchesSharedBridge.selector;
        return selectors;
    }

    function getGettersSelectors() public view returns (bytes4[] memory) {
        bytes4[] memory selectors = new bytes4[](40);
        uint256 i = 0;
        selectors[i++] = getters.getVerifier.selector;
        selectors[i++] = getters.getZKsyncOSChainConfigHash.selector;
        selectors[i++] = getters.getPubdataContent.selector;
        selectors[i++] = getters.getDAValidatorPair.selector;
        selectors[i++] = getters.getZKsyncOSMaxTxGasLimit.selector;
        selectors[i++] = getters.getProtocolVersion.selector;
        selectors[i++] = getters.getL2SystemContractsUpgradeTxHash.selector;
        selectors[i++] = getters.getL2SystemContractsUpgradeBatchNumber.selector;
        selectors[i++] = getters.getAdmin.selector;
        selectors[i++] = getters.getPendingAdmin.selector;
        selectors[i++] = getters.getTotalBlocksCommitted.selector;
        selectors[i++] = getters.getTotalBlocksVerified.selector;
        selectors[i++] = getters.getTotalBlocksExecuted.selector;
        selectors[i++] = getters.getTotalPriorityTxs.selector;
        selectors[i++] = getters.getFirstUnprocessedPriorityTx.selector;
        selectors[i++] = getters.getPriorityQueueSize.selector;
        selectors[i++] = getters.getTotalBatchesExecuted.selector;
        selectors[i++] = getters.isValidator.selector;
        selectors[i++] = getters.l2LogsRootHash.selector;
        selectors[i++] = getters.storedBatchHash.selector;
        selectors[i++] = getters.getVerifierParams.selector;
        selectors[i++] = getters.isDiamondStorageFrozen.selector;
        selectors[i++] = getters.getPriorityTxMaxGasLimit.selector;
        selectors[i++] = getters.isZKsyncOSL1TxFilteringEnabled.selector;
        selectors[i++] = getters.isZKsyncOSLargeContractsEnabled.selector;
        selectors[i++] = getters.isEthWithdrawalFinalized.selector;
        selectors[i++] = getters.facets.selector;
        selectors[i++] = getters.facetFunctionSelectors.selector;
        selectors[i++] = getters.facetAddresses.selector;
        selectors[i++] = getters.facetAddress.selector;
        selectors[i++] = getters.isFunctionFreezable.selector;
        selectors[i++] = getters.isFacetFreezable.selector;
        selectors[i++] = getters.getTotalBatchesCommitted.selector;
        selectors[i++] = getters.getTotalBatchesVerified.selector;
        selectors[i++] = getters.storedBlockHash.selector;
        selectors[i++] = getters.isPriorityQueueActive.selector;
        selectors[i++] = getters.getChainTypeManager.selector;
        selectors[i++] = getters.getChainId.selector;
        selectors[i++] = getters.getSettlementLayer.selector;
        selectors[i++] = getters.getSemverProtocolVersion.selector;
        return selectors;
    }

    function getMailboxSelectors() private view returns (bytes4[] memory) {
        bytes4[] memory selectors = new bytes4[](2);
        uint256 i = 0;
        selectors[i++] = mailbox.bridgehubRequestL2Transaction.selector;
        selectors[i++] = mailbox.l2TransactionBaseCost.selector;
        return selectors;
    }

    function defaultFeeParams() private pure returns (FeeParams memory feeParams) {
        feeParams = FeeParams({
            pubdataPricingMode: PubdataPricingMode.Rollup,
            batchOverheadL1Gas: 1_000_000,
            maxPubdataPerBatch: 110_000,
            maxL2GasPerBatch: 80_000_000,
            priorityTxMaxPubdata: 99_000,
            minimalL2GasPrice: 250_000_000
        });
    }

    function deployValidatorTimelock(
        address bridgehubAddr,
        address _initialOwner,
        uint32 _initialExecutionDelay
    ) private returns (address) {
        ProxyAdmin proxyAdmin = new ProxyAdmin();
        ValidatorTimelock timelockImplementation = new ValidatorTimelock(bridgehubAddr);
        return
            address(
                new TransparentUpgradeableProxy(
                    address(timelockImplementation),
                    address(proxyAdmin),
                    abi.encodeCall(ValidatorTimelock.initialize, (_initialOwner, _initialExecutionDelay))
                )
            );
    }

    constructor() {
        owner = makeAddr("owner");
        validator = makeAddr("validator");
        randomSigner = makeAddr("randomSigner");
        dummyBridgehub = new DummyBridgehub();
        vm.mockCall(address(dummyBridgehub), abi.encodeWithSelector(IL1Bridgehub.L1_CHAIN_ID.selector), abi.encode(1));
        uint256[] memory allZKChainChainIDsZero = new uint256[](0);
        vm.mockCall(
            address(dummyBridgehub),
            abi.encodeWithSelector(IBridgehubBase.getAllZKChainChainIDs.selector),
            abi.encode(allZKChainChainIDsZero)
        );
        chainAssetHandler = new L1ChainAssetHandler(owner, address(dummyBridgehub));
        messageRoot = L1MessageRoot(
            address(
                new TransparentUpgradeableProxy(
                    address(new L1MessageRoot(address(dummyBridgehub), address(chainAssetHandler))),
                    address(uint160(1)),
                    abi.encodeCall(L1MessageRoot.initialize, ())
                )
            )
        );
        PermissionlessValidator permissionlessValidatorImpl = new PermissionlessValidator();
        TransparentUpgradeableProxy permissionlessValidatorProxy = new TransparentUpgradeableProxy(
            address(permissionlessValidatorImpl),
            makeAddr("permissionlessValidatorProxyAdmin"),
            abi.encodeCall(PermissionlessValidator.initialize, ())
        );
        permissionlessValidator = PermissionlessValidator(address(permissionlessValidatorProxy));

        uint256[] memory allZKChainChainIDs = new uint256[](1);
        allZKChainChainIDs[0] = 271;
        vm.mockCall(
            address(dummyBridgehub),
            abi.encodeWithSelector(IBridgehubBase.getAllZKChainChainIDs.selector),
            abi.encode(allZKChainChainIDs)
        );
        vm.mockCall(
            address(dummyBridgehub),
            abi.encodeWithSelector(IBridgehubBase.chainTypeManager.selector),
            abi.encode(makeAddr("chainTypeManager"))
        );
        dummyBridgehub.setMessageRoot(address(messageRoot));
        sharedBridge = new DummyBaseTokenBridge();
        // dummyBridgehub.setChainAssetHandler(address(chainAssetHandler));

        dummyBridgehub.setSharedBridge(address(sharedBridge));
        vm.prank(owner);
        chainAssetHandler.setAddresses();

        vm.mockCall(
            address(messageRoot),
            abi.encodeWithSelector(MessageRootBase.addChainBatchRootV32.selector, 9, 1, bytes32(0)),
            abi.encode()
        );

        l2ChainId = 9;

        rollupL1DAValidator = Utils.deployL1RollupDAValidatorBytecode();
        IEIP7702Checker eip7702Checker = IEIP7702Checker(Utils.deployEIP7702Checker());

        // Deploy and configure RollupDAManager with the DA pair
        rollupDAManager = new RollupDAManager();
        rollupDAManager.updateDAPair(rollupL1DAValidator, L2_DA_COMMITMENT_SCHEME, true);
        rollupDAManager.transferOwnership(TEST_ROLLUP_DA_MANAGER_OWNER);
        vm.prank(TEST_ROLLUP_DA_MANAGER_OWNER);
        rollupDAManager.acceptOwnership();

        admin = new AdminFacet(block.chainid, rollupDAManager);
        chainConfig = new ChainConfigFacet(rollupDAManager);
        getters = new GettersFacet();
        interopFeeManager = L1InteropFeeManager(
            address(
                new TransparentUpgradeableProxy(
                    address(new L1InteropFeeManager(IBridgehubBase(address(dummyBridgehub)))),
                    makeAddr("interopFeeManagerProxyAdmin"),
                    abi.encodeCall(L1InteropFeeManager.initialize, (owner, makeAddr("interopFeeRecipient")))
                )
            )
        );
        executor = new TestExecutor();
        committer = new TestCommitter();
        mailbox = new MailboxFacet(block.chainid, address(chainAssetHandler), eip7702Checker, false);
        migrator = new MigratorFacet(block.chainid, false);

        DummyCTM chainTypeManager = new DummyCTM(owner, address(0));
        // The CTM stub has no interop fee manager; it points at the real one above.
        vm.mockCall(
            address(chainTypeManager),
            abi.encodeWithSelector(IChainTypeManager.L1_INTEROP_FEE_MANAGER.selector),
            abi.encode(address(interopFeeManager))
        );
        vm.mockCall(
            address(chainTypeManager),
            abi.encodeWithSelector(IChainTypeManager.protocolVersionIsActive.selector),
            abi.encode(bool(true))
        );
        DiamondInit diamondInit = new DiamondInit();
        // Registry model: the verifier `DiamondInit` installs is served from the pinned release
        // (mocked below), not from a CTM version-keyed map.
        AcceptingVerifier testnetVerifier = new AcceptingVerifier();
        validatorTimelock = ValidatorTimelock(deployValidatorTimelock(address(dummyBridgehub), owner, 0));

        genesisStoredBatchInfo = IExecutor.StoredBatchInfo({
            batchNumber: 0,
            batchHash: bytes32(""),
            indexRepeatedStorageChanges: 0,
            numberOfLayer1Txs: 0,
            priorityOperationsHash: keccak256(""),
            dependencyRootsRollingHash: bytes32(0),
            l2LogsTreeRoot: DEFAULT_L2_LOGS_TREE_ROOT_HASH,
            timestamp: 0,
            commitment: bytes32("")
        });

        // Everything but (chainId, admin) is fetched from the CTM / its genesis registry /
        // the bridgehub — all mocked below; this fixture's validator timelock and genesis
        // batch hash differ from the mocker defaults, so they are overridden explicitly.
        mockDiamondInitInteropCenterCallsWithAddress(
            address(dummyBridgehub),
            address(0),
            baseTokenAssetId,
            address(chainTypeManager),
            address(permissionlessValidator)
        );
        mockCtmDerivedInitValues(
            address(chainTypeManager),
            address(dummyBridgehub),
            baseTokenAssetId,
            address(validatorTimelock),
            keccak256(abi.encode(genesisStoredBatchInfo))
        );
        mockServerNotifier(address(chainTypeManager), address(0));
        // The verifier `DiamondInit` installs comes from the release the CTM pins. Must be mocked
        // AFTER the shared mockers above, which re-install the release mock with its default.
        vm.mockCall(
            Utils.TEST_GENESIS_REGISTRY,
            abi.encodeWithSelector(ICTMRelease.verifier.selector),
            abi.encode(address(testnetVerifier))
        );

        bytes memory diamondInitData = abi.encodeCall(diamondInit.initialize, (l2ChainId, owner));

        Diamond.FacetCut[] memory facetCuts = new Diamond.FacetCut[](8);
        facetCuts[0] = Diamond.FacetCut({
            facet: address(admin),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: getAdminSelectors()
        });
        facetCuts[1] = Diamond.FacetCut({
            facet: address(executor),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: getExecutorSelectors()
        });
        facetCuts[2] = Diamond.FacetCut({
            facet: address(committer),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: getCommitterSelectors()
        });
        facetCuts[3] = Diamond.FacetCut({
            facet: address(getters),
            action: Diamond.Action.Add,
            isFreezable: false,
            selectors: getGettersSelectors()
        });
        facetCuts[4] = Diamond.FacetCut({
            facet: address(mailbox),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: getMailboxSelectors()
        });
        facetCuts[5] = Diamond.FacetCut({
            facet: address(new UtilsFacet()),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: Utils.getUtilsFacetSelectors()
        });
        facetCuts[6] = Diamond.FacetCut({
            facet: address(migrator),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: Utils.getMigratorSelectors()
        });
        facetCuts[7] = Diamond.FacetCut({
            facet: address(chainConfig),
            action: Diamond.Action.Add,
            isFreezable: false,
            selectors: getChainConfigSelectors()
        });

        Diamond.DiamondCutData memory diamondCutData = Diamond.DiamondCutData({
            facetCuts: facetCuts,
            initAddress: address(diamondInit),
            initCalldata: diamondInitData
        });

        uint256 chainId = block.chainid;
        // DiamondInit treats the proxy deployer as the CTM.
        vm.prank(address(chainTypeManager));
        DiamondProxy diamondProxy = new DiamondProxy(chainId, diamondCutData);

        executor = TestExecutor(address(diamondProxy));
        committer = TestCommitter(address(diamondProxy));
        getters = GettersFacet(address(diamondProxy));
        mailbox = MailboxFacet(address(diamondProxy));
        migrator = MigratorFacet(address(diamondProxy));
        admin = AdminFacet(address(diamondProxy));
        chainConfig = ChainConfigFacet(address(diamondProxy));
        utilsFacet = UtilsFacet(address(diamondProxy));
        chainTypeManager.setZKChain(address(diamondProxy));

        // Initiate the token multiplier to enable L1 -> L2 transactions.
        vm.prank(address(chainTypeManager));
        admin.setTokenMultiplier(1, 1);
        vm.prank(address(owner));
        admin.setDAValidatorPair(address(rollupL1DAValidator), L2_DA_COMMITMENT_SCHEME);
        // Enables the chain's gated opt-ins through a mocked `ChainRegistrationSender`, to isolate these tests from it.
        // A test of a feature check overrides the mock.
        Utils.mockChainFeature(address(dummyBridgehub), l2ChainId, VALIDIUM_FEATURE, true);
        Utils.mockChainFeature(address(dummyBridgehub), l2ChainId, ZKSYNC_OS_L1_TX_FILTERING_FEATURE, true);

        // Allow to call executor directly, without going through ValidatorTimelock
        vm.prank(address(chainTypeManager));
        admin.setValidator(address(validator), true);

        // foundry's default value is 1 for the block's timestamp, it is expected
        // that block.timestamp > COMMIT_TIMESTAMP_NOT_OLDER + 1
        vm.warp(TESTNET_COMMIT_TIMESTAMP_NOT_OLDER + 1 + 1);
        currentTimestamp = block.timestamp;

        newCommitBatchInfoZKsyncOS = CommitBatchInfoZKsyncOS({
            batchNumber: 1,
            newStateCommitment: Utils.randomBytes32("newStateCommitment"),
            numberOfLayer1Txs: 0,
            numberOfLayer2Txs: 0,
            priorityOperationsHash: keccak256(""),
            dependencyRootsRollingHash: keccak256(""),
            l2LogsTreeRoot: bytes32(""),
            daCommitmentScheme: L2_DA_COMMITMENT_SCHEME,
            daCommitment: bytes32(""),
            firstBlockTimestamp: uint64(currentTimestamp),
            firstBlockNumber: uint64(1),
            lastBlockTimestamp: uint64(currentTimestamp),
            lastBlockNumber: uint64(2),
            chainId: l2ChainId,
            operatorDAInput: "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
            slChainId: block.chainid,
            chainConfigHash: Utils.defaultChainConfigHash(l2ChainId),
            interopFeeUnits: 0
        });

        dummyBridgehub.setZKChain(address(diamondProxy));

        vm.prank(owner);
        validatorTimelock.addValidatorForChainId(l2ChainId, validator);

        vm.mockCall(
            address(sharedBridge),
            abi.encodeWithSelector(IAssetRouterShared.bridgehubDepositBaseToken.selector),
            abi.encode(true)
        );
    }

    /// @dev Isolates batch-processing tests from DA validation with an accepted all-zero blob output.
    function _mockDAForCommit(uint256 batchNumber) internal {
        bytes32[] memory blobHashes = new bytes32[](TOTAL_BLOBS_IN_COMMITMENT);
        bytes32[] memory blobCommitments = new bytes32[](TOTAL_BLOBS_IN_COMMITMENT);
        L1DAValidatorOutput memory daOutput = L1DAValidatorOutput({
            stateDiffHash: bytes32(0),
            blobsLinearHashes: blobHashes,
            blobsOpeningCommitments: blobCommitments
        });
        // Match any checkDA call for this batch regardless of DA input encoding
        vm.mockCall(
            rollupL1DAValidator,
            abi.encodeWithSelector(IL1DAValidator.checkDA.selector, l2ChainId, batchNumber),
            abi.encode(daOutput)
        );
    }

    /// @dev Commits one ZKsync OS batch through the real committer (DA mocked via
    /// {_mockDAForCommit}) and reconstructs the resulting `StoredBatchInfo`. The cryptographic
    /// fields (`batchHash`, `commitment`) are read back from the emitted `BlockCommit` event; the
    /// reconstruction is self-checking because any later prove/execute recomputes the stored hash.
    function _commitOSBatchGetStored(
        IExecutor.StoredBatchInfo memory prev,
        CommitBatchInfoZKsyncOS memory info
    ) internal returns (IExecutor.StoredBatchInfo memory stored) {
        _mockDAForCommit(info.batchNumber);

        CommitBatchInfoZKsyncOS[] memory arr = new CommitBatchInfoZKsyncOS[](1);
        arr[0] = info;
        (uint256 commitFrom, uint256 commitTo, bytes memory commitData) = Utils.encodeCommitBatchesDataZKsyncOS(
            prev,
            arr
        );
        vm.recordLogs();
        vm.prank(validator);
        committer.commitBatchesSharedBridge(address(0), commitFrom, commitTo, commitData);
        Vm.Log[] memory entries = vm.getRecordedLogs();

        bytes32 batchHash;
        bytes32 commitment;
        for (uint256 i = 0; i < entries.length; ++i) {
            if (entries[i].topics[0] == ICommitter.BlockCommit.selector) {
                batchHash = entries[i].topics[2];
                commitment = entries[i].topics[3];
                break;
            }
        }
        require(commitment != bytes32(0), "BlockCommit event not found");

        stored = IExecutor.StoredBatchInfo({
            batchNumber: info.batchNumber,
            batchHash: batchHash,
            indexRepeatedStorageChanges: 0,
            numberOfLayer1Txs: info.numberOfLayer1Txs,
            priorityOperationsHash: info.priorityOperationsHash,
            dependencyRootsRollingHash: info.dependencyRootsRollingHash,
            l2LogsTreeRoot: info.l2LogsTreeRoot,
            timestamp: 0,
            commitment: commitment
        });
    }

    /// @dev Mirrors {CommitterFacet._getBatchOutputHash}.
    function _batchOutputHash(
        CommitBatchInfoZKsyncOS memory _batch,
        bytes32 _upgradeTxHash
    ) internal pure returns (bytes32) {
        return
            keccak256(
                abi.encodePacked(
                    _batch.firstBlockTimestamp,
                    _batch.lastBlockTimestamp,
                    uint256(_batch.daCommitmentScheme),
                    _batch.daCommitment,
                    _batch.numberOfLayer1Txs,
                    _batch.numberOfLayer2Txs,
                    _batch.priorityOperationsHash,
                    _batch.l2LogsTreeRoot,
                    _upgradeTxHash,
                    _batch.dependencyRootsRollingHash,
                    _batch.slChainId,
                    _batch.interopFeeUnits
                )
            );
    }

    // add this to be excluded from coverage report
    function test() internal virtual override {}

    function _requestPriorityOp() internal returns (uint256 requestTimestamp) {
        address prioritySender = makeAddr("prioritySender");
        uint256 l2GasLimit = TEST_PRIORITY_TX_L2_GAS_LIMIT;
        uint256 baseCost = mailbox.l2TransactionBaseCost(
            TEST_PRIORITY_TX_L1_GAS_PRICE,
            l2GasLimit,
            REQUIRED_L2_GAS_PRICE_PER_PUBDATA
        );
        vm.deal(prioritySender, baseCost);
        requestTimestamp = block.timestamp;
        vm.prank(prioritySender);
        dummyBridgehub.requestL2TransactionDirect{value: baseCost}(
            L2TransactionRequestDirect({
                chainId: l2ChainId,
                mintValue: baseCost,
                l2Contract: makeAddr("l2Contract"),
                l2Value: 0,
                l2Calldata: "",
                l2GasLimit: l2GasLimit,
                l2GasPerPubdataByteLimit: REQUIRED_L2_GAS_PRICE_PER_PUBDATA,
                factoryDeps: new bytes[](0),
                refundRecipient: prioritySender
            })
        );
    }
}
