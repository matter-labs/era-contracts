// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";
import {PermissionlessValidator} from "contracts/state-transition/validators/PermissionlessValidator.sol";
import {AirbenderV3VerifierNotSet, NotAZKChain, Reentrancy} from "contracts/common/L1ContractErrors.sol";
import {DummyBridgehub} from "contracts/dev-contracts/test/DummyBridgehub.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {ICommitter} from "contracts/state-transition/chain-interfaces/ICommitter.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {EraMultiProofVerifier} from "contracts/state-transition/verifiers/EraMultiProofVerifier.sol";
import {EraAirbenderV3Verifier} from "contracts/state-transition/verifiers/EraAirbenderV3Verifier.sol";
import {
    EraAirbenderV3VerifierHarness,
    StatementReporter
} from "../state-transition/verifiers/EraAirbenderV3Verifier.t.sol";
import {ExecutorMock} from "./ExecutorMock.sol";
import {ReentrantExecutorMock} from "./ReentrantExecutorMock.sol";

contract PermissionlessValidatorTest is Test {
    PermissionlessValidator internal validator;
    ExecutorMock internal executor;
    DummyBridgehub internal bridgehub;
    address internal proxyAdmin = makeAddr("proxyAdmin");

    function setUp() public {
        bridgehub = new DummyBridgehub();
        PermissionlessValidator implementation = new PermissionlessValidator(address(bridgehub));
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(implementation),
            proxyAdmin,
            abi.encodeCall(PermissionlessValidator.initialize, ())
        );
        validator = PermissionlessValidator(address(proxy));
        executor = new ExecutorMock();
    }

    function test_settleBatchesSharedBridge_commitsProvesAndExecutes() public {
        uint256 processFrom = 3;
        uint256 processTo = 7;
        bytes memory commitData = abi.encode("commit", uint256(11));
        bytes memory proveData = abi.encode("prove", uint256(12));
        bytes memory executeData = abi.encode("execute", uint256(13));

        validator.settleBatchesSharedBridge(
            address(executor),
            processFrom,
            processTo,
            commitData,
            proveData,
            executeData
        );

        assertEq(executor.callIndex(), 3);

        assertEq(executor.commitChainAddress(), address(executor));
        assertEq(executor.commitProcessFrom(), processFrom);
        assertEq(executor.commitProcessTo(), processTo);
        assertEq(executor.commitData(), commitData);

        assertEq(executor.proveChainAddress(), address(executor));
        assertEq(executor.proveProcessFrom(), processFrom);
        assertEq(executor.proveProcessTo(), processTo);
        assertEq(executor.proveData(), proveData);

        assertEq(executor.executeChainAddress(), address(executor));
        assertEq(executor.executeProcessFrom(), processFrom);
        assertEq(executor.executeProcessTo(), processTo);
        assertEq(executor.executeData(), executeData);
    }

    function test_settleBatchesSharedBridge_revertsOnReentrancy() public {
        ReentrantExecutorMock reentrantExecutor = new ReentrantExecutorMock(validator);

        uint256 processFrom = 1;
        uint256 processTo = 2;
        bytes memory commitData = hex"aa";
        bytes memory proveData = hex"bb";
        bytes memory executeData = hex"cc";

        reentrantExecutor.setReenterPayload(proveData, executeData);

        vm.expectRevert(Reentrancy.selector);
        validator.settleBatchesSharedBridge(
            address(reentrantExecutor),
            processFrom,
            processTo,
            commitData,
            proveData,
            executeData
        );
    }

    // ============ settleBatchesWithAirbenderV3Proof ============
    // `ExecutorMock` stands in for the chain; its getters are mocked. The adapter's `GkrWhirVerifier` is a
    // `StatementReporter`: `EraAirbenderV3VerifierTest` covers the real proof.

    uint256 internal constant CHAIN_ID = 270;
    bytes32 internal constant CHAIN_HASH = keccak256("eravm chain");
    bytes32 internal constant PUBLIC_INPUT = keccak256("prev airbender commitment || airbender commitment");

    function test_settleWithAirbenderV3Proof_recordsThenSettles() public {
        EraAirbenderV3Verifier adapter = _registerChainWithAdapter();

        validator.settleBatchesWithAirbenderV3Proof(
            address(executor),
            3,
            7,
            hex"aa",
            hex"bb",
            hex"cc",
            abi.encode(PUBLIC_INPUT, CHAIN_HASH)
        );

        assertTrue(adapter.isVerified(PUBLIC_INPUT));
        assertEq(executor.callIndex(), 3);
        assertEq(executor.proveData(), hex"bb");
    }

    function test_settleWithAirbenderV3Proof_revertsForAnUnregisteredChain() public {
        EraAirbenderV3Verifier adapter = _registerChainWithAdapter();
        bridgehub.setZKChain(CHAIN_ID, makeAddr("anotherChain"));

        vm.expectRevert(abi.encodeWithSelector(NotAZKChain.selector, address(executor)));
        validator.settleBatchesWithAirbenderV3Proof(
            address(executor),
            3,
            7,
            hex"aa",
            hex"bb",
            hex"cc",
            abi.encode(PUBLIC_INPUT, CHAIN_HASH)
        );
        assertFalse(adapter.isVerified(PUBLIC_INPUT));
    }

    /// A chain not in priority mode rejects the commit from this contract; the record is reverted with it.
    function test_settleWithAirbenderV3Proof_revertsTheRecordWhenSettlementFails() public {
        EraAirbenderV3Verifier adapter = _registerChainWithAdapter();
        vm.mockCallRevert(
            address(executor),
            abi.encodeWithSelector(ICommitter.commitBatchesSharedBridge.selector),
            "not in priority mode"
        );

        vm.expectRevert("not in priority mode");
        validator.settleBatchesWithAirbenderV3Proof(
            address(executor),
            3,
            7,
            hex"aa",
            hex"bb",
            hex"cc",
            abi.encode(PUBLIC_INPUT, CHAIN_HASH)
        );
        assertFalse(adapter.isVerified(PUBLIC_INPUT));
    }

    function test_settleWithAirbenderV3Proof_revertsWithoutAnAirbenderVerifier() public {
        _registerChain(new EraMultiProofVerifier(IVerifier(makeAddr("boojum")), IVerifier(address(0))));

        vm.expectRevert(abi.encodeWithSelector(AirbenderV3VerifierNotSet.selector, address(executor)));
        validator.settleBatchesWithAirbenderV3Proof(
            address(executor),
            3,
            7,
            hex"aa",
            hex"bb",
            hex"cc",
            abi.encode(PUBLIC_INPUT, CHAIN_HASH)
        );
    }

    function _registerChainWithAdapter() internal returns (EraAirbenderV3Verifier adapter) {
        bytes32[3] memory accepted;
        accepted[0] = CHAIN_HASH;
        adapter = new EraAirbenderV3VerifierHarness(
            type(StatementReporter).creationCode,
            address(0),
            bytes32(0),
            0,
            makeAddr("validatorTimelock"),
            address(validator),
            accepted
        );
        _registerChain(new EraMultiProofVerifier(IVerifier(makeAddr("boojum")), adapter));
    }

    function _registerChain(EraMultiProofVerifier _verifier) internal {
        vm.mockCall(address(executor), abi.encodeCall(IGetters.getChainId, ()), abi.encode(CHAIN_ID));
        vm.mockCall(address(executor), abi.encodeCall(IGetters.getVerifier, ()), abi.encode(address(_verifier)));
        bridgehub.setZKChain(CHAIN_ID, address(executor));
    }
}
