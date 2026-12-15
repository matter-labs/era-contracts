// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {Utils} from "foundry-test/l1/unit/concrete/Utils/Utils.sol";
import {UtilsCallMockerTest} from "foundry-test/l1/unit/concrete/Utils/UtilsCallMocker.t.sol";
import {AdminFacet} from "contracts/state-transition/chain-deps/facets/Admin.sol";
import {CommitterFacet} from "contracts/state-transition/chain-deps/facets/Committer.sol";
import {ExecutorFacet} from "contracts/state-transition/chain-deps/facets/Executor.sol";
import {GettersFacet} from "contracts/state-transition/chain-deps/facets/Getters.sol";
import {DiamondInit} from "contracts/state-transition/chain-deps/DiamondInit.sol";
import {DiamondProxy} from "contracts/state-transition/chain-deps/DiamondProxy.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";
import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {InitializeData} from "contracts/state-transition/chain-interfaces/IDiamondInit.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {ICommitter, CommitBatchInfoZKsyncOS} from "contracts/state-transition/chain-interfaces/ICommitter.sol";
import {IExecutor} from "contracts/state-transition/chain-interfaces/IExecutor.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {IZiskSnarkVerifier} from "contracts/state-transition/chain-interfaces/IZiskSnarkVerifier.sol";
import {MultiProofTestnetVerifier} from "contracts/state-transition/verifiers/MultiProofTestnetVerifier.sol";
import {IMultiProofVerifier} from "contracts/state-transition/chain-interfaces/IMultiProofVerifier.sol";
import {MultiProofVerifier} from "contracts/state-transition/verifiers/MultiProofVerifier.sol";
import {ZKsyncOSVerifier} from "contracts/state-transition/verifiers/ZKsyncOSVerifier.sol";
import {ZiskVerifier} from "contracts/state-transition/verifiers/ZiskVerifier.sol";
import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {ValidiumL1DAValidator} from "contracts/state-transition/data-availability/ValidiumL1DAValidator.sol";
import {
    ProofSystem,
    DisabledProofSystems,
    TESTNET_COMMIT_TIMESTAMP_NOT_OLDER,
    ZISK_SNARK_PROOF_LENGTH,
    ZKSYNC_OS_PROOF_METADATA_LENGTH,
    ZKSYNC_OS_PLONK_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE,
    L2DACommitmentScheme
} from "contracts/common/Config.sol";
import {
    InvalidDisabledProofSystemsMask,
    InvalidProof,
    InvalidProofSystem,
    Unauthorized,
    UnknownProofType,
    AirbenderVerificationFailed,
    AirbenderV3VerificationFailed,
    ZiskVerificationFailed
} from "contracts/common/L1ContractErrors.sol";

/// @notice Exercises the per-chain switch through production facets and verifier wrappers.
/// @dev Only the SNARK backends and unrelated initialization dependencies are mocked.
contract DisabledProofSystemsTest is UtilsCallMockerTest {
    address internal chain;
    address internal owner;
    address internal validator;
    address internal airbenderPlonk;
    address internal ziskSnark;
    address internal airbenderV3Adapter;
    IMultiProofVerifier internal verifier;
    IExecutor.StoredBatchInfo internal genesis;

    function setUp() public {
        owner = makeAddr("chainAdmin");
        validator = makeAddr("validator");
        airbenderPlonk = makeAddr("airbenderPlonk");
        ziskSnark = makeAddr("ziskSnark");
        airbenderV3Adapter = makeAddr("airbenderV3Adapter");
        _setProofResults(true, true);
        vm.mockCall(airbenderV3Adapter, abi.encodeWithSelector(IVerifier.verify.selector), abi.encode(true));
        verifier = new MultiProofVerifier(
            new ZKsyncOSVerifier(IVerifier(airbenderPlonk)),
            new ZiskVerifier(IZiskSnarkVerifier(ziskSnark)),
            new ZKsyncOSVerifier(IVerifier(airbenderV3Adapter)),
            address(this),
            false
        );
        vm.warp(TESTNET_COMMIT_TIMESTAMP_NOT_OLDER + 1);
        chain = _deployChain(10);
    }

    function test_proofSystemEnum_preservesStorageBits() public pure {
        assertEq(uint8(1 << uint8(ProofSystem.Boojum)), 1);
        assertEq(uint8(1 << uint8(ProofSystem.Airbender)), 2);
        assertEq(uint8(1 << uint8(ProofSystem.Zisk)), 4);
    }

    function test_default_requiresAllProofs() public {
        _assertDisabledProofSystems(chain, 0);
        assertEq(IGetters(chain).getProofMode(), 7);
        IExecutor.StoredBatchInfo memory batch = _commit(chain, genesis);
        _prove(chain, genesis, batch);
        assertEq(IGetters(chain).getTotalBatchesVerified(), 1);
    }

    function test_nonAdmin_cannotDisable() public {
        vm.prank(validator);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, validator));
        IAdmin(chain).setProofSystemStatus(ProofSystem.Zisk, false);
        _assertDisabledProofSystems(chain, 0);
    }

    function testFuzz_boojum_isRejected_preservesState(bool _enabled, bool _initiallyDisabled) public {
        uint8 initialMask = _initiallyDisabled ? uint8(1 << uint8(ProofSystem.Zisk)) : 0;
        _setMask(chain, initialMask);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(InvalidProofSystem.selector, uint8(ProofSystem.Boojum)));
        IAdmin(chain).setProofSystemStatus(ProofSystem.Boojum, _enabled);
        _assertDisabledProofSystems(chain, initialMask);
    }

    function testFuzz_invalidEnumEncoding_preservesState(uint8 _value, bool _initiallyDisabled) public {
        _value = uint8(bound(_value, uint8(ProofSystem.Zisk) + 1, type(uint8).max));
        _assertInvalidEnumEncoding(_value, _initiallyDisabled);
    }

    function test_oldZiskMask_isNotAcceptedAsEnum() public {
        _assertInvalidEnumEncoding(4, true);
    }

    function _assertInvalidEnumEncoding(uint8 _value, bool _initiallyDisabled) internal {
        uint8 initialMask = _initiallyDisabled ? uint8(1 << uint8(ProofSystem.Zisk)) : 0;
        _setMask(chain, initialMask);
        vm.prank(owner);
        (bool success, ) = chain.call(abi.encodeWithSelector(IAdmin.setProofSystemStatus.selector, _value, true));
        assertFalse(success, "out-of-range enum must be rejected by ABI decoding");
        _assertDisabledProofSystems(chain, initialMask);
    }

    function testFuzz_setProofSystemStatus_reportsRepeatedStatus(bool _enabled) public {
        uint8 mask = _enabled ? 0 : uint8(1 << uint8(ProofSystem.Zisk));
        _setMask(chain, mask);
        _setMask(chain, mask);
    }

    function test_pendingBatches_disableAndReenable() public {
        IExecutor.StoredBatchInfo memory first = _commit(chain, genesis);
        _setProofResults(true, false);
        _expectZiskFailure(chain, genesis, first);

        _setMask(chain, uint8(1 << uint8(ProofSystem.Zisk)));
        assertEq(IGetters(chain).getProofMode(), 6);
        bytes memory full = _proofData(genesis, first, ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE);
        vm.prank(validator);
        vm.expectRevert(ZiskVerificationFailed.selector);
        IExecutor(chain).proveBatchesSharedBridge(chain, first.batchNumber, first.batchNumber, full);
        assertEq(IGetters(chain).getTotalBatchesCommitted(), 1);
        assertEq(IGetters(chain).getTotalBatchesVerified(), 0);
        // Type 6 skips the ZiSK backend even if it reverts.
        vm.mockCallRevert(ziskSnark, abi.encodeWithSelector(IZiskSnarkVerifier.verifyProof.selector), hex"dead");
        _prove(chain, genesis, first);

        IExecutor.StoredBatchInfo memory second = _commit(chain, first);
        _setMask(chain, 0);
        assertEq(IGetters(chain).getProofMode(), 7);
        _expectWrongProofType(chain, first, second, 6);
        _setProofResults(true, false);
        _expectZiskFailure(chain, first, second);
        assertEq(IGetters(chain).getTotalBatchesVerified(), 1);
        _setProofResults(true, true);
        _prove(chain, first, second);
        assertEq(IGetters(chain).getTotalBatchesCommitted(), 2);
        assertEq(IGetters(chain).getTotalBatchesVerified(), 2);
    }

    function test_disabled_stillRequiresAirbender() public {
        IExecutor.StoredBatchInfo memory batch = _commit(chain, genesis);
        _setMask(chain, uint8(1 << uint8(ProofSystem.Zisk)));
        _setProofResults(false, true);
        bytes memory data = _proofData(genesis, batch, IGetters(chain).getProofMode());
        vm.prank(validator);
        vm.expectRevert(AirbenderVerificationFailed.selector);
        IExecutor(chain).proveBatchesSharedBridge(chain, batch.batchNumber, batch.batchNumber, data);
        assertEq(IGetters(chain).getTotalBatchesVerified(), 0);
    }

    /// @dev Airbender v3 has no disable bit: whatever the admin sets, a rejected
    ///      Airbender v3 proof leaves the batch unproved.
    function testFuzz_airbenderV3_requiredInEveryMode(bool _ziskDisabled) public {
        IExecutor.StoredBatchInfo memory batch = _commit(chain, genesis);
        _setMask(chain, _ziskDisabled ? uint8(1 << uint8(ProofSystem.Zisk)) : 0);
        vm.mockCall(airbenderV3Adapter, abi.encodeWithSelector(IVerifier.verify.selector), abi.encode(false));
        bytes memory data = _proofData(genesis, batch, IGetters(chain).getProofMode());
        vm.prank(validator);
        vm.expectRevert(AirbenderV3VerificationFailed.selector);
        IExecutor(chain).proveBatchesSharedBridge(chain, batch.batchNumber, batch.batchNumber, data);
        assertEq(IGetters(chain).getTotalBatchesVerified(), 0);
    }

    // --- Opting out of Airbender v2 ---

    /// @dev The admin facet takes the Airbender bit only through a mode the
    ///      chain's verifier accepts: while its owner does not let chains opt
    ///      out, the setter reverts and the mask stays.
    function testFuzz_airbenderOptOut_rejectedWhileTheVerifierDoesNotAllowIt(bool _ziskDisabled) public {
        uint8 initialMask = _ziskDisabled ? ZISK_BIT : 0;
        _setMask(chain, initialMask);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, initialMask | AIRBENDER_BIT));
        IAdmin(chain).setProofSystemStatus(ProofSystem.Airbender, false);
        _assertDisabledProofSystems(chain, initialMask);
        // Enabling Airbender, already enabled, needs no verifier support.
        _setStatus(chain, ProofSystem.Airbender, true, initialMask);
    }

    function test_airbenderOptOut_settlesWithoutAirbender() public {
        verifier.setAirbenderV2Optional(true);
        _setStatus(chain, ProofSystem.Airbender, false, AIRBENDER_BIT);
        assertEq(IGetters(chain).getProofMode(), ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE);

        // The Airbender backend is not needed for the type without it.
        _setProofResults(false, true);
        IExecutor.StoredBatchInfo memory first = _commit(chain, genesis);
        _prove(chain, genesis, first);

        // The full type is still accepted, and its Airbender section verified.
        IExecutor.StoredBatchInfo memory second = _commit(chain, first);
        bytes memory full = _proofData(first, second, ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE);
        vm.prank(validator);
        vm.expectRevert(AirbenderVerificationFailed.selector);
        IExecutor(chain).proveBatchesSharedBridge(chain, second.batchNumber, second.batchNumber, full);
        _setProofResults(true, true);
        _proveWith(chain, first, second, ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE);

        // Without ZiSK too: Airbender v3 alone.
        _setStatus(chain, ProofSystem.Zisk, false, AIRBENDER_BIT | ZISK_BIT);
        assertEq(IGetters(chain).getProofMode(), ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE);
        _setProofResults(false, false);
        IExecutor.StoredBatchInfo memory third = _commit(chain, second);
        bytes memory type9 = _proofData(second, third, ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE);
        vm.prank(validator);
        vm.expectRevert(ZiskVerificationFailed.selector);
        IExecutor(chain).proveBatchesSharedBridge(chain, third.batchNumber, third.batchNumber, type9);
        _prove(chain, second, third);
    }

    function test_airbenderOptOut_gateOffRequiresV2AndStillAllowsZiskChanges() public {
        verifier.setAirbenderV2Optional(true);
        _setStatus(chain, ProofSystem.Airbender, false, AIRBENDER_BIT);
        IExecutor.StoredBatchInfo memory batch = _commit(chain, genesis);

        verifier.setAirbenderV2Optional(false);
        assertEq(IGetters(chain).getProofMode(), ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE);
        _expectWrongProofType(chain, genesis, batch, ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE);
        _setStatus(chain, ProofSystem.Zisk, false, AIRBENDER_BIT | ZISK_BIT);
        assertEq(IGetters(chain).getProofMode(), ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE);
        _prove(chain, genesis, batch);

        verifier.setAirbenderV2Optional(true);
        assertEq(IGetters(chain).getProofMode(), ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE);
    }

    function test_singleVerifier_rejectsAirbenderOptOut() public {
        address singleChain = _deployChain(11, address(new ZKsyncOSVerifier(IVerifier(airbenderPlonk))));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, AIRBENDER_BIT));
        IAdmin(singleChain).setProofSystemStatus(ProofSystem.Airbender, false);
        _assertDisabledProofSystems(singleChain, 0);

        IExecutor.StoredBatchInfo memory batch = _commit(singleChain, genesis);
        bytes memory data = _proofData(genesis, batch, ZKSYNC_OS_PLONK_VERIFICATION_TYPE);
        _setProofResults(false, true);
        vm.prank(validator);
        vm.expectRevert(InvalidProof.selector);
        IExecutor(singleChain).proveBatchesSharedBridge(singleChain, batch.batchNumber, batch.batchNumber, data);
        assertEq(IGetters(singleChain).getTotalBatchesVerified(), 0);
    }

    function test_testnet_airbenderOptOut_followsTheInnerVerifier() public {
        MultiProofTestnetVerifier wrapper = new MultiProofTestnetVerifier(verifier);
        address testnetChain = _deployChain(11, address(wrapper));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, AIRBENDER_BIT));
        IAdmin(testnetChain).setProofSystemStatus(ProofSystem.Airbender, false);

        verifier.setAirbenderV2Optional(true);
        _setStatus(testnetChain, ProofSystem.Airbender, false, AIRBENDER_BIT);
        assertEq(IGetters(testnetChain).getProofMode(), ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE);
        _setProofResults(false, true);
        IExecutor.StoredBatchInfo memory batch = _commit(testnetChain, genesis);
        _prove(testnetChain, genesis, batch);
    }

    function test_sharedVerifier_switchIsChainLocal() public {
        address secondChain = _deployChain(11);
        assertEq(address(IGetters(chain).getVerifier()), address(verifier));
        assertEq(address(IGetters(secondChain).getVerifier()), address(verifier));
        IExecutor.StoredBatchInfo memory first = _commit(chain, genesis);
        IExecutor.StoredBatchInfo memory second = _commit(secondChain, genesis);
        _setMask(chain, uint8(1 << uint8(ProofSystem.Zisk)));
        _setProofResults(true, false);
        _prove(chain, genesis, first);
        _expectZiskFailure(secondChain, genesis, second);
        _assertDisabledProofSystems(secondChain, 0);
        assertEq(IGetters(secondChain).getTotalBatchesVerified(), 0);
    }

    function test_ziskDisabled_acceptsFullProof() public {
        IExecutor.StoredBatchInfo memory batch = _commit(chain, genesis);
        _setMask(chain, uint8(1 << uint8(ProofSystem.Zisk)));
        _proveWith(chain, genesis, batch, ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE);
    }

    function test_getProofMode_distinguishesDeploymentsWithZeroMask() public {
        address singleChain = _deployChain(11, address(new ZKsyncOSVerifier(IVerifier(airbenderPlonk))));
        _assertDisabledProofSystems(chain, 0);
        _assertDisabledProofSystems(singleChain, 0);
        assertEq(IGetters(chain).getProofMode(), 7);
        assertEq(IGetters(singleChain).getProofMode(), 2);
        IExecutor.StoredBatchInfo memory batch = _commit(singleChain, genesis);
        _prove(singleChain, genesis, batch);
    }

    function test_testnet_realProofs_followDiamondModeAndRemainChainLocal() public {
        MultiProofTestnetVerifier wrapper = new MultiProofTestnetVerifier(verifier);
        address firstChain = _deployChain(11, address(wrapper));
        address secondChain = _deployChain(12, address(wrapper));
        assertEq(IGetters(firstChain).getProofMode(), 7);
        IExecutor.StoredBatchInfo memory first = _commit(firstChain, genesis);
        IExecutor.StoredBatchInfo memory second = _commit(secondChain, genesis);
        _setMask(firstChain, uint8(1 << uint8(ProofSystem.Zisk)));
        assertEq(IGetters(firstChain).getProofMode(), 6);
        assertEq(IGetters(secondChain).getProofMode(), 7);
        _expectWrongProofType(secondChain, genesis, second, 6);
        _proveWith(firstChain, genesis, first, ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE);
        _prove(secondChain, genesis, second);
    }

    function _expectWrongProofType(
        address _chain,
        IExecutor.StoredBatchInfo memory _previous,
        IExecutor.StoredBatchInfo memory _batch,
        uint256 _type
    ) internal {
        bytes memory data = _proofData(_previous, _batch, _type);
        vm.prank(validator);
        vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, _type));
        IExecutor(_chain).proveBatchesSharedBridge(_chain, _batch.batchNumber, _batch.batchNumber, data);
        assertEq(IGetters(_chain).getTotalBatchesVerified(), _previous.batchNumber);
    }

    function _setProofResults(bool _airbender, bool _zisk) internal {
        vm.mockCall(airbenderPlonk, abi.encodeWithSelector(IVerifier.verify.selector), abi.encode(_airbender));
        vm.mockCall(ziskSnark, abi.encodeWithSelector(IZiskSnarkVerifier.verifyProof.selector), abi.encode(_zisk));
    }

    uint8 internal constant AIRBENDER_BIT = uint8(1 << uint8(ProofSystem.Airbender));
    uint8 internal constant ZISK_BIT = uint8(1 << uint8(ProofSystem.Zisk));

    function _assertDisabledProofSystems(address _chain, uint8 _mask) internal view {
        DisabledProofSystems memory disabled = IGetters(_chain).disabledProofSystems();
        assertFalse(disabled.boojum, "Boojum disable bit stays unset on OS");
        assertEq(disabled.airbender, _mask & AIRBENDER_BIT != 0, "Airbender disable flag");
        assertEq(disabled.zisk, _mask & ZISK_BIT != 0, "ZiSK disable flag");
    }

    function _currentMask(address _chain) internal view returns (uint8) {
        DisabledProofSystems memory disabled = IGetters(_chain).disabledProofSystems();
        return (disabled.airbender ? AIRBENDER_BIT : 0) | (disabled.zisk ? ZISK_BIT : 0);
    }

    /// @dev Sets the ZiSK bit to `_mask`'s, on a chain that has not opted out of Airbender v2.
    function _setMask(address _chain, uint8 _mask) internal {
        _setStatus(_chain, ProofSystem.Zisk, _mask == 0, _mask);
    }

    function _setStatus(address _chain, ProofSystem _proofSystem, bool _enabled, uint8 _expectedMask) internal {
        vm.expectEmit(true, true, false, true, _chain);
        emit IAdmin.NewDisabledProofSystems(_currentMask(_chain), _expectedMask);
        vm.prank(owner);
        IAdmin(_chain).setProofSystemStatus(_proofSystem, _enabled);
        _assertDisabledProofSystems(_chain, _expectedMask);
    }

    function _deployChain(uint256 _chainId) internal returns (address) {
        return _deployChain(_chainId, address(verifier));
    }

    function _deployChain(uint256 _chainId, address _verifier) internal returns (address result) {
        address bridgehub = makeAddr("bridgehub");
        InitializeData memory init = Utils.makeInitializeData(bridgehub);
        init.chainId = _chainId;
        init.admin = owner;
        init.validatorTimelock = validator;
        init.storedBatchZero = keccak256(abi.encode(genesis));
        mockDiamondInitInteropCenterCallsWithAddress(bridgehub, address(0), init.baseTokenAssetId);
        mockChainTypeManagerVerifier(_verifier);
        vm.mockCall(
            init.chainTypeManager,
            abi.encodeCall(IChainTypeManager.protocolVersionIsActive, (init.protocolVersion)),
            abi.encode(true)
        );

        Diamond.FacetCut[] memory cuts = new Diamond.FacetCut[](4);
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = IAdmin.setProofSystemStatus.selector;
        selectors[1] = IAdmin.setDAValidatorPair.selector;
        cuts[0] = _cut(address(new AdminFacet(block.chainid, RollupDAManager(address(0)))), selectors);
        selectors = new bytes4[](1);
        selectors[0] = ICommitter.commitBatchesSharedBridge.selector;
        cuts[1] = _cut(address(new CommitterFacet(block.chainid)), selectors);
        selectors = new bytes4[](1);
        selectors[0] = IExecutor.proveBatchesSharedBridge.selector;
        cuts[2] = _cut(address(new ExecutorFacet()), selectors);
        selectors = new bytes4[](6);
        selectors[0] = IGetters.disabledProofSystems.selector;
        selectors[1] = IGetters.getTotalBatchesCommitted.selector;
        selectors[2] = IGetters.getTotalBatchesVerified.selector;
        selectors[3] = IGetters.getVerifier.selector;
        selectors[4] = IGetters.getChainId.selector;
        selectors[5] = IGetters.getProofMode.selector;
        cuts[3] = _cut(address(new GettersFacet()), selectors);
        result = address(
            new DiamondProxy(
                block.chainid,
                Diamond.DiamondCutData({
                    facetCuts: cuts,
                    initAddress: address(new DiamondInit()),
                    initCalldata: abi.encodeCall(DiamondInit.initialize, (init))
                })
            )
        );
        address daValidator = address(new ValidiumL1DAValidator());
        vm.prank(owner);
        IAdmin(result).setDAValidatorPair(daValidator, L2DACommitmentScheme.EMPTY_NO_DA);
    }

    function _cut(address _facet, bytes4[] memory _selectors) internal pure returns (Diamond.FacetCut memory) {
        return Diamond.FacetCut({facet: _facet, action: Diamond.Action.Add, isFreezable: false, selectors: _selectors});
    }

    function _commit(
        address _chain,
        IExecutor.StoredBatchInfo memory _previous
    ) internal returns (IExecutor.StoredBatchInfo memory batch) {
        CommitBatchInfoZKsyncOS[] memory batches = new CommitBatchInfoZKsyncOS[](1);
        batches[0].batchNumber = uint64(_previous.batchNumber + 1);
        batches[0].newStateCommitment = keccak256(abi.encode(_chain, batches[0].batchNumber));
        batches[0].chainId = IGetters(_chain).getChainId();
        batches[0].slChainId = block.chainid;
        batches[0].chainConfigHash = Utils.defaultChainConfigHash(batches[0].chainId);
        batches[0].firstBlockTimestamp = uint64(block.timestamp);
        batches[0].lastBlockTimestamp = uint64(block.timestamp);
        batches[0].daCommitmentScheme = L2DACommitmentScheme.EMPTY_NO_DA;
        batches[0].operatorDAInput = abi.encode(bytes32(0));
        (uint256 from, uint256 to, bytes memory data) = Utils.encodeCommitBatchesDataZKsyncOS(_previous, batches);
        vm.recordLogs();
        vm.prank(validator);
        ICommitter(_chain).commitBatchesSharedBridge(_chain, from, to, data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        batch.batchNumber = batches[0].batchNumber;
        batch.batchHash = batches[0].newStateCommitment;
        bool foundCommit;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == _chain && logs[i].topics[0] == ICommitter.BlockCommit.selector) {
                batch.commitment = logs[i].topics[3];
                foundCommit = true;
            }
        }
        assertTrue(foundCommit, "batch commitment event");
        assertEq(IGetters(_chain).getTotalBatchesCommitted(), batch.batchNumber);
    }

    function _proofData(
        IExecutor.StoredBatchInfo memory _previous,
        IExecutor.StoredBatchInfo memory _batch,
        uint256 _mode
    ) internal pure returns (bytes memory data) {
        IExecutor.StoredBatchInfo[] memory batches = new IExecutor.StoredBatchInfo[](1);
        batches[0] = _batch;
        uint256[] memory proof;
        if (_mode == ZKSYNC_OS_PLONK_VERIFICATION_TYPE) {
            proof = new uint256[](ZKSYNC_OS_PROOF_METADATA_LENGTH);
            proof[0] = ZKSYNC_OS_PLONK_VERIFICATION_TYPE;
        } else if (
            _mode == ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE ||
            _mode == ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE
        ) {
            // `[type, 0, zisk (type 9 only), airbender v3]`, the Airbender v3 section bare metadata.
            uint256 ziskLength = _mode == ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE
                ? ZISK_SNARK_PROOF_LENGTH
                : 0;
            proof = new uint256[](2 + ziskLength + ZKSYNC_OS_PROOF_METADATA_LENGTH);
            proof[0] = _mode;
            proof[proof.length - ZKSYNC_OS_PROOF_METADATA_LENGTH] = ZKSYNC_OS_PLONK_VERIFICATION_TYPE;
        } else {
            // Both ZKsync OS sections are bare metadata: their sub-verifiers are mocked.
            uint256 ziskLength = _mode == ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE
                ? ZISK_SNARK_PROOF_LENGTH
                : 0;
            proof = new uint256[](3 + ZKSYNC_OS_PROOF_METADATA_LENGTH + ziskLength + ZKSYNC_OS_PROOF_METADATA_LENGTH);
            proof[0] = _mode;
            proof[2] = ZKSYNC_OS_PROOF_METADATA_LENGTH;
            proof[3] = ZKSYNC_OS_PLONK_VERIFICATION_TYPE;
            proof[proof.length - ZKSYNC_OS_PROOF_METADATA_LENGTH] = ZKSYNC_OS_PLONK_VERIFICATION_TYPE;
        }
        (, , data) = Utils.encodeProveBatchesData(_previous, batches, proof);
    }

    function _prove(
        address _chain,
        IExecutor.StoredBatchInfo memory _previous,
        IExecutor.StoredBatchInfo memory _batch
    ) internal {
        _proveWith(_chain, _previous, _batch, IGetters(_chain).getProofMode());
    }

    function _proveWith(
        address _chain,
        IExecutor.StoredBatchInfo memory _previous,
        IExecutor.StoredBatchInfo memory _batch,
        uint256 _mode
    ) internal {
        bytes memory data = _proofData(_previous, _batch, _mode);
        vm.expectEmit(true, true, false, true, _chain);
        emit IExecutor.BlocksVerification(_previous.batchNumber, _batch.batchNumber);
        vm.prank(validator);
        IExecutor(_chain).proveBatchesSharedBridge(_chain, _batch.batchNumber, _batch.batchNumber, data);
        assertEq(IGetters(_chain).getTotalBatchesVerified(), _batch.batchNumber);
    }

    function _expectZiskFailure(
        address _chain,
        IExecutor.StoredBatchInfo memory _previous,
        IExecutor.StoredBatchInfo memory _batch
    ) internal {
        bytes memory data = _proofData(_previous, _batch, IGetters(_chain).getProofMode());
        vm.prank(validator);
        vm.expectRevert(ZiskVerificationFailed.selector);
        IExecutor(_chain).proveBatchesSharedBridge(_chain, _batch.batchNumber, _batch.batchNumber, data);
        assertEq(IGetters(_chain).getTotalBatchesVerified(), _previous.batchNumber);
    }
}
