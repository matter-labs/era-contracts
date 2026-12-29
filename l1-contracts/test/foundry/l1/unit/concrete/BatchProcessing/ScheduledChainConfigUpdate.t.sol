// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {ChainConfigTest} from "./_ChainConfig_Shared.t.sol";
import {Utils, TEST_ROLLUP_DA_MANAGER_OWNER} from "../Utils/Utils.sol";
import {
    L2DACommitmentScheme,
    PubdataContent,
    ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT,
    ZKSYNC_OS_MAX_BLOCK_GAS_LIMIT
} from "contracts/common/Config.sol";
import {INTEROP_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";
import {ServerNotifier} from "contracts/governance/ServerNotifier.sol";
import {IServerNotifier} from "contracts/governance/IServerNotifier.sol";
import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {AdminFacet} from "contracts/state-transition/chain-deps/facets/Admin.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IChainConfig} from "contracts/state-transition/chain-interfaces/IChainConfig.sol";
import {IExecutor} from "contracts/state-transition/chain-interfaces/IExecutor.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";
import {MultisigCommitter} from "contracts/state-transition/validators/MultisigCommitter.sol";
import {
    L1DAValidatorAddressIsZero,
    NotSettlementLayer,
    PublishingDANotAllowed
} from "contracts/state-transition/L1StateTransitionErrors.sol";
import {
    ChainConfigHashMismatch,
    ChainConfigUpdateAlreadyScheduled,
    ChainConfigUpdateMismatch,
    DuplicateChainConfigChange,
    EmptyChainConfigUpdate,
    InvalidDAForPermanentRollup,
    InvalidL2DACommitmentScheme,
    MalformedChainConfigChange,
    NoPendingChainConfigUpdate,
    NotAZKChain,
    NotCompatibleWithPriorityMode,
    OnlyNormalMode,
    PubdataContentLockedForPermanentRollup,
    Unauthorized,
    UnsupportedChainConfigChange,
    UpgradeTimestampNotReached,
    ZKsyncOSChainConfigUpdateWithUnverifiedBatches,
    ZKsyncOSMaxTxGasLimitTooHigh,
    ZKsyncOSMaxTxGasLimitTooLow,
    ZeroUpgradeTimestamp
} from "contracts/common/L1ContractErrors.sol";

/// @notice Scheduled chain configuration updates: the admin schedules on the ServerNotifier, a validator applies
/// through the ValidatorTimelock's `UPGRADER_ROLE`. See {docs/chain-config.md#scheduled-configuration-updates}.
contract ScheduledChainConfigUpdateTest is ChainConfigTest {
    /// @dev The fields an update can change, as the tests expect them on the chain.
    // solhint-disable-next-line gas-struct-packing
    struct Config {
        address l1DAValidator;
        L2DACommitmentScheme l2DACommitmentScheme;
        PubdataContent pubdataContent;
        uint64 maxTxGasLimit;
        bool l1TxFilteringEnabled;
        bool largeContractsEnabled;
    }

    uint256 internal constant DELAY = 1 hours;

    ServerNotifier internal serverNotifier;
    address internal serverNotifierProxyAdmin;
    uint256 internal chainId;

    function setUp() public override {
        super.setUp();
        chainId = getters.getChainId();
        serverNotifierProxyAdmin = makeAddr("serverNotifierProxyAdmin");
        address serverNotifierOwner = makeAddr("serverNotifierOwner");
        serverNotifier = ServerNotifier(
            address(
                new TransparentUpgradeableProxy(
                    address(new ServerNotifier()),
                    serverNotifierProxyAdmin,
                    abi.encodeCall(ServerNotifier.initialize, (serverNotifierOwner))
                )
            )
        );
        address chainTypeManager = getters.getChainTypeManager();
        vm.prank(serverNotifierOwner);
        serverNotifier.setChainTypeManager(IChainTypeManager(chainTypeManager));
        // The CTM stub has no server notifier; it points at the real one above.
        mockServerNotifier(chainTypeManager, address(serverNotifier));
        assertEq(IChainTypeManager(chainTypeManager).getChainAdmin(chainId), getters.getAdmin());
        assertEq(IChainTypeManager(chainTypeManager).getZKChain(chainId), address(chainConfig));
    }

    /*//////////////////////////////////////////////////////////////
                                SCHEDULE
    //////////////////////////////////////////////////////////////*/

    function test_scheduleStoresTheUpdate() public {
        bytes32 configHash = _currentChainConfigHash();
        bytes[] memory update = _changingUpdate();

        _schedule(update, block.timestamp + DELAY);

        _assertPending(update, block.timestamp + DELAY);
        assertEq(_currentChainConfigHash(), configHash);
    }

    function testFuzz_nonAdminCannotSchedule(address _caller) public {
        vm.assume(_caller != getters.getAdmin());
        vm.assume(_caller != serverNotifierProxyAdmin);
        bytes[] memory update = _changingUpdate();

        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, _caller));
        serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);

        _assertNoPending();
    }

    function test_validatorCannotSchedule() public {
        bytes[] memory update = _changingUpdate();
        address[2] memory validators = [validator, address(validatorTimelock)];
        for (uint256 i = 0; i < validators.length; ++i) {
            vm.prank(validators[i]);
            vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, validators[i]));
            serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);
        }

        _assertNoPending();
    }

    function test_RevertWhen_scheduleWithZeroTimestamp() public {
        bytes[] memory update = _changingUpdate();

        vm.prank(getters.getAdmin());
        vm.expectRevert(ZeroUpgradeTimestamp.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, update, 0);
    }

    function test_RevertWhen_scheduleAnEmptyUpdate() public {
        vm.prank(getters.getAdmin());
        vm.expectRevert(EmptyChainConfigUpdate.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, new bytes[](0), block.timestamp + DELAY);

        _assertNoPending();
    }

    function testFuzz_RevertWhen_scheduleAnUnsupportedChange(bytes4 _selector, bytes memory _value) public {
        vm.assume(_selector != IAdmin.setDAValidatorPair.selector);
        vm.assume(_selector != IAdmin.setPubdataContent.selector);
        vm.assume(_selector != IAdmin.setZKsyncOSMaxTxGasLimit.selector);
        vm.assume(_selector != IAdmin.setZKsyncOSL1TxFiltering.selector);
        vm.assume(_selector != IAdmin.setZKsyncOSLargeContractsEnabled.selector);
        bytes[] memory update = _list(_maxTxGasLimitChange(2 * ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT));
        update = _append(update, abi.encodePacked(_selector, _value));

        vm.prank(getters.getAdmin());
        vm.expectRevert(abi.encodeWithSelector(UnsupportedChainConfigChange.selector, _selector));
        serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);

        _assertNoPending();
    }

    /// @dev Another AdminFacet setter is not a change a scheduled update may list.
    function test_RevertWhen_scheduleAnotherAdminSetter() public {
        bytes memory change = abi.encodeCall(IAdmin.setTokenMultiplier, (1, 1));

        vm.prank(getters.getAdmin());
        vm.expectRevert(
            abi.encodeWithSelector(UnsupportedChainConfigChange.selector, IAdmin.setTokenMultiplier.selector)
        );
        serverNotifier.scheduleChainConfigUpdate(chainId, _list(change), block.timestamp + DELAY);
    }

    /// @dev A change shorter than a selector reads as one padded with zeros.
    function test_RevertWhen_scheduleAnEmptyChange() public {
        vm.prank(getters.getAdmin());
        vm.expectRevert(abi.encodeWithSelector(UnsupportedChainConfigChange.selector, bytes4(0)));
        serverNotifier.scheduleChainConfigUpdate(chainId, _list(""), block.timestamp + DELAY);
    }

    /// @dev Listing a field twice is ambiguous even with the same value.
    function test_RevertWhen_scheduleAFieldTwice() public {
        bytes[] memory changes = _everyFieldChanges(_currentConfig());
        for (uint256 i = 0; i < changes.length; ++i) {
            vm.prank(getters.getAdmin());
            vm.expectRevert(abi.encodeWithSelector(DuplicateChainConfigChange.selector, bytes4(changes[i])));
            serverNotifier.scheduleChainConfigUpdate(chainId, _append(changes, changes[i]), block.timestamp + DELAY);
        }

        _assertNoPending();
    }

    /// @dev A value its setter's type cannot hold fails ABI decoding, which reverts without data.
    function test_RevertWhen_scheduleAMalformedChange() public {
        bytes[6] memory malformed = [
            abi.encodeWithSelector(
                IAdmin.setDAValidatorPair.selector,
                uint256(type(uint160).max) + 1,
                L2DACommitmentScheme.BLOBS_ZKSYNC_OS
            ),
            abi.encodeWithSelector(
                IAdmin.setDAValidatorPair.selector,
                makeAddr("l1DAValidator"),
                uint256(type(uint8).max)
            ),
            abi.encodeWithSelector(IAdmin.setPubdataContent.selector, uint256(type(uint8).max)),
            abi.encodeWithSelector(IAdmin.setZKsyncOSMaxTxGasLimit.selector, uint256(type(uint64).max) + 1),
            abi.encodeWithSelector(IAdmin.setZKsyncOSL1TxFiltering.selector, uint256(2)),
            abi.encodeWithSelector(IAdmin.setZKsyncOSLargeContractsEnabled.selector, uint256(2))
        ];
        for (uint256 i = 0; i < malformed.length; ++i) {
            vm.prank(getters.getAdmin());
            vm.expectRevert(bytes(""));
            serverNotifier.scheduleChainConfigUpdate(chainId, _list(malformed[i]), block.timestamp + DELAY);
        }

        _assertNoPending();
    }

    /// @dev A change is exactly its setter's calldata: no argument may be missing and nothing may follow them.
    function test_RevertWhen_scheduleAChangeOfAnotherLength() public {
        bytes[] memory changes = _everyFieldChanges(_currentConfig());
        for (uint256 i = 0; i < changes.length; ++i) {
            bytes4 selector = bytes4(changes[i]);
            bytes[3] memory resized = [
                abi.encodePacked(selector),
                abi.encodePacked(changes[i], bytes1(0)),
                abi.encodePacked(changes[i], bytes32(0))
            ];
            for (uint256 j = 0; j < resized.length; ++j) {
                vm.prank(getters.getAdmin());
                vm.expectRevert(abi.encodeWithSelector(MalformedChainConfigChange.selector, selector));
                serverNotifier.scheduleChainConfigUpdate(chainId, _list(resized[j]), block.timestamp + DELAY);
            }
        }

        _assertNoPending();
    }

    /// @dev Before and after the scheduled update is due, another one takes a cancel first.
    function testFuzz_RevertWhen_scheduleWhileAnUpdateIsScheduled(uint256 _elapsed) public {
        _elapsed = bound(_elapsed, 0, 2 * DELAY);
        uint256 timestamp = block.timestamp + DELAY;
        bytes[] memory update = _changingUpdate();
        _schedule(update, timestamp);
        bytes[] memory replacement = _list(_largeContractsChange(true));

        vm.warp(block.timestamp + _elapsed);
        vm.prank(getters.getAdmin());
        vm.expectRevert(abi.encodeWithSelector(ChainConfigUpdateAlreadyScheduled.selector, timestamp));
        serverNotifier.scheduleChainConfigUpdate(chainId, replacement, block.timestamp + DELAY);
        _assertPending(update, timestamp);

        _cancel();
        _schedule(replacement, block.timestamp + DELAY);
        _assertPending(replacement, block.timestamp + DELAY);
    }

    function testFuzz_RevertWhen_scheduleMaxTxGasLimitTooLow(uint64 _maxTxGasLimit) public {
        _maxTxGasLimit = uint64(bound(_maxTxGasLimit, 0, ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT - 1));

        vm.prank(getters.getAdmin());
        vm.expectRevert(ZKsyncOSMaxTxGasLimitTooLow.selector);
        serverNotifier.scheduleChainConfigUpdate(
            chainId,
            _list(_maxTxGasLimitChange(_maxTxGasLimit)),
            block.timestamp + DELAY
        );
    }

    function testFuzz_RevertWhen_scheduleMaxTxGasLimitTooHigh(uint64 _maxTxGasLimit) public {
        _maxTxGasLimit = uint64(bound(_maxTxGasLimit, uint256(ZKSYNC_OS_MAX_BLOCK_GAS_LIMIT) + 1, type(uint64).max));

        vm.prank(getters.getAdmin());
        vm.expectRevert(ZKsyncOSMaxTxGasLimitTooHigh.selector);
        serverNotifier.scheduleChainConfigUpdate(
            chainId,
            _list(_maxTxGasLimitChange(_maxTxGasLimit)),
            block.timestamp + DELAY
        );
    }

    function test_RevertWhen_scheduleZeroL1DAValidator() public {
        bytes[] memory update = _list(_daPairChange(address(0), L2DACommitmentScheme.BLOBS_ZKSYNC_OS));

        vm.prank(getters.getAdmin());
        vm.expectRevert(L1DAValidatorAddressIsZero.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);
    }

    function test_RevertWhen_scheduleNoDACommitmentScheme() public {
        bytes[] memory update = _list(_daPairChange(makeAddr("l1DAValidator"), L2DACommitmentScheme.NONE));

        vm.prank(getters.getAdmin());
        vm.expectRevert(abi.encodeWithSelector(InvalidL2DACommitmentScheme.selector, L2DACommitmentScheme.NONE));
        serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);
    }

    function test_scheduleAndApplyDefaults() public {
        vm.startPrank(getters.getAdmin());
        admin.setPubdataContent(PubdataContent.LOGS_ONLY);
        admin.setZKsyncOSL1TxFiltering(true);
        vm.stopPrank();

        bytes[] memory update = _list(_pubdataContentChange(PubdataContent.FULL_PUBDATA));
        update = _append(update, _filteringChange(false));
        uint256 timestamp = block.timestamp + DELAY;
        _schedule(update, timestamp);
        vm.warp(timestamp);
        _applyThroughTimelock(update);

        assertEq(uint8(getters.getPubdataContent()), uint8(PubdataContent.FULL_PUBDATA));
        assertFalse(getters.isZKsyncOSL1TxFilteringEnabled());
    }

    function test_RevertWhen_scheduleFilteringWithPriorityModeAllowed() public {
        _requestPriorityOp();
        _allowPriorityMode();

        vm.prank(getters.getAdmin());
        vm.expectRevert(NotCompatibleWithPriorityMode.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, _list(_filteringChange(true)), block.timestamp + DELAY);
    }

    /// @notice Regression test for L-02 of the OpenZeppelin v36 audit, through a scheduled update.
    function test_RevertWhen_scheduleDisablingLargeContractsWithPriorityModeAllowed() public {
        vm.prank(getters.getAdmin());
        admin.setZKsyncOSLargeContractsEnabled(true);
        _requestPriorityOp();
        _allowPriorityMode();

        vm.prank(getters.getAdmin());
        vm.expectRevert(NotCompatibleWithPriorityMode.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, _list(_largeContractsChange(false)), block.timestamp + DELAY);

        _assertNoPending();
    }

    /// @notice An update scheduled before Priority Mode was allowed is checked again when it is applied.
    function test_RevertWhen_applyDisablingLargeContractsAfterPriorityModeAllowed() public {
        vm.prank(getters.getAdmin());
        admin.setZKsyncOSLargeContractsEnabled(true);
        _requestPriorityOp();
        uint256 timestamp = block.timestamp + DELAY;
        bytes[] memory update = _list(_largeContractsChange(false));
        _schedule(update, timestamp);
        _allowPriorityMode();

        vm.warp(timestamp);
        vm.expectRevert(NotCompatibleWithPriorityMode.selector);
        _applyThroughTimelock(update);

        assertTrue(getters.isZKsyncOSLargeContractsEnabled());
        _assertPending(update, timestamp);
    }

    /// @dev As with `setPubdataContent`, a permanent rollup cannot list its pubdata content, even unchanged.
    function test_RevertWhen_schedulePubdataContentForPermanentRollup() public {
        _makePermanentRollup();
        PubdataContent[2] memory contents = [PubdataContent.LOGS_ONLY, PubdataContent.FULL_PUBDATA];
        for (uint256 i = 0; i < contents.length; ++i) {
            vm.prank(getters.getAdmin());
            vm.expectRevert(PubdataContentLockedForPermanentRollup.selector);
            serverNotifier.scheduleChainConfigUpdate(
                chainId,
                _list(_pubdataContentChange(contents[i])),
                block.timestamp + DELAY
            );
        }
    }

    function test_RevertWhen_scheduleDisallowedDAPairForPermanentRollup() public {
        _makePermanentRollup();
        bytes[] memory update = _list(
            _daPairChange(makeAddr("disallowedL1DAValidator"), L2DACommitmentScheme.BLOBS_ZKSYNC_OS)
        );

        vm.prank(getters.getAdmin());
        vm.expectRevert(InvalidDAForPermanentRollup.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);
    }

    function test_scheduleAllowedDAPairForPermanentRollup() public {
        _makePermanentRollup();
        address l1DAValidator = makeAddr("allowedL1DAValidator");
        vm.prank(TEST_ROLLUP_DA_MANAGER_OWNER);
        rollupDAManager.updateDAPair(l1DAValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS, true);
        bytes[] memory update = _list(_daPairChange(l1DAValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS));

        _schedule(update, block.timestamp + DELAY);
        _assertPending(update, block.timestamp + DELAY);
    }

    function test_RevertWhen_scheduleNonPublishingDAPairWithInteropEnabled() public {
        dummyBridgehub.setChainFeatureEnabled(chainId, INTEROP_FEATURE, true);
        bytes[] memory update = _list(
            _daPairChange(makeAddr("validiumL1DAValidator"), L2DACommitmentScheme.EMPTY_NO_DA)
        );

        vm.prank(getters.getAdmin());
        vm.expectRevert(PublishingDANotAllowed.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);
        _assertNoPending();
    }

    /// @dev Scheduling checks a DA pair against the RollupDAManager of the AdminFacet the chain runs, which
    /// `setDAValidatorPair` checks it against when the update is applied.
    function test_scheduleChecksADAPairAgainstTheAdminFacetsRollupDAManager() public {
        _makePermanentRollup();
        address l1DAValidator = makeAddr("pairOfAnotherRollupDAManager");
        RollupDAManager otherRollupDAManager = new RollupDAManager();
        otherRollupDAManager.updateDAPair(l1DAValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS, true);
        bytes[] memory update = _list(_daPairChange(l1DAValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS));

        vm.prank(getters.getAdmin());
        vm.expectRevert(InvalidDAForPermanentRollup.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);

        _replaceAdminFacet(new AdminFacet(block.chainid, otherRollupDAManager), getAdminSelectors());
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);
        _applyThroughTimelock(update);

        (address installedL1DAValidator, ) = getters.getDAValidatorPair();
        assertEq(installedL1DAValidator, l1DAValidator);
    }

    /// @dev A cut routing only `getRollupDAManager()` to an AdminFacet over another RollupDAManager: the update
    /// scheduled against that manager still applies, as `setDAValidatorPair` reads the same one.
    function test_applyADAPairScheduledAfterAGetterOnlyCut() public {
        _makePermanentRollup();
        address l1DAValidator = makeAddr("pairOfAnotherRollupDAManager");
        RollupDAManager otherRollupDAManager = new RollupDAManager();
        otherRollupDAManager.updateDAPair(l1DAValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS, true);
        bytes[] memory update = _list(_daPairChange(l1DAValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS));
        bytes4[] memory getterSelector = new bytes4[](1);
        getterSelector[0] = IAdmin.getRollupDAManager.selector;

        _replaceAdminFacet(new AdminFacet(block.chainid, otherRollupDAManager), getterSelector);
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);
        _applyThroughTimelock(update);

        (address installedL1DAValidator, ) = getters.getDAValidatorPair();
        assertEq(installedL1DAValidator, l1DAValidator);
    }

    /// @dev Only the fields an update lists are checked: a permanent rollup whose DA pair the RollupDAManager
    /// has since disallowed can still schedule and apply an update that does not list the pair.
    function test_updateNotListingADisallowedDAPairOfAPermanentRollup() public {
        _makePermanentRollup();
        (address l1DAValidator, L2DACommitmentScheme l2DACommitmentScheme) = getters.getDAValidatorPair();
        vm.prank(TEST_ROLLUP_DA_MANAGER_OWNER);
        rollupDAManager.updateDAPair(l1DAValidator, l2DACommitmentScheme, false);
        Config memory expected = _currentConfig();
        expected.maxTxGasLimit = 2 * ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT;
        bytes[] memory update = _list(_maxTxGasLimitChange(expected.maxTxGasLimit));

        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);
        _applyThroughTimelock(update);

        _assertConfig(expected);
    }

    function test_scheduleWithUnverifiedBatches() public {
        _commitFirstBatch();

        _schedule(_changingUpdate(), block.timestamp + DELAY);

        _assertPending(_changingUpdate(), block.timestamp + DELAY);
        assertEq(getters.getTotalBatchesCommitted(), 1);
        assertEq(getters.getTotalBatchesVerified(), 0);
    }

    /// @dev See {docs/system/contracts/chain_management/stage1.md#chain-configuration-in-priority-mode}.
    function test_RevertWhen_scheduleInPriorityMode() public {
        utilsFacet.util_setPriorityModeActivated(true);
        bytes[] memory update = _changingUpdate();

        vm.prank(getters.getAdmin());
        vm.expectRevert(OnlyNormalMode.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);

        _assertNoPending();
    }

    /*//////////////////////////////////////////////////////////////
                                CANCEL
    //////////////////////////////////////////////////////////////*/

    function test_cancelClearsTheUpdate() public {
        bytes32 configHash = _currentChainConfigHash();
        _schedule(_changingUpdate(), block.timestamp + DELAY);

        _cancel();

        _assertNoPending();
        assertEq(_currentChainConfigHash(), configHash);
    }

    function test_cancelADueUpdate() public {
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        _cancel();
        _assertNoPending();

        vm.prank(validator);
        vm.expectRevert(NoPendingChainConfigUpdate.selector);
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));
    }

    function test_RevertWhen_cancelWithNoPendingUpdate() public {
        vm.prank(getters.getAdmin());
        vm.expectRevert(NoPendingChainConfigUpdate.selector);
        serverNotifier.cancelChainConfigUpdate(chainId);
    }

    function testFuzz_nonAdminCannotCancel(address _caller) public {
        vm.assume(_caller != getters.getAdmin());
        vm.assume(_caller != serverNotifierProxyAdmin);
        _schedule(_changingUpdate(), block.timestamp + DELAY);

        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, _caller));
        serverNotifier.cancelChainConfigUpdate(chainId);

        _assertPending(_changingUpdate(), block.timestamp + DELAY);
    }

    /// @dev Validating these changes does not check the settlement layer, so only the modifier refuses them.
    function test_RevertWhen_scheduleNotOnSettlementLayer() public {
        utilsFacet.util_setSettlementLayer(makeAddr("settlementLayer"));
        bytes[] memory update = _changingUpdate();

        vm.prank(getters.getAdmin());
        vm.expectRevert(NotSettlementLayer.selector);
        serverNotifier.scheduleChainConfigUpdate(chainId, update, block.timestamp + DELAY);

        _assertNoPending();
    }

    /*//////////////////////////////////////////////////////////////
                                APPLY
    //////////////////////////////////////////////////////////////*/

    /// @dev The node flow: once the update is due, a batch under the new configuration only commits after
    /// the update is applied.
    function test_applyThroughValidatorTimelock() public {
        IExecutor.StoredBatchInfo memory firstBatch = _proveFirstBatch();
        bytes32 oldConfigHash = _currentChainConfigHash();
        Config memory oldConfig = _currentConfig();
        Config memory newConfig = _changingConfig();
        bytes32 newConfigHash = _chainConfigHash(newConfig);
        bytes[] memory update = _changingUpdate();
        uint256 timestamp = block.timestamp + DELAY;
        _schedule(update, timestamp);

        vm.warp(timestamp);
        newCommitBatchInfoZKsyncOS.batchNumber = 2;
        newCommitBatchInfoZKsyncOS.firstBlockTimestamp = uint64(block.timestamp);
        newCommitBatchInfoZKsyncOS.lastBlockTimestamp = uint64(block.timestamp);
        newCommitBatchInfoZKsyncOS.chainConfigHash = newConfigHash;
        vm.expectRevert(abi.encodeWithSelector(ChainConfigHashMismatch.selector, oldConfigHash, newConfigHash));
        this.commitOSBatchExternal(firstBatch);

        _expectHashedFieldEvents(oldConfig, newConfig);
        vm.expectEmit(true, true, true, true, address(serverNotifier));
        emit IServerNotifier.ChainConfigUpdateApplied(chainId, update);
        _applyThroughTimelock(update);

        _assertConfig(newConfig);
        _assertNoPending();
        assertEq(_currentChainConfigHash(), newConfigHash);

        _commitOSBatchGetStored(firstBatch, newCommitBatchInfoZKsyncOS);
        assertEq(getters.getTotalBatchesCommitted(), 2);
    }

    function testFuzz_applyThroughValidatorTimelock(
        uint64 _maxTxGasLimit,
        bool _logsOnly,
        bool _filteringEnabled,
        bool _largeContractsEnabled,
        uint256 _delay
    ) public {
        _delay = bound(_delay, 0, 365 days);
        Config memory oldConfig = _currentConfig();
        Config memory newConfig = _currentConfig();
        newConfig.maxTxGasLimit = uint64(
            bound(_maxTxGasLimit, ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT, ZKSYNC_OS_MAX_BLOCK_GAS_LIMIT)
        );
        newConfig.pubdataContent = _logsOnly ? PubdataContent.LOGS_ONLY : PubdataContent.FULL_PUBDATA;
        newConfig.l1TxFilteringEnabled = _filteringEnabled;
        newConfig.largeContractsEnabled = _largeContractsEnabled;
        bytes[] memory update = _hashedFieldChanges(newConfig);
        _schedule(update, block.timestamp + _delay);

        vm.warp(block.timestamp + _delay);
        _expectHashedFieldEvents(oldConfig, newConfig);
        vm.expectEmit(true, true, true, true, address(serverNotifier));
        emit IServerNotifier.ChainConfigUpdateApplied(chainId, update);
        _applyThroughTimelock(update);

        _assertConfig(newConfig);
        _assertNoPending();
        assertEq(_currentChainConfigHash(), _chainConfigHash(newConfig));
    }

    /// @dev The chain type manager's timelock is a MultisigCommitter, which inherits the apply from the
    /// ValidatorTimelock.
    function test_applyThroughMultisigCommitter() public {
        MultisigCommitter multisigCommitter = MultisigCommitter(
            address(
                new TransparentUpgradeableProxy(
                    address(new MultisigCommitter(address(dummyBridgehub))),
                    makeAddr("multisigCommitterProxyAdmin"),
                    abi.encodeCall(MultisigCommitter.initializeV2, (owner, 0))
                )
            )
        );
        vm.prank(owner);
        multisigCommitter.addValidatorForChainId(chainId, validator);
        // The chain type manager is a stub; point its timelock at the MultisigCommitter.
        vm.mockCall(
            getters.getChainTypeManager(),
            abi.encodeWithSelector(IChainTypeManager.validatorTimelockPostV29.selector),
            abi.encode(address(multisigCommitter))
        );
        Config memory oldConfig = _currentConfig();
        Config memory newConfig = _changingConfig();
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        _expectHashedFieldEvents(oldConfig, newConfig);
        vm.expectEmit(true, true, true, true, address(serverNotifier));
        emit IServerNotifier.ChainConfigUpdateApplied(chainId, update);
        vm.prank(validator);
        multisigCommitter.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertConfig(newConfig);
        _assertNoPending();
    }

    /// @dev The setters run in the order the update lists them.
    function test_applyAnUpdateListingEveryFieldInReverseOrder() public {
        _proveFirstBatch();
        Config memory oldConfig = _currentConfig();
        Config memory newConfig = _changingConfig();
        newConfig.l1DAValidator = makeAddr("newL1DAValidator");
        newConfig.l2DACommitmentScheme = L2DACommitmentScheme.BLOBS_ZKSYNC_OS;
        bytes[] memory hashedFieldChanges = _hashedFieldChanges(newConfig);
        bytes[] memory update = _list(_largeContractsChange(newConfig.largeContractsEnabled));
        update = _append(update, hashedFieldChanges[2]);
        update = _append(update, hashedFieldChanges[1]);
        update = _append(update, hashedFieldChanges[0]);
        update = _append(update, _daPairChange(newConfig.l1DAValidator, newConfig.l2DACommitmentScheme));
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewZKsyncOSLargeContracts(oldConfig.largeContractsEnabled, newConfig.largeContractsEnabled);
        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewZKsyncOSL1TxFiltering(oldConfig.l1TxFilteringEnabled, newConfig.l1TxFilteringEnabled);
        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewZKsyncOSMaxTxGasLimit(oldConfig.maxTxGasLimit, newConfig.maxTxGasLimit);
        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewPubdataContent(oldConfig.pubdataContent, newConfig.pubdataContent);
        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewL1DAValidator(oldConfig.l1DAValidator, newConfig.l1DAValidator);
        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewL2DACommitmentScheme(oldConfig.l2DACommitmentScheme, newConfig.l2DACommitmentScheme);
        vm.expectEmit(true, true, true, true, address(serverNotifier));
        emit IServerNotifier.ChainConfigUpdateApplied(chainId, update);
        _applyThroughTimelock(update);

        _assertConfig(newConfig);
        _assertNoPending();
    }

    /// @dev A timestamp in the past makes the update due at once.
    function test_applyAnUpdateScheduledInThePast() public {
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp - 1);

        _applyThroughTimelock(update);

        _assertConfig(_changingConfig());
        _assertNoPending();
    }

    function test_adminCanApply() public {
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.prank(getters.getAdmin());
        serverNotifier.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertConfig(_changingConfig());
        _assertNoPending();
    }

    function testFuzz_RevertWhen_applyByUnauthorizedCaller(address _caller) public {
        vm.assume(_caller != getters.getAdmin());
        vm.assume(_caller != address(validatorTimelock));
        vm.assume(_caller != serverNotifierProxyAdmin);
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, _caller));
        serverNotifier.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertPending(update, block.timestamp);
    }

    function test_RevertWhen_applyByTheChainTypeManager() public {
        address chainTypeManager = getters.getChainTypeManager();
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.prank(chainTypeManager);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, chainTypeManager));
        serverNotifier.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertPending(update, block.timestamp);
    }

    /// @dev A validator whitelisted on the chain itself cannot apply without the ValidatorTimelock's
    /// `UPGRADER_ROLE`, and one holding it still has to go through the timelock.
    function test_RevertWhen_applyByValidatorWhitelistedOnTheChain() public {
        address directValidator = makeAddr("directValidator");
        vm.prank(getters.getChainTypeManager());
        admin.setValidator(directValidator, true);
        assertTrue(getters.isValidator(directValidator));
        assertFalse(
            validatorTimelock.hasRole(address(chainConfig), validatorTimelock.UPGRADER_ROLE(), directValidator)
        );
        assertTrue(getters.isValidator(validator));
        assertTrue(validatorTimelock.hasRole(address(chainConfig), validatorTimelock.UPGRADER_ROLE(), validator));
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        address[2] memory validators = [directValidator, validator];
        for (uint256 i = 0; i < validators.length; ++i) {
            vm.prank(validators[i]);
            vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, validators[i]));
            serverNotifier.applyChainConfigUpdate(address(chainConfig), _changesHash(update));
        }

        _assertPending(update, block.timestamp);
    }

    /// @dev The ServerNotifier accepts the ValidatorTimelock the chain type manager currently designates.
    function test_RevertWhen_applyThroughATimelockTheChainTypeManagerReplaced() public {
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);
        vm.mockCall(
            getters.getChainTypeManager(),
            abi.encodeWithSelector(IChainTypeManager.validatorTimelockPostV29.selector),
            abi.encode(makeAddr("newValidatorTimelock"))
        );

        vm.prank(validator);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, address(validatorTimelock)));
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertPending(update, block.timestamp);
    }

    function test_RevertWhen_applyWithNoPendingUpdate() public {
        bytes[] memory update = _changingUpdate();

        vm.prank(validator);
        vm.expectRevert(NoPendingChainConfigUpdate.selector);
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));
    }

    /// @dev The admin cancelled the update the applier read and scheduled another, which stays scheduled.
    function test_RevertWhen_applyExpectingAnotherUpdate() public {
        bytes[] memory expected = _changingUpdate();
        _schedule(expected, block.timestamp + DELAY);
        bytes[] memory replacement = _list(_largeContractsChange(true));
        _cancel();
        _schedule(replacement, block.timestamp + DELAY);
        Config memory oldConfig = _currentConfig();
        vm.warp(block.timestamp + DELAY);

        vm.prank(validator);
        vm.expectRevert(
            abi.encodeWithSelector(
                ChainConfigUpdateMismatch.selector,
                _changesHash(expected),
                _changesHash(replacement)
            )
        );
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(expected));

        _assertConfig(oldConfig);
        _assertPending(replacement, block.timestamp);
    }

    /// @dev The same changes listed in another order are another update.
    function test_RevertWhen_applyExpectingTheChangesInAnotherOrder() public {
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);
        bytes[] memory reordered = _list(update[1]);
        reordered = _append(reordered, update[0]);
        reordered = _append(reordered, update[2]);
        reordered = _append(reordered, update[3]);

        vm.prank(validator);
        vm.expectRevert(
            abi.encodeWithSelector(ChainConfigUpdateMismatch.selector, _changesHash(reordered), _changesHash(update))
        );
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(reordered));

        _assertPending(update, block.timestamp);
    }

    function testFuzz_RevertWhen_applyExpectingAnotherHash(bytes32 _expectedChangesHash) public {
        bytes[] memory update = _changingUpdate();
        vm.assume(_expectedChangesHash != _changesHash(update));
        _schedule(update, block.timestamp + DELAY);
        Config memory oldConfig = _currentConfig();
        vm.warp(block.timestamp + DELAY);

        vm.prank(validator);
        vm.expectRevert(
            abi.encodeWithSelector(ChainConfigUpdateMismatch.selector, _expectedChangesHash, _changesHash(update))
        );
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _expectedChangesHash);

        _assertConfig(oldConfig);
        _assertPending(update, block.timestamp);
    }

    /// @dev A contract the chain type manager does not register under the chain ID it reports cannot take that
    /// chain's update: the other chain is a mock claiming this chain's ID.
    function test_RevertWhen_applyToAnotherAddressReportingTheChainId() public {
        address otherChain = makeAddr("otherChain");
        // Code at the address lets the call pass Solidity's extcodesize check and reach the mock.
        vm.etch(otherChain, hex"00");
        vm.mockCall(otherChain, abi.encodeCall(IGetters.getChainId, ()), abi.encode(chainId));
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.prank(address(validatorTimelock));
        vm.expectRevert(abi.encodeWithSelector(NotAZKChain.selector, otherChain));
        serverNotifier.applyChainConfigUpdate(otherChain, _changesHash(update));

        _assertPending(update, block.timestamp);
    }

    /// @dev The setters an update may list take the chain admin and the ServerNotifier, which applies the update.
    function testFuzz_RevertWhen_setByNeitherAdminNorServerNotifier(address _caller) public {
        vm.assume(_caller != getters.getAdmin());
        vm.assume(_caller != address(serverNotifier));
        Config memory oldConfig = _currentConfig();
        bytes[] memory changes = _everyFieldChanges(_changingConfig());
        for (uint256 i = 0; i < changes.length; ++i) {
            vm.prank(_caller);
            (bool success, bytes memory returnData) = address(chainConfig).call(changes[i]);
            assertFalse(success);
            assertEq(returnData, abi.encodeWithSelector(Unauthorized.selector, _caller));
        }

        _assertConfig(oldConfig);
    }

    /// @dev Schedules for an ID the CTM maps to another chain and admin, so the notifier must check the admin,
    /// validate on the chain and store the update under the ID it is given. The other chain is a mock: only
    /// that its `validateChainConfigUpdate` is called matters here.
    function test_scheduleForAnotherChainId() public {
        uint256 otherChainId = chainId + 1;
        address otherChain = makeAddr("otherChain");
        address otherAdmin = makeAddr("otherAdmin");
        address admin = getters.getAdmin();
        address chainTypeManager = getters.getChainTypeManager();
        vm.mockCall(
            chainTypeManager,
            abi.encodeCall(IChainTypeManager.getZKChain, (otherChainId)),
            abi.encode(otherChain)
        );
        vm.mockCall(
            chainTypeManager,
            abi.encodeCall(IChainTypeManager.getChainAdmin, (otherChainId)),
            abi.encode(otherAdmin)
        );
        // Code at the address lets the call pass Solidity's extcodesize check and reach the mock.
        vm.etch(otherChain, hex"00");
        vm.mockCall(otherChain, abi.encodeWithSelector(IChainConfig.validateChainConfigUpdate.selector), "");
        bytes[] memory update = _changingUpdate();
        uint256 timestamp = block.timestamp + DELAY;

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, admin));
        serverNotifier.scheduleChainConfigUpdate(otherChainId, update, timestamp);

        vm.expectCall(otherChain, abi.encodeCall(IChainConfig.validateChainConfigUpdate, (update)));
        vm.expectEmit(true, true, true, true, address(serverNotifier));
        emit IServerNotifier.ChainConfigUpdateScheduled(otherChainId, update, timestamp);
        vm.prank(otherAdmin);
        serverNotifier.scheduleChainConfigUpdate(otherChainId, update, timestamp);

        (bytes[] memory pendingChanges, uint256 pendingTimestamp) = serverNotifier.chainConfigUpdates(otherChainId);
        assertEq(pendingChanges, update);
        assertEq(pendingTimestamp, timestamp);
        _assertNoPending();
    }

    function testFuzz_RevertWhen_applyBeforeTheTimestamp(uint256 _delay, uint256 _elapsed) public {
        _delay = bound(_delay, 1, 365 days);
        _elapsed = bound(_elapsed, 0, _delay - 1);
        bytes[] memory update = _changingUpdate();
        uint256 timestamp = block.timestamp + _delay;
        _schedule(update, timestamp);

        vm.warp(block.timestamp + _elapsed);
        vm.prank(validator);
        vm.expectRevert(abi.encodeWithSelector(UpgradeTimestampNotReached.selector, timestamp, block.timestamp));
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertPending(update, timestamp);
    }

    /// @dev Only the update scheduled after the cancel takes effect, none of the cancelled update's changes.
    function test_applyTheUpdateScheduledAfterACancel() public {
        _schedule(_changingUpdate(), block.timestamp + DELAY);
        Config memory expected = _currentConfig();
        expected.maxTxGasLimit = 3 * ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT;
        bytes[] memory replacement = _list(_maxTxGasLimitChange(expected.maxTxGasLimit));
        _cancel();
        _schedule(replacement, block.timestamp + 2 * DELAY);
        _assertPending(replacement, block.timestamp + 2 * DELAY);
        vm.warp(block.timestamp + 2 * DELAY);

        _applyThroughTimelock(replacement);

        _assertConfig(expected);
        _assertNoPending();
    }

    function test_RevertWhen_applyWithUnverifiedBatches() public {
        Config memory oldConfig = _currentConfig();
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        _commitFirstBatch();
        vm.warp(block.timestamp + DELAY);

        vm.prank(validator);
        vm.expectRevert(abi.encodeWithSelector(ZKsyncOSChainConfigUpdateWithUnverifiedBatches.selector, 0, 1));
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertConfig(oldConfig);
        _assertPending(update, block.timestamp);
    }

    /// @dev The DA pair is not part of the chain configuration hash, so, as with `setDAValidatorPair`,
    /// changing only the DA pair does not wait for the committed batches to be verified.
    function test_applyDAOnlyUpdateWithUnverifiedBatches() public {
        _commitFirstBatch();
        Config memory expected = _currentConfig();
        expected.l1DAValidator = makeAddr("newL1DAValidator");
        expected.l2DACommitmentScheme = L2DACommitmentScheme.BLOBS_ZKSYNC_OS;
        bytes[] memory update = _list(_daPairChange(expected.l1DAValidator, expected.l2DACommitmentScheme));
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        _applyThroughTimelock(update);

        _assertConfig(expected);
        _assertNoPending();
        assertEq(getters.getTotalBatchesCommitted(), 1);
        assertEq(getters.getTotalBatchesVerified(), 0);
    }

    /// @dev As when the admin calls them, the setters of the hashed fields wait for the committed batches to be
    /// verified, even when the update keeps the configuration hash.
    function test_RevertWhen_applyAnUpdateKeepingTheConfigHashWithUnverifiedBatches() public {
        _commitFirstBatch();
        bytes[] memory update = _hashedFieldChanges(_currentConfig());
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.prank(validator);
        vm.expectRevert(abi.encodeWithSelector(ZKsyncOSChainConfigUpdateWithUnverifiedBatches.selector, 0, 1));
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertPending(update, block.timestamp);
    }

    /// @dev The pubdata content is part of the configuration hash, so its setter alone waits for the committed
    /// batches to be verified.
    function test_RevertWhen_applyPubdataOnlyUpdateWithUnverifiedBatches() public {
        _commitFirstBatch();
        bytes[] memory update = _list(_pubdataContentChange(PubdataContent.LOGS_ONLY));
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.prank(validator);
        vm.expectRevert(abi.encodeWithSelector(ZKsyncOSChainConfigUpdateWithUnverifiedBatches.selector, 0, 1));
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        assertEq(uint256(getters.getPubdataContent()), uint256(PubdataContent.FULL_PUBDATA));
        _assertPending(update, block.timestamp);
    }

    /// @dev The update sets the fields it lists, overriding a setter call made after it was scheduled, and leaves
    /// the others as they are.
    function test_applySetsOnlyTheListedFields() public {
        bytes[] memory update = _list(_maxTxGasLimitChange(2 * ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT));
        _schedule(update, block.timestamp + DELAY);
        vm.startPrank(getters.getAdmin());
        admin.setZKsyncOSMaxTxGasLimit(3 * ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT);
        admin.setZKsyncOSLargeContractsEnabled(true);
        vm.stopPrank();
        Config memory expected = _currentConfig();
        expected.maxTxGasLimit = 2 * ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT;
        vm.warp(block.timestamp + DELAY);

        _applyThroughTimelock(update);

        _assertConfig(expected);
        assertTrue(getters.isZKsyncOSLargeContractsEnabled());
    }

    /// @dev An update listing one field leaves the others as the admin set them.
    function test_applyKeepsTheFieldsItDoesNotList() public {
        vm.startPrank(getters.getAdmin());
        admin.setPubdataContent(PubdataContent.LOGS_ONLY);
        admin.setZKsyncOSMaxTxGasLimit(3 * ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT);
        admin.setZKsyncOSL1TxFiltering(true);
        vm.stopPrank();
        Config memory expected = _currentConfig();
        expected.largeContractsEnabled = true;
        bytes[] memory update = _list(_largeContractsChange(true));
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);

        _applyThroughTimelock(update);

        _assertConfig(expected);
    }

    function test_RevertWhen_applyFilteringAfterPriorityModeAllowed() public {
        bytes[] memory update = _list(_filteringChange(true));
        _schedule(update, block.timestamp + DELAY);
        _requestPriorityOp();
        _allowPriorityMode();
        vm.warp(block.timestamp + DELAY);

        vm.prank(validator);
        vm.expectRevert(NotCompatibleWithPriorityMode.selector);
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        assertFalse(getters.isZKsyncOSL1TxFilteringEnabled());
    }

    function test_RevertWhen_applyPubdataChangeAfterPermanentRollup() public {
        bytes[] memory update = _list(_pubdataContentChange(PubdataContent.LOGS_ONLY));
        _schedule(update, block.timestamp + DELAY);
        _makePermanentRollup();
        vm.warp(block.timestamp + DELAY);

        vm.prank(validator);
        vm.expectRevert(PubdataContentLockedForPermanentRollup.selector);
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        assertEq(uint256(getters.getPubdataContent()), uint256(PubdataContent.FULL_PUBDATA));
    }

    function test_RevertWhen_applyADAPairDisallowedAfterScheduling() public {
        Config memory oldConfig = _currentConfig();
        bytes[] memory update = _list(
            _daPairChange(makeAddr("disallowedL1DAValidator"), L2DACommitmentScheme.BLOBS_ZKSYNC_OS)
        );
        _schedule(update, block.timestamp + DELAY);
        _makePermanentRollup();
        vm.warp(block.timestamp + DELAY);

        vm.prank(validator);
        vm.expectRevert(InvalidDAForPermanentRollup.selector);
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertConfig(oldConfig);
        _assertPending(update, block.timestamp);
    }

    /// @dev A change that fails reverts the changes listed before it, and the update stays scheduled.
    function test_RevertWhen_applyAChangeFailingAfterAnother() public {
        Config memory oldConfig = _currentConfig();
        bytes[] memory update = _list(_maxTxGasLimitChange(2 * ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT));
        update = _append(
            update,
            _daPairChange(makeAddr("disallowedL1DAValidator"), L2DACommitmentScheme.BLOBS_ZKSYNC_OS)
        );
        _schedule(update, block.timestamp + DELAY);
        _makePermanentRollup();
        vm.warp(block.timestamp + DELAY);

        vm.prank(validator);
        vm.expectRevert(InvalidDAForPermanentRollup.selector);
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertConfig(oldConfig);
        _assertPending(update, block.timestamp);
    }

    /// @dev `setDAValidatorPair` does not check the settlement layer itself, so only the notifier refuses this update.
    function test_RevertWhen_applyNotOnSettlementLayer() public {
        bytes[] memory update = _list(
            _daPairChange(makeAddr("newL1DAValidator"), L2DACommitmentScheme.BLOBS_ZKSYNC_OS)
        );
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);
        utilsFacet.util_setSettlementLayer(makeAddr("settlementLayer"));

        vm.prank(validator);
        vm.expectRevert(NotSettlementLayer.selector);
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertPending(update, block.timestamp);
    }

    /// @dev An update scheduled before Priority Mode was activated waits on the notifier until it is deactivated.
    function test_RevertWhen_applyInPriorityMode() public {
        Config memory oldConfig = _currentConfig();
        bytes[] memory update = _changingUpdate();
        _schedule(update, block.timestamp + DELAY);
        vm.warp(block.timestamp + DELAY);
        utilsFacet.util_setPriorityModeActivated(true);

        vm.prank(validator);
        vm.expectRevert(OnlyNormalMode.selector);
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(update));

        _assertConfig(oldConfig);
        _assertPending(update, block.timestamp);

        utilsFacet.util_setPriorityModeActivated(false);
        _applyThroughTimelock(update);
        _assertConfig(_changingConfig());
        _assertNoPending();
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Called through `this` so that `vm.expectRevert` covers only the commit.
    function commitOSBatchExternal(IExecutor.StoredBatchInfo memory _previousBatch) external {
        _commitOSBatchGetStored(_previousBatch, newCommitBatchInfoZKsyncOS);
    }

    function _currentConfig() internal view returns (Config memory config) {
        (config.l1DAValidator, config.l2DACommitmentScheme) = getters.getDAValidatorPair();
        config.pubdataContent = getters.getPubdataContent();
        config.maxTxGasLimit = getters.getZKsyncOSMaxTxGasLimit();
        config.l1TxFilteringEnabled = getters.isZKsyncOSL1TxFilteringEnabled();
        config.largeContractsEnabled = getters.isZKsyncOSLargeContractsEnabled();
    }

    /// @dev Changes every field in the configuration hash; the DA pair stays, so batches still commit.
    function _changingConfig() internal view returns (Config memory config) {
        config = _currentConfig();
        config.maxTxGasLimit = 2 * ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT;
        config.pubdataContent = PubdataContent.LOGS_ONLY;
        config.l1TxFilteringEnabled = true;
        config.largeContractsEnabled = true;
    }

    /// @dev The update to `_changingConfig()`.
    function _changingUpdate() internal view returns (bytes[] memory) {
        return _hashedFieldChanges(_changingConfig());
    }

    /// @dev Lists every field in the configuration hash with its value in `_config`.
    function _hashedFieldChanges(Config memory _config) internal pure returns (bytes[] memory changes) {
        changes = _list(_pubdataContentChange(_config.pubdataContent));
        changes = _append(changes, _maxTxGasLimitChange(_config.maxTxGasLimit));
        changes = _append(changes, _filteringChange(_config.l1TxFilteringEnabled));
        changes = _append(changes, _largeContractsChange(_config.largeContractsEnabled));
    }

    /// @dev Lists every field with its value in `_config`.
    function _everyFieldChanges(Config memory _config) internal pure returns (bytes[] memory) {
        return
            _append(_hashedFieldChanges(_config), _daPairChange(_config.l1DAValidator, _config.l2DACommitmentScheme));
    }

    function _daPairChange(
        address _l1DAValidator,
        L2DACommitmentScheme _l2DACommitmentScheme
    ) internal pure returns (bytes memory) {
        return abi.encodeCall(IAdmin.setDAValidatorPair, (_l1DAValidator, _l2DACommitmentScheme));
    }

    function _pubdataContentChange(PubdataContent _pubdataContent) internal pure returns (bytes memory) {
        return abi.encodeCall(IAdmin.setPubdataContent, (_pubdataContent));
    }

    function _maxTxGasLimitChange(uint64 _maxTxGasLimit) internal pure returns (bytes memory) {
        return abi.encodeCall(IAdmin.setZKsyncOSMaxTxGasLimit, (_maxTxGasLimit));
    }

    function _filteringChange(bool _enabled) internal pure returns (bytes memory) {
        return abi.encodeCall(IAdmin.setZKsyncOSL1TxFiltering, (_enabled));
    }

    function _largeContractsChange(bool _enabled) internal pure returns (bytes memory) {
        return abi.encodeCall(IAdmin.setZKsyncOSLargeContractsEnabled, (_enabled));
    }

    function _list(bytes memory _change) internal pure returns (bytes[] memory changes) {
        changes = new bytes[](1);
        changes[0] = _change;
    }

    function _append(bytes[] memory _changes, bytes memory _change) internal pure returns (bytes[] memory changes) {
        changes = new bytes[](_changes.length + 1);
        for (uint256 i = 0; i < _changes.length; ++i) {
            changes[i] = _changes[i];
        }
        changes[_changes.length] = _change;
    }

    function _chainConfigHash(Config memory _config) internal view returns (bytes32) {
        return
            Utils.chainConfigHash({
                _chainId: getters.getChainId(),
                _maxTxGasLimit: _config.maxTxGasLimit,
                _pubdataContent: _config.pubdataContent,
                _filteringEnabled: _config.l1TxFilteringEnabled,
                _largeContractsEnabled: _config.largeContractsEnabled
            });
    }

    function _schedule(bytes[] memory _changes, uint256 _timestamp) internal {
        vm.expectEmit(true, true, true, true, address(serverNotifier));
        emit IServerNotifier.ChainConfigUpdateScheduled(chainId, _changes, _timestamp);
        vm.prank(getters.getAdmin());
        serverNotifier.scheduleChainConfigUpdate(chainId, _changes, _timestamp);
    }

    function _cancel() internal {
        vm.expectEmit(true, true, true, true, address(serverNotifier));
        emit IServerNotifier.ChainConfigUpdateCancelled(chainId);
        vm.prank(getters.getAdmin());
        serverNotifier.cancelChainConfigUpdate(chainId);
    }

    function _applyThroughTimelock(bytes[] memory _expectedChanges) internal {
        vm.prank(validator);
        validatorTimelock.applyChainConfigUpdate(address(chainConfig), _changesHash(_expectedChanges));
    }

    function _changesHash(bytes[] memory _changes) internal pure returns (bytes32) {
        return keccak256(abi.encode(_changes));
    }

    function _expectHashedFieldEvents(Config memory _oldConfig, Config memory _newConfig) internal {
        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewPubdataContent(_oldConfig.pubdataContent, _newConfig.pubdataContent);
        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewZKsyncOSMaxTxGasLimit(_oldConfig.maxTxGasLimit, _newConfig.maxTxGasLimit);
        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewZKsyncOSL1TxFiltering(_oldConfig.l1TxFilteringEnabled, _newConfig.l1TxFilteringEnabled);
        vm.expectEmit(true, true, true, true, address(chainConfig));
        emit IAdmin.NewZKsyncOSLargeContracts(_oldConfig.largeContractsEnabled, _newConfig.largeContractsEnabled);
    }

    function _proveFirstBatch() internal returns (IExecutor.StoredBatchInfo memory firstBatch) {
        IExecutor.StoredBatchInfo[] memory batches = new IExecutor.StoredBatchInfo[](1);
        batches[0] = _commitFirstBatch();
        (uint256 from, uint256 to, bytes memory data) = Utils.encodeProveBatchesData(
            genesisStoredBatchInfo,
            batches,
            proofInput
        );
        vm.prank(validator);
        executor.proveBatchesSharedBridge(address(0), from, to, data);
        assertEq(getters.getTotalBatchesVerified(), 1);
        return batches[0];
    }

    /// @dev Routes `_selectors` to `_adminFacet`, as an upgrade installing it for those selectors does.
    function _replaceAdminFacet(AdminFacet _adminFacet, bytes4[] memory _selectors) internal {
        Diamond.FacetCut[] memory facetCuts = new Diamond.FacetCut[](1);
        facetCuts[0] = Diamond.FacetCut({
            facet: address(_adminFacet),
            action: Diamond.Action.Replace,
            isFreezable: true,
            selectors: _selectors
        });
        Diamond.DiamondCutData memory cutData = Diamond.DiamondCutData({
            facetCuts: facetCuts,
            initAddress: address(0),
            initCalldata: ""
        });
        vm.prank(getters.getChainTypeManager());
        admin.executeUpgrade(cutData);
        assertEq(admin.getRollupDAManager(), address(_adminFacet.getRollupDAManager()));
    }

    function _makePermanentRollup() internal {
        vm.prank(getters.getAdmin());
        admin.makePermanentRollup();
    }

    function _allowPriorityMode() internal {
        vm.prank(getters.getAdmin());
        admin.permanentlyAllowPriorityMode();
        assertTrue(utilsFacet.util_getPriorityModeCanBeActivated());
    }

    function _assertPending(bytes[] memory _changes, uint256 _timestamp) internal view {
        (bytes[] memory changes, uint256 timestamp) = serverNotifier.chainConfigUpdates(chainId);
        assertEq(changes, _changes);
        assertEq(timestamp, _timestamp);
    }

    function _assertNoPending() internal view {
        (bytes[] memory changes, uint256 timestamp) = serverNotifier.chainConfigUpdates(chainId);
        assertEq(changes.length, 0);
        assertEq(timestamp, 0);
    }

    function _assertConfig(Config memory _config) internal view {
        assertEq(keccak256(abi.encode(_currentConfig())), keccak256(abi.encode(_config)));
    }
}
