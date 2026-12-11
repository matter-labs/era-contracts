// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {EraAirbenderV3Verifier} from "contracts/state-transition/verifiers/EraAirbenderV3Verifier.sol";
import {IVerificationRegistry} from "contracts/vendor/airbender-v3/IVerificationRegistry.sol";
import {DeployFailed, UnacceptedChainHash, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {
    ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_0,
    ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_1,
    ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_2
} from "contracts/state-transition/verifiers/EraAirbenderV3ChainHashes.sol";

/// @notice Accepts the chain hashes it is constructed with instead of the production ones, so that upstream's fixture,
/// a proof of another program, can be recorded.
contract EraAirbenderV3VerifierHarness is EraAirbenderV3Verifier {
    bytes32[3] internal accepted;

    /// @dev `_accepted` is stored while the base constructor's arguments are evaluated, before the base constructor
    /// reads it for the verification key hash.
    constructor(
        bytes memory _gkrWhirVerifierCreationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc,
        address _validatorTimelock,
        bytes32[3] memory _accepted
    )
        EraAirbenderV3Verifier(
            _storeAccepted(_gkrWhirVerifierCreationCode, _accepted),
            _setupData,
            _setupRuntimeHash,
            _finalPc,
            _validatorTimelock
        )
    {}

    function _acceptedChainHashes() internal view override returns (bytes32[3] memory) {
        return accepted;
    }

    function _storeAccepted(bytes memory _creationCode, bytes32[3] memory _accepted) private returns (bytes memory) {
        accepted = _accepted;
        return _creationCode;
    }
}

/// @notice Also accepts the aggregated chain hashes it is constructed with instead of the production ones.
contract EraAirbenderV3AggregatingHarness is EraAirbenderV3VerifierHarness {
    bytes32[3] internal acceptedAggregated;

    /// @dev `_acceptedAggregated` is stored while the base constructors' arguments are evaluated, like `_accepted`.
    constructor(
        bytes memory _gkrWhirVerifierCreationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc,
        address _validatorTimelock,
        bytes32[3] memory _accepted,
        bytes32[3] memory _acceptedAggregated
    )
        EraAirbenderV3VerifierHarness(
            _storeAcceptedAggregated(_gkrWhirVerifierCreationCode, _acceptedAggregated),
            _setupData,
            _setupRuntimeHash,
            _finalPc,
            _validatorTimelock,
            _accepted
        )
    {}

    function _acceptedAggregatedChainHashes() internal view override returns (bytes32[3] memory) {
        return acceptedAggregated;
    }

    function _storeAcceptedAggregated(
        bytes memory _creationCode,
        bytes32[3] memory _acceptedAggregated
    ) private returns (bytes memory) {
        acceptedAggregated = _acceptedAggregated;
        return _creationCode;
    }
}

/// @notice Deploys an adapter with CREATE2 from its own address, standing in for another network's deployer.
contract EraAdapterDeployer {
    function deploy(
        bytes32 _salt,
        bytes memory _creationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc
    ) external returns (EraAirbenderV3Verifier) {
        return
            new EraAirbenderV3Verifier{salt: _salt}(_creationCode, _setupData, _setupRuntimeHash, _finalPc, msg.sender);
    }
}

/// @notice Stands in for `GkrWhirVerifier` without a proof: treats its calldata as the verified
/// `abi.encode(publicInput, chainHash)`, reports it to its registry (the first constructor argument) and returns it, as
/// `GkrWhirVerifier` does for a statement it verified.
contract StatementReporter {
    IVerificationRegistry internal immutable REGISTRY;

    constructor(address _registry, address, bytes32, uint32) {
        REGISTRY = IVerificationRegistry(_registry);
    }

    fallback(bytes calldata _statement) external returns (bytes memory) {
        (bytes32 publicInput, bytes32 chainHash) = abi.decode(_statement, (bytes32, bytes32));
        REGISTRY.markVerified(publicInput, chainHash);
        return _statement;
    }
}

/// @notice Stand-in creation codes for the verification key hash tests: they deploy without checking the setup.
contract StandInVerifierA {
    function a() external pure returns (uint256) {
        return 1;
    }
}

contract StandInVerifierB {
    function b() external pure returns (uint256) {
        return 2;
    }
}

contract EraAirbenderV3VerifierTest is Test {
    /// @dev zksync-airbender v0.7.0-rc.1 (b18faac88d), vendored unmodified.
    string internal constant VERIFIER_ARTIFACT = "contracts/vendor/airbender-v3/verifier.json";
    string internal constant SETUP_MANIFEST = "contracts/vendor/airbender-v3/setup.json";
    /// @dev Pins of the vendored artifacts; a mismatch means an artifact changed and must be re-pinned with it.
    bytes32 internal constant RUNTIME_KECCAK256 = 0xacc5732cd1d1798d08c5ba43c3f47d91cfd715e5f18e898fe8c90ff53bafb4b1;
    bytes32 internal constant CREATION_CODE_KECCAK256 =
        0xc5c184d1ff651cb9947f96ea465f65fa97dbea9c9a816428b98cf482db0b5d62;
    uint256 internal constant RUNTIME_LENGTH = 20_389;
    bytes32 internal constant SETUP_INITCODE_KECCAK256 =
        0xafe46a6af4f5bd5cdce039cac01ae401793e8a385f9e28edc2a32fd7129a968a;
    bytes32 internal constant SETUP_RUNTIME_KECCAK256 =
        0x0e6b2c3178d3cbbefec96074e4ad3a4092c58dde7baa8e3ded4cc29b04012bf6;
    uint256 internal constant FINAL_PC = 278_032;
    /// @dev Runtime offsets of the immutables in constructor order (registry, setup data, setup runtime hash, final PC),
    /// from `verifier.json`'s `immutable_references`.
    uint256 internal constant REGISTRY_OFFSET = 11_208;
    uint256 internal constant SETUP_DATA_OFFSET = 16;
    uint256 internal constant SETUP_RUNTIME_HASH_OFFSET = 55;
    uint256 internal constant FINAL_PC_OFFSET = 145;
    /// @dev Upstream's `verifier_evm/debug_data/ethproofs_soundcalc/single_tx_calldata.hex` and the statement it proves,
    /// from `verified_mark.hex`.
    string internal constant PROOF_FIXTURE =
        "test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex";
    bytes32 internal constant FIXTURE_PUBLIC_INPUT = 0x9000000000000000000000000000000000000000000000000000000000000000;
    bytes32 internal constant FIXTURE_CHAIN_HASH = 0x612e1b71d97566bba4acdf70c0f59894960cc92b1c96d0e370d241f91928524b;
    uint256 internal constant EIP170_LIMIT = 24_576;
    uint256 internal constant EIP3860_LIMIT = 49_152;

    /// @dev This contract stands in for the `ValidatorTimelock`, the adapter's only submitter.
    address internal chain = makeAddr("chain");
    address internal otherChain = makeAddr("otherChain");
    address internal setupData;
    bytes32 internal setupRuntimeHash;
    uint32 internal finalPc;
    bytes internal proofBytes;
    /// @dev Accepts the fixture's chain hash.
    EraAirbenderV3Verifier internal adapter;
    address internal gkrWhirVerifier;

    function setUp() public {
        string memory manifest = vm.readFile(SETUP_MANIFEST);
        setupData = _create(vm.parseJsonBytes(manifest, ".contract.initcode"));
        setupRuntimeHash = vm.parseJsonBytes32(manifest, ".contract.runtime_hash");
        finalPc = uint32(vm.parseJsonUint(manifest, ".final_pc"));
        proofBytes = vm.parseBytes(string.concat("0x", vm.readFile(PROOF_FIXTURE)));
        adapter = _harness(_accepting(FIXTURE_CHAIN_HASH));
        gkrWhirVerifier = adapter.GKR_WHIR_VERIFIER();
    }

    // --- Pins and deployment ---

    function test_DeployedRuntimeMatchesThePin() public view {
        bytes memory code = gkrWhirVerifier.code;
        uint256[4] memory offsets = _immutableOffsets();
        for (uint256 i = 0; i < offsets.length; ++i) {
            uint256 offset = offsets[i];
            assembly {
                mstore(add(add(code, 0x20), offset), 0)
            }
        }
        assertEq(keccak256(code), RUNTIME_KECCAK256);
        assertEq(code.length, RUNTIME_LENGTH);
        assertLe(code.length, EIP170_LIMIT);
    }

    function test_CreationCodeMatchesThePin() public view {
        assertEq(keccak256(_verifierCreationCode()), CREATION_CODE_KECCAK256);
    }

    function test_SetupDataMatchesThePin() public view {
        string memory manifest = vm.readFile(SETUP_MANIFEST);
        assertEq(keccak256(vm.parseJsonBytes(manifest, ".contract.initcode")), SETUP_INITCODE_KECCAK256);
        assertEq(setupData.codehash, setupRuntimeHash);
        assertEq(setupRuntimeHash, SETUP_RUNTIME_KECCAK256);
        assertEq(uint256(finalPc), FINAL_PC);
        assertLe(setupData.code.length, EIP170_LIMIT);
    }

    function test_ImmutablesHoldTheConstructorArguments() public view {
        // `GkrWhirVerifier` keeps the final PC as a little-endian u32 in the word's high bytes.
        uint32 le = (finalPc << 24) | ((finalPc & 0xff00) << 8) | ((finalPc & 0xff0000) >> 8) | (finalPc >> 24);
        bytes32[4] memory expected = [
            bytes32(uint256(uint160(address(adapter)))),
            bytes32(uint256(uint160(setupData))),
            setupRuntimeHash,
            bytes32(bytes4(le))
        ];
        bytes memory code = gkrWhirVerifier.code;
        uint256[4] memory offsets = _immutableOffsets();
        for (uint256 i = 0; i < offsets.length; ++i) {
            uint256 offset = offsets[i];
            bytes32 value;
            assembly {
                value := mload(add(add(code, 0x20), offset))
            }
            assertEq(value, expected[i]);
        }
    }

    function test_AdapterDeploysTheVerifierAtItsCreate2Address() public view {
        bytes memory initCode = bytes.concat(
            _verifierCreationCode(),
            abi.encode(address(adapter), setupData, setupRuntimeHash, finalPc)
        );
        assertEq(gkrWhirVerifier, vm.computeCreate2Address(bytes32(0), keccak256(initCode), address(adapter)));
    }

    function test_AdapterInitCodeFitsEip3860() public view {
        bytes memory initCode = bytes.concat(
            type(EraAirbenderV3Verifier).creationCode,
            abi.encode(_verifierCreationCode(), setupData, setupRuntimeHash, finalPc, address(this))
        );
        assertLe(initCode.length, EIP3860_LIMIT);
        assertLe(address(adapter).code.length, EIP170_LIMIT);
    }

    function test_ConstructorRevertsWhenTheVerifierDeploymentFails() public {
        bytes memory creationCode = _verifierCreationCode();
        // `GkrWhirVerifier`'s constructor rejects a setup data contract whose code hash is not the given one.
        vm.expectRevert(DeployFailed.selector);
        new EraAirbenderV3Verifier(creationCode, setupData, keccak256("another setup"), finalPc, address(this));
        vm.expectRevert(DeployFailed.selector);
        new EraAirbenderV3Verifier("", setupData, setupRuntimeHash, finalPc, address(this));
    }

    // --- `submitProof` records the public input for the chain ---

    function test_SubmitProofRecordsThePublicInputForTheChain() public {
        assertFalse(adapter.isVerified(chain, FIXTURE_PUBLIC_INPUT));
        vm.expectEmit(address(adapter));
        emit EraAirbenderV3Verifier.MarkedVerified(chain, FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
        adapter.submitProof(chain, proofBytes);
        assertTrue(adapter.isVerified(chain, FIXTURE_PUBLIC_INPUT));
        assertFalse(adapter.isVerified(otherChain, FIXTURE_PUBLIC_INPUT), "records are per chain");
    }

    function testFuzz_SubmitProofRejectsAnyOtherCaller(address _caller) public {
        vm.assume(_caller != address(this));
        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, _caller));
        adapter.submitProof(chain, proofBytes);
        assertFalse(adapter.isVerified(chain, FIXTURE_PUBLIC_INPUT));
    }

    /// `GkrWhirVerifier` accepts calls from anyone and returns the statement it verified; `submitProof` records that
    /// return value, so a proof sent to it directly records nothing. Its report to `markVerified` records only a
    /// statement under an aggregated chain hash, which the fixture's is not.
    function test_DirectVerifierCallReturnsTheStatementAndRecordsNothing() public {
        (bool success, bytes memory returnData) = gkrWhirVerifier.call(proofBytes);
        assertTrue(success);
        assertEq(returnData, abi.encode(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH));
        assertFalse(adapter.isVerified(chain, FIXTURE_PUBLIC_INPUT));
        assertFalse(adapter.isVerified(address(this), FIXTURE_PUBLIC_INPUT));
        assertFalse(adapter.isAggregateVerified(FIXTURE_PUBLIC_INPUT));
    }

    /// Only `GKR_WHIR_VERIFIER` reports statements to `markVerified`.
    function testFuzz_MarkVerifiedRejectsAnyOtherCaller(address _caller, address _chainAddress) public {
        vm.assume(_caller != gkrWhirVerifier);
        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, _caller));
        adapter.markVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
        assertFalse(adapter.isVerified(_chainAddress, FIXTURE_PUBLIC_INPUT));
        assertFalse(adapter.isAggregateVerified(FIXTURE_PUBLIC_INPUT));
    }

    /// The real verifier's report reaches `markVerified` with enough gas to record an aggregated statement: an adapter
    /// that takes the fixture's chain hash as an aggregated one records the fixture's public input as an aggregate.
    function test_DirectVerifierCallRecordsAnAggregatedStatement() public {
        bytes32[3] memory none;
        EraAirbenderV3Verifier aggregating = new EraAirbenderV3AggregatingHarness(
            _verifierCreationCode(),
            setupData,
            setupRuntimeHash,
            finalPc,
            address(this),
            none,
            _accepting(FIXTURE_CHAIN_HASH)
        );
        vm.expectEmit(address(aggregating));
        emit EraAirbenderV3Verifier.MarkedVerifiedAggregate(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
        (bool success, ) = aggregating.GKR_WHIR_VERIFIER().call(proofBytes);
        assertTrue(success);
        assertTrue(aggregating.isAggregateVerified(FIXTURE_PUBLIC_INPUT));
        assertFalse(aggregating.isVerified(chain, FIXTURE_PUBLIC_INPUT), "an aggregate is not a batch record");

        // The aggregated chain hash is not a single-batch one: `submitProof` rejects the proof, reverting its report.
        EraAirbenderV3Verifier fresh = new EraAirbenderV3AggregatingHarness(
            _verifierCreationCode(),
            setupData,
            setupRuntimeHash,
            finalPc,
            address(this),
            none,
            _accepting(FIXTURE_CHAIN_HASH)
        );
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, FIXTURE_CHAIN_HASH));
        fresh.submitProof(chain, proofBytes);
        assertFalse(fresh.isAggregateVerified(FIXTURE_PUBLIC_INPUT));
        assertFalse(fresh.isVerified(chain, FIXTURE_PUBLIC_INPUT));
    }

    /// The extra cost of a direct aggregated proof's report, against the no-op report of any other proof, with the
    /// real verifier and proof. Both adapters read their accepted chain hashes from storage, so only the record and its
    /// event differ. Forge counts a call from the test like a transaction: 21,000, its calldata and its execution.
    function test_gas_AggregatedReportOverTheRealVerifier() public {
        bytes32[3] memory none;
        uint256 recording = _directCallGas(
            new EraAirbenderV3AggregatingHarness(
                _verifierCreationCode(),
                setupData,
                setupRuntimeHash,
                finalPc,
                address(this),
                none,
                _accepting(FIXTURE_CHAIN_HASH)
            )
        );
        uint256 ignoring = _directCallGas(
            new EraAirbenderV3AggregatingHarness(
                _verifierCreationCode(),
                setupData,
                setupRuntimeHash,
                finalPc,
                address(this),
                _accepting(FIXTURE_CHAIN_HASH),
                _accepting(keccak256("an aggregator program"))
            )
        );
        emit log_named_uint("GkrWhirVerifier direct call, report recorded as an aggregate", recording);
        emit log_named_uint("GkrWhirVerifier direct call, report ignored", ignoring);
        emit log_named_uint("extra cost of recording the aggregate", recording - ignoring);
        // A cold zero-to-nonzero SSTORE (22,100) and the event, with some slack.
        assertLt(recording - ignoring, 25_000);
    }

    function _directCallGas(EraAirbenderV3Verifier _adapter) internal returns (uint256) {
        address verifier = _adapter.GKR_WHIR_VERIFIER();
        vm.cool(address(_adapter));
        vm.cool(verifier);
        (bool success, ) = verifier.call(proofBytes);
        assertTrue(success);
        return vm.lastCallGas().gasTotalUsed;
    }

    function test_SubmitProofRevertsOnATamperedProof() public {
        bytes memory tampered = bytes.concat(proofBytes);
        tampered[tampered.length / 2] ^= 0x01;
        vm.expectRevert();
        adapter.submitProof(chain, tampered);
        assertFalse(adapter.isVerified(chain, FIXTURE_PUBLIC_INPUT));
    }

    function test_SubmitProofRevertsOnAnUnacceptedChainHash() public {
        EraAirbenderV3Verifier other = _harness(_accepting(keccak256("another program")));
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, FIXTURE_CHAIN_HASH));
        other.submitProof(chain, proofBytes);
        assertFalse(other.isVerified(chain, FIXTURE_PUBLIC_INPUT));
    }

    function testFuzz_RejectsAnUnacceptedChainHash(bytes32 _chainHash) public {
        vm.assume(_chainHash != FIXTURE_CHAIN_HASH);
        EraAirbenderV3Verifier reporting = _reportingHarness(_accepting(FIXTURE_CHAIN_HASH));
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, _chainHash));
        reporting.submitProof(chain, abi.encode(FIXTURE_PUBLIC_INPUT, _chainHash));
        assertFalse(reporting.isVerified(chain, FIXTURE_PUBLIC_INPUT));
    }

    /// The other two accepted slots are zero, which must still accept nothing.
    function test_RejectsTheZeroChainHash() public {
        EraAirbenderV3Verifier reporting = _reportingHarness(_accepting(FIXTURE_CHAIN_HASH));
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, bytes32(0)));
        reporting.submitProof(chain, abi.encode(FIXTURE_PUBLIC_INPUT, bytes32(0)));
        assertFalse(reporting.isVerified(chain, FIXTURE_PUBLIC_INPUT));
    }

    function test_RecordsOfAnotherAdapterDoNotCount() public {
        EraAirbenderV3Verifier other = _harness(_accepting(FIXTURE_CHAIN_HASH));
        other.submitProof(chain, proofBytes);
        assertTrue(other.isVerified(chain, FIXTURE_PUBLIC_INPUT));
        assertFalse(adapter.isVerified(chain, FIXTURE_PUBLIC_INPUT));
    }

    /// The production adapter accepts the EraVM program's chains only, not upstream's test program.
    function test_ProductionAdapterRejectsAnotherProgram() public {
        EraAirbenderV3Verifier production = _production();
        // eravm-airbender-verifier-v31.7.0-alpha.3, `l1-chain-hashes --zk-compression-exit`.
        assertEq(production.CHAIN_HASH_0(), 0x378fe8c6bd2f1e90ff0ff042274cb750a68e92cb143fae9669c96268e82b81a3);
        assertEq(production.CHAIN_HASH_1(), 0x0a8bb0dafe77d5b93404119bd0e84304237bf74c27ac14a049d6a88741cdb1b2);
        assertEq(production.CHAIN_HASH_2(), 0xbb92347f5020604a19f69265a7c3ff8e9bef415dfb9b12962c1c8e88d7ab605f);
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, FIXTURE_CHAIN_HASH));
        production.submitProof(chain, proofBytes);
        assertFalse(production.isVerified(chain, FIXTURE_PUBLIC_INPUT));
    }

    /// The production chain hashes, without the harness override, over a `StatementReporter`.
    function test_ProductionAdapterAcceptsEachOfItsChainHashes() public {
        EraAirbenderV3Verifier production = new EraAirbenderV3Verifier(
            type(StatementReporter).creationCode,
            setupData,
            setupRuntimeHash,
            finalPc,
            address(this)
        );
        bytes32[3] memory chainHashes = [
            production.CHAIN_HASH_0(),
            production.CHAIN_HASH_1(),
            production.CHAIN_HASH_2()
        ];
        for (uint256 i = 0; i < chainHashes.length; ++i) {
            bytes32 publicInput = keccak256(abi.encode("batch", i));
            production.submitProof(chain, abi.encode(publicInput, chainHashes[i]));
            assertTrue(production.isVerified(chain, publicInput));
        }
    }

    function test_AcceptsEveryAcceptedChainHash() public {
        bytes32[3] memory pins = [keccak256("0"), keccak256("1"), keccak256("2+")];
        EraAirbenderV3Verifier verifier = _reportingHarness(pins);
        for (uint256 i = 0; i < pins.length; ++i) {
            bytes32 publicInput = keccak256(abi.encode("batch", i));
            assertFalse(verifier.isVerified(chain, publicInput), "not recorded yet");
            vm.expectEmit(address(verifier));
            emit EraAirbenderV3Verifier.MarkedVerified(chain, publicInput, pins[i]);
            verifier.submitProof(chain, abi.encode(publicInput, pins[i]));
            assertTrue(verifier.isVerified(chain, publicInput));
        }
    }

    // --- Verification key hash ---

    function test_VerificationKeyHashIsTheDocumentedPreimage() public {
        // The harness keeps the production aggregated chain hashes.
        bytes memory preimage = abi.encodePacked(
            CREATION_CODE_KECCAK256,
            SETUP_RUNTIME_KECCAK256,
            uint32(FINAL_PC),
            _accepting(FIXTURE_CHAIN_HASH),
            _productionAggregatedChainHashes()
        );
        assertEq(preimage.length, 260);
        assertEq(adapter.verificationKeyHash(), keccak256(preimage));

        EraAirbenderV3Verifier production = _production();
        bytes32[3] memory productionChainHashes = [
            production.CHAIN_HASH_0(),
            production.CHAIN_HASH_1(),
            production.CHAIN_HASH_2()
        ];
        assertEq(
            production.verificationKeyHash(),
            keccak256(
                abi.encodePacked(
                    CREATION_CODE_KECCAK256,
                    SETUP_RUNTIME_KECCAK256,
                    uint32(FINAL_PC),
                    productionChainHashes,
                    _productionAggregatedChainHashes()
                )
            )
        );
    }

    /// Different deployers, salts, submitters and setup data addresses give verifiers with different code hashes (their
    /// immutables hold those addresses) but the same verification key hash.
    function test_VerificationKeyHashDoesNotDependOnTheDeployment() public {
        EraAirbenderV3Verifier first = _production();
        address otherSetupData = _create(vm.parseJsonBytes(vm.readFile(SETUP_MANIFEST), ".contract.initcode"));
        EraAirbenderV3Verifier second = new EraAdapterDeployer().deploy(
            keccak256("another network's salt"),
            _verifierCreationCode(),
            otherSetupData,
            setupRuntimeHash,
            finalPc
        );
        assertTrue(first.GKR_WHIR_VERIFIER().codehash != second.GKR_WHIR_VERIFIER().codehash);
        assertEq(first.verificationKeyHash(), second.verificationKeyHash());
    }

    function test_VerificationKeyHashChangesWithEveryInput() public {
        bytes memory code = type(StandInVerifierA).creationCode;
        bytes32 hash = keccak256("setup runtime");
        uint32 pc = 1234;
        bytes32[3] memory chains = [keccak256("0"), keccak256("1"), keccak256("2+")];
        bytes32 base = _harnessOver(code, hash, pc, chains).verificationKeyHash();
        assertEq(
            base,
            keccak256(abi.encodePacked(keccak256(code), hash, pc, chains, _productionAggregatedChainHashes()))
        );

        assertTrue(_harnessOver(type(StandInVerifierB).creationCode, hash, pc, chains).verificationKeyHash() != base);
        assertTrue(_harnessOver(code, keccak256("another setup"), pc, chains).verificationKeyHash() != base);
        assertTrue(_harnessOver(code, hash, pc + 1, chains).verificationKeyHash() != base);
        for (uint256 i = 0; i < chains.length; ++i) {
            bytes32[3] memory other = chains;
            other[i] = keccak256(abi.encode("another chain", i));
            assertTrue(_harnessOver(code, hash, pc, other).verificationKeyHash() != base);
        }
    }

    // --- Helpers ---

    function _create(bytes memory _initCode) internal returns (address deployed) {
        assembly {
            deployed := create(0, add(_initCode, 0x20), mload(_initCode))
        }
        require(deployed != address(0), "deployment failed");
    }

    function _verifierCreationCode() internal view returns (bytes memory) {
        return vm.parseJsonBytes(vm.readFile(VERIFIER_ARTIFACT), ".creation_code");
    }

    function _immutableOffsets() internal pure returns (uint256[4] memory) {
        return [REGISTRY_OFFSET, SETUP_DATA_OFFSET, SETUP_RUNTIME_HASH_OFFSET, FINAL_PC_OFFSET];
    }

    function _harnessOver(
        bytes memory _creationCode,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc,
        bytes32[3] memory _accepted
    ) internal returns (EraAirbenderV3Verifier) {
        return
            new EraAirbenderV3VerifierHarness(
                _creationCode,
                setupData,
                _setupRuntimeHash,
                _finalPc,
                address(this),
                _accepted
            );
    }

    function _harness(bytes32[3] memory _accepted) internal returns (EraAirbenderV3Verifier) {
        return _harnessOver(_verifierCreationCode(), setupRuntimeHash, finalPc, _accepted);
    }

    /// @dev An adapter over a `StatementReporter`, so a test can record any statement through `submitProof`.
    function _reportingHarness(bytes32[3] memory _accepted) internal returns (EraAirbenderV3Verifier) {
        return _harnessOver(type(StatementReporter).creationCode, setupRuntimeHash, finalPc, _accepted);
    }

    function _production() internal returns (EraAirbenderV3Verifier) {
        return new EraAirbenderV3Verifier(_verifierCreationCode(), setupData, setupRuntimeHash, finalPc, address(this));
    }

    function _accepting(bytes32 _chainHash) internal pure returns (bytes32[3] memory accepted) {
        accepted[0] = _chainHash;
    }

    function _productionAggregatedChainHashes() internal pure returns (bytes32[3] memory) {
        return
            [
                ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_0,
                ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_1,
                ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_2
            ];
    }
}
