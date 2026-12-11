// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {ValidatorTimelock} from "contracts/state-transition/validators/ValidatorTimelock.sol";
import {EraMultisigValidator} from "contracts/state-transition/validators/EraMultisigValidator.sol";
import {EraAirbenderV3Verifier} from "contracts/state-transition/verifiers/EraAirbenderV3Verifier.sol";
import {EraMultiProofVerifier} from "contracts/state-transition/verifiers/EraMultiProofVerifier.sol";
import {EraVerifierFflonk} from "contracts/state-transition/verifiers/EraVerifierFflonk.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {IEraAirbenderV3Verifier} from "contracts/state-transition/chain-interfaces/IEraAirbenderV3Verifier.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {DummyBridgehub} from "contracts/dev-contracts/test/DummyBridgehub.sol";
import {
    AggregateNotVerified,
    AirbenderV3VerifierNotSet,
    RoleAccessDenied,
    TooFewAggregatedBatches
} from "contracts/common/L1ContractErrors.sol";
import {
    EraAirbenderV3AggregatingHarness,
    StatementReporter
} from "../state-transition/verifiers/EraAirbenderV3Verifier.t.sol";

/// @notice `recordAirbenderV3AggregatedBatches` through a real `ValidatorTimelock` and `EraMultisigValidator` into an
/// adapter whose `GkrWhirVerifier` is a `StatementReporter`: no aggregator program exists yet, see
/// `EraAirbenderV3VerifierAggregatedTest`. The chain diamonds are mocked: the timelock only reads their admin, chain id
/// and verifier.
contract RecordAirbenderV3AggregatedBatchesTest is Test {
    string internal constant VERIFIER_ARTIFACT = "contracts/vendor/airbender-v3/verifier.json";
    string internal constant SETUP_MANIFEST = "contracts/vendor/airbender-v3/setup.json";
    string internal constant PROOF_FIXTURE =
        "test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex";
    bytes32 internal constant FIXTURE_CHAIN_HASH = 0x612e1b71d97566bba4acdf70c0f59894960cc92b1c96d0e370d241f91928524b;
    bytes32 internal constant AGGREGATED_CHAIN_HASH = keccak256("aggregator program");
    uint256 internal constant CHAIN_ID = 1;
    uint256 internal constant OTHER_CHAIN_ID = 2;
    /// @dev ERC-1967's implementation slot.
    bytes32 internal constant IMPLEMENTATION_SLOT = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);

    DummyBridgehub internal bridgehub;
    ValidatorTimelock internal timelock;
    EraAirbenderV3Verifier internal adapter;
    EraMultiProofVerifier internal chainVerifier;
    address internal owner = makeAddr("owner");
    address internal prover = makeAddr("prover");
    address internal chain = makeAddr("chain");
    /// @dev Another chain of the same CTM, sharing its timelock and verifier, with its own admin.
    address internal otherChain = makeAddr("otherChain");
    address internal otherAdmin = makeAddr("otherAdmin");

    function setUp() public {
        bridgehub = new DummyBridgehub();
        vm.mockCall(chain, abi.encodeCall(IGetters.getAdmin, ()), abi.encode(owner));
        vm.mockCall(chain, abi.encodeCall(IGetters.getChainId, ()), abi.encode(CHAIN_ID));
        bridgehub.setZKChain(CHAIN_ID, chain);
        vm.mockCall(otherChain, abi.encodeCall(IGetters.getAdmin, ()), abi.encode(otherAdmin));
        vm.mockCall(otherChain, abi.encodeCall(IGetters.getChainId, ()), abi.encode(OTHER_CHAIN_ID));
        // `DummyBridgehub` holds a single chain, so the second one is registered by mocking its lookup.
        vm.mockCall(
            address(bridgehub),
            abi.encodeCall(DummyBridgehub.getZKChain, (OTHER_CHAIN_ID)),
            abi.encode(otherChain)
        );

        timelock = ValidatorTimelock(_deployTimelock());
        vm.prank(owner);
        timelock.addValidatorForChainId(CHAIN_ID, prover);

        bytes32[3] memory accepted;
        bytes32[3] memory acceptedAggregated;
        acceptedAggregated[0] = AGGREGATED_CHAIN_HASH;
        adapter = new EraAirbenderV3AggregatingHarness(
            type(StatementReporter).creationCode,
            address(0),
            bytes32(0),
            0,
            address(timelock),
            accepted,
            acceptedAggregated
        );
        _setChainVerifier(new EraMultiProofVerifier(IVerifier(address(new EraVerifierFflonk())), adapter));
    }

    function test_proverRecordsTheBatchesInTheChainsAdapter() public {
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 3);
        bytes32 aggregate = _verifyAggregate(batchPublicInputs);

        vm.expectEmit(address(adapter));
        emit EraAirbenderV3Verifier.MarkedVerifiedAggregatedBatches(chain, aggregate, 3);
        vm.prank(prover);
        timelock.recordAirbenderV3AggregatedBatches(chain, batchPublicInputs);

        for (uint256 i = 0; i < batchPublicInputs.length; ++i) {
            assertTrue(adapter.isVerified(chain, batchPublicInputs[i]));
            assertFalse(adapter.isVerified(otherChain, batchPublicInputs[i]));
        }
    }

    /// Another chain's admin can make itself a prover of its own chain on the shared timelock, but it records for its
    /// own chain only, and cannot record for this chain.
    function test_anotherChainsProverCannotRecordForThisChain() public {
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 2);
        _verifyAggregate(batchPublicInputs);
        address otherProver = makeAddr("otherProver");
        vm.prank(otherAdmin);
        timelock.addValidatorForChainId(OTHER_CHAIN_ID, otherProver);
        bytes32 proverRole = timelock.PROVER_ROLE();

        vm.prank(otherProver);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chain, proverRole, otherProver));
        timelock.recordAirbenderV3AggregatedBatches(chain, batchPublicInputs);

        vm.prank(otherProver);
        timelock.recordAirbenderV3AggregatedBatches(otherChain, batchPublicInputs);
        assertTrue(adapter.isVerified(otherChain, batchPublicInputs[0]));
        assertFalse(adapter.isVerified(chain, batchPublicInputs[0]));
    }

    function test_revertsForANonProver() public {
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 2);
        _verifyAggregate(batchPublicInputs);
        address stranger = makeAddr("stranger");
        bytes32 proverRole = timelock.PROVER_ROLE();

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chain, proverRole, stranger));
        timelock.recordAirbenderV3AggregatedBatches(chain, batchPublicInputs);
        assertFalse(adapter.isVerified(chain, batchPublicInputs[0]));
    }

    function test_bubblesTheAdaptersRevert() public {
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 2);
        vm.prank(prover);
        vm.expectRevert(abi.encodeWithSelector(AggregateNotVerified.selector, _aggregate(batchPublicInputs)));
        timelock.recordAirbenderV3AggregatedBatches(chain, batchPublicInputs);

        bytes32[] memory one = _batchPublicInputs(0, 1);
        _verifyAggregate(one);
        vm.prank(prover);
        vm.expectRevert(abi.encodeWithSelector(TooFewAggregatedBatches.selector, 1));
        timelock.recordAirbenderV3AggregatedBatches(chain, one);
        assertFalse(adapter.isVerified(chain, one[0]));
    }

    function test_revertsWithoutAnAirbenderVerifier() public {
        _setChainVerifier(
            new EraMultiProofVerifier(IVerifier(address(new EraVerifierFflonk())), IEraAirbenderV3Verifier(address(0)))
        );

        vm.prank(prover);
        vm.expectRevert(abi.encodeWithSelector(AirbenderV3VerifierNotSet.selector, chain));
        timelock.recordAirbenderV3AggregatedBatches(chain, _batchPublicInputs(0, 2));
    }

    /// The operator calls `EraMultisigValidator`, which forwards to the downstream timelock.
    function test_multisigValidatorForwardsToTheTimelock() public {
        EraMultisigValidator multisig = _multisigInFrontOfTheTimelock();
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 2);
        _verifyAggregate(batchPublicInputs);

        vm.prank(prover);
        multisig.recordAirbenderV3AggregatedBatches(chain, batchPublicInputs);
        assertTrue(adapter.isVerified(chain, batchPublicInputs[0]));
        assertTrue(adapter.isVerified(chain, batchPublicInputs[1]));
    }

    function test_multisigValidatorRevertsForANonProver() public {
        EraMultisigValidator multisig = EraMultisigValidator(_deployMultisig(address(timelock)));
        address stranger = makeAddr("stranger");
        bytes32 proverRole = multisig.PROVER_ROLE();

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chain, proverRole, stranger));
        multisig.recordAirbenderV3AggregatedBatches(chain, _batchPublicInputs(0, 2));
    }

    /// Transaction 2 through the timelock, and through `EraMultisigValidator` in front of it, for 2, 10 and 100
    /// batches. Forge counts a call from the test like a transaction: 21,000, its calldata and its execution.
    function test_gas_recordAggregatedBatches() public {
        EraMultisigValidator multisig = _multisigInFrontOfTheTimelock();
        uint256[3] memory counts = [uint256(2), 10, 100];
        for (uint256 i = 0; i < counts.length; ++i) {
            bytes32[] memory throughTimelock = _batchPublicInputs(1000 * (i + 1), counts[i]);
            bytes32[] memory throughMultisig = _batchPublicInputs(1000 * (i + 1) + 500, counts[i]);
            _verifyAggregate(throughTimelock);
            _verifyAggregate(throughMultisig);
            _coolAll(multisig);
            vm.prank(prover);
            timelock.recordAirbenderV3AggregatedBatches(chain, throughTimelock);
            emit log_named_uint(
                string.concat("tx2 through ValidatorTimelock, batches: ", vm.toString(counts[i])),
                vm.lastCallGas().gasTotalUsed
            );
            _coolAll(multisig);
            vm.prank(prover);
            multisig.recordAirbenderV3AggregatedBatches(chain, throughMultisig);
            emit log_named_uint(
                string.concat("tx2 through EraMultisigValidator, batches: ", vm.toString(counts[i])),
                vm.lastCallGas().gasTotalUsed
            );
        }
    }

    /// Why an aggregated proof goes to `GkrWhirVerifier` directly: the same real proof costs this much more submitted
    /// through the timelock and the adapter, which copy it to memory and forward it.
    function test_gas_directVerifierCallAgainstTheTimelockPath() public {
        string memory manifest = vm.readFile(SETUP_MANIFEST);
        bytes memory setupInitCode = vm.parseJsonBytes(manifest, ".contract.initcode");
        address setupData;
        assembly {
            setupData := create(0, add(setupInitCode, 0x20), mload(setupInitCode))
        }
        bytes32 setupRuntimeHash = vm.parseJsonBytes32(manifest, ".contract.runtime_hash");
        uint32 finalPc = uint32(vm.parseJsonUint(manifest, ".final_pc"));
        bytes memory creationCode = vm.parseJsonBytes(vm.readFile(VERIFIER_ARTIFACT), ".creation_code");
        bytes memory proofBytes = vm.parseBytes(string.concat("0x", vm.readFile(PROOF_FIXTURE)));
        bytes32[3] memory none;
        bytes32[3] memory fixture;
        fixture[0] = FIXTURE_CHAIN_HASH;

        // The fixture's chain hash as an aggregated one: transaction 1 of the aggregated flow.
        EraAirbenderV3Verifier aggregating = new EraAirbenderV3AggregatingHarness(
            creationCode,
            setupData,
            setupRuntimeHash,
            finalPc,
            address(timelock),
            none,
            fixture
        );
        address verifier = aggregating.GKR_WHIR_VERIFIER();
        vm.cool(address(aggregating));
        vm.cool(verifier);
        vm.cool(setupData);
        (bool success, ) = verifier.call(proofBytes);
        assertTrue(success);
        uint256 direct = vm.lastCallGas().gasTotalUsed;

        // The fixture's chain hash as a single-batch one, submitted through the timelock.
        EraAirbenderV3Verifier single = new EraAirbenderV3AggregatingHarness(
            creationCode,
            setupData,
            setupRuntimeHash,
            finalPc,
            address(timelock),
            fixture,
            none
        );
        _setChainVerifier(new EraMultiProofVerifier(IVerifier(address(new EraVerifierFflonk())), single));
        _coolAll(EraMultisigValidator(address(0)));
        vm.cool(address(single));
        vm.cool(single.GKR_WHIR_VERIFIER());
        vm.cool(setupData);
        vm.prank(prover);
        timelock.submitAirbenderV3Proof(chain, proofBytes);
        uint256 throughTimelock = vm.lastCallGas().gasTotalUsed;

        emit log_named_uint("tx1: aggregated proof sent to GkrWhirVerifier directly", direct);
        emit log_named_uint("the same proof through ValidatorTimelock.submitAirbenderV3Proof", throughTimelock);
        emit log_named_uint("saved by the direct call", throughTimelock - direct);
        assertLt(direct, throughTimelock);
    }

    function _multisigInFrontOfTheTimelock() internal returns (EraMultisigValidator multisig) {
        multisig = EraMultisigValidator(_deployMultisig(address(timelock)));
        vm.startPrank(owner);
        multisig.addValidatorForChainId(CHAIN_ID, prover);
        timelock.grantRole(chain, timelock.PROVER_ROLE(), address(multisig));
        vm.stopPrank();
    }

    /// @dev Transaction 1: the prover sends the aggregated proof to `GkrWhirVerifier` directly.
    function _verifyAggregate(bytes32[] memory _batchPublicInputs) internal returns (bytes32 aggregate) {
        aggregate = _aggregate(_batchPublicInputs);
        (bool success, ) = adapter.GKR_WHIR_VERIFIER().call(abi.encode(aggregate, AGGREGATED_CHAIN_HASH));
        assertTrue(success);
        assertTrue(adapter.isAggregateVerified(aggregate));
    }

    function _aggregate(bytes32[] memory _batchPublicInputs) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(_batchPublicInputs));
    }

    function _batchPublicInputs(uint256 _first, uint256 _count) internal pure returns (bytes32[] memory inputs) {
        inputs = new bytes32[](_count);
        for (uint256 i = 0; i < _count; ++i) {
            inputs[i] = keccak256(abi.encode("batch", _first + i));
        }
    }

    /// @dev Each measured call is a transaction of its own: every account it touches starts cold.
    function _coolAll(EraMultisigValidator _multisig) internal {
        _coolProxy(address(timelock));
        vm.cool(address(adapter));
        vm.cool(address(chainVerifier));
        vm.cool(chain);
        if (address(_multisig) != address(0)) {
            _coolProxy(address(_multisig));
        }
    }

    function _coolProxy(address _proxy) internal {
        vm.cool(_proxy);
        vm.cool(address(uint160(uint256(vm.load(_proxy, IMPLEMENTATION_SLOT)))));
    }

    /// @dev Both chains are on the same CTM, so they share its verifier.
    function _setChainVerifier(EraMultiProofVerifier _verifier) internal {
        chainVerifier = _verifier;
        vm.mockCall(chain, abi.encodeCall(IGetters.getVerifier, ()), abi.encode(address(_verifier)));
        vm.mockCall(otherChain, abi.encodeCall(IGetters.getVerifier, ()), abi.encode(address(_verifier)));
    }

    function _deployTimelock() internal returns (address) {
        return
            address(
                new TransparentUpgradeableProxy(
                    address(new ValidatorTimelock(address(bridgehub))),
                    address(new ProxyAdmin()),
                    abi.encodeCall(ValidatorTimelock.initialize, (owner, 0))
                )
            );
    }

    function _deployMultisig(address _downstream) internal returns (address) {
        return
            address(
                new TransparentUpgradeableProxy(
                    address(new EraMultisigValidator(address(bridgehub))),
                    address(new ProxyAdmin()),
                    abi.encodeWithSignature("initialize(address,uint32,address)", owner, uint32(0), _downstream)
                )
            );
    }
}
