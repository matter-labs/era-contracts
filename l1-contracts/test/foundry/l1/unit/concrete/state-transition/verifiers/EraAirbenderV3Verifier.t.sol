// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {EraAirbenderV3Verifier} from "contracts/state-transition/verifiers/EraAirbenderV3Verifier.sol";
import {IVerificationRegistry} from "contracts/vendor/airbender-v3/IVerificationRegistry.sol";
import {
    AirbenderV3SubmissionNotOpen,
    DeployFailed,
    InvalidProofFormat,
    UnacceptedChainHash,
    Unauthorized
} from "contracts/common/L1ContractErrors.sol";
import {PUBLIC_INPUT_SHIFT} from "contracts/common/Config.sol";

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
        address _permissionlessValidator,
        bytes32[3] memory _accepted
    )
        EraAirbenderV3Verifier(
            _storeAccepted(_gkrWhirVerifierCreationCode, _accepted),
            _setupData,
            _setupRuntimeHash,
            _finalPc,
            _validatorTimelock,
            _permissionlessValidator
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
            new EraAirbenderV3Verifier{salt: _salt}(
                _creationCode,
                _setupData,
                _setupRuntimeHash,
                _finalPc,
                msg.sender,
                address(0)
            );
    }
}

/// @notice Stands in for `GkrWhirVerifier` without a proof: reports the `(publicInput, chainHash)` it is called with to
/// its registry, the first constructor argument, as `GkrWhirVerifier` does for a statement it verified.
contract StatementReporter {
    IVerificationRegistry internal immutable REGISTRY;

    constructor(address _registry, address, bytes32, uint32) {
        REGISTRY = IVerificationRegistry(_registry);
    }

    fallback() external {
        (bytes32 publicInput, bytes32 chainHash) = abi.decode(msg.data, (bytes32, bytes32));
        REGISTRY.markVerified(publicInput, chainHash);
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

    /// @dev This contract stands in for the `ValidatorTimelock`, the adapter's allowed submitter.
    address internal permissionlessValidator = makeAddr("permissionlessValidator");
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
            abi.encode(
                _verifierCreationCode(),
                setupData,
                setupRuntimeHash,
                finalPc,
                address(this),
                permissionlessValidator
            )
        );
        assertLe(initCode.length, EIP3860_LIMIT);
        assertLe(address(adapter).code.length, EIP170_LIMIT);
    }

    function test_ConstructorRevertsWhenTheVerifierDeploymentFails() public {
        bytes memory creationCode = _verifierCreationCode();
        // `GkrWhirVerifier`'s constructor rejects a setup data contract whose code hash is not the given one.
        vm.expectRevert(DeployFailed.selector);
        new EraAirbenderV3Verifier(
            creationCode,
            setupData,
            keccak256("another setup"),
            finalPc,
            address(this),
            permissionlessValidator
        );
        vm.expectRevert(DeployFailed.selector);
        new EraAirbenderV3Verifier("", setupData, setupRuntimeHash, finalPc, address(this), permissionlessValidator);
    }

    // --- Transaction 1: `submitProof` records the public input ---

    function test_SubmitProofRecordsThePublicInput() public {
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
        vm.expectEmit(address(adapter));
        emit EraAirbenderV3Verifier.MarkedVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
        adapter.submitProof(proofBytes);
        assertTrue(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function test_PermissionlessValidatorCanSubmit() public {
        vm.prank(permissionlessValidator);
        adapter.submitProof(proofBytes);
        assertTrue(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function testFuzz_SubmitProofRejectsAnyOtherCaller(address _caller) public {
        vm.assume(_caller != address(this) && _caller != permissionlessValidator);
        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, _caller));
        adapter.submitProof(proofBytes);
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    /// `GkrWhirVerifier` accepts calls from anyone; a valid proof sent to it directly records nothing.
    function test_DirectVerifierCallRevertsAndRecordsNothing() public {
        (bool success, bytes memory returnData) = gkrWhirVerifier.call(proofBytes);
        assertFalse(success);
        assertEq(returnData, abi.encodeWithSelector(AirbenderV3SubmissionNotOpen.selector));
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    /// The submission closes when `submitProof` returns, also within the same transaction.
    function test_SubmissionClosesAfterSubmitProof() public {
        EraAirbenderV3Verifier reporting = _reportingHarness(_accepting(FIXTURE_CHAIN_HASH));
        reporting.submitProof(abi.encode(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH));

        bytes32 another = keccak256("another batch");
        (bool success, bytes memory returnData) = reporting.GKR_WHIR_VERIFIER().call(
            abi.encode(another, FIXTURE_CHAIN_HASH)
        );
        assertFalse(success);
        assertEq(returnData, abi.encodeWithSelector(AirbenderV3SubmissionNotOpen.selector));
        assertFalse(reporting.isVerified(another));
    }

    function test_SubmitProofRevertsOnATamperedProof() public {
        bytes memory tampered = bytes.concat(proofBytes);
        tampered[tampered.length / 2] ^= 0x01;
        vm.expectRevert();
        adapter.submitProof(tampered);
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function test_SubmitProofRevertsOnAnUnacceptedChainHash() public {
        EraAirbenderV3Verifier other = _harness(_accepting(keccak256("another program")));
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, FIXTURE_CHAIN_HASH));
        other.submitProof(proofBytes);
        assertFalse(other.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function testFuzz_MarkVerifiedRejectsAnyOtherCaller(address _caller) public {
        vm.assume(_caller != gkrWhirVerifier);
        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, _caller));
        adapter.markVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
    }

    function testFuzz_RejectsAnUnacceptedChainHash(bytes32 _chainHash) public {
        vm.assume(_chainHash != FIXTURE_CHAIN_HASH);
        EraAirbenderV3Verifier reporting = _reportingHarness(_accepting(FIXTURE_CHAIN_HASH));
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, _chainHash));
        reporting.submitProof(abi.encode(FIXTURE_PUBLIC_INPUT, _chainHash));
        assertFalse(reporting.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    /// The other two accepted slots are zero, which must still accept nothing.
    function test_RejectsTheZeroChainHash() public {
        EraAirbenderV3Verifier reporting = _reportingHarness(_accepting(FIXTURE_CHAIN_HASH));
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, bytes32(0)));
        reporting.submitProof(abi.encode(FIXTURE_PUBLIC_INPUT, bytes32(0)));
        assertFalse(reporting.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    // --- Transaction 2: `verify` accepts a recorded public input ---

    function test_AcceptsTheRecordedFixturePublicInput() public {
        uint256[] memory publicInputs = _publicInputs(FIXTURE_PUBLIC_INPUT);
        uint256[] memory proof = _adapterProof(FIXTURE_PUBLIC_INPUT);
        assertFalse(adapter.verify(publicInputs, proof), "not recorded yet");
        adapter.submitProof(proofBytes);
        assertTrue(adapter.verify(publicInputs, proof));
    }

    function test_RejectsAWrongPublicInput() public {
        adapter.submitProof(proofBytes);
        uint256[] memory proof = _adapterProof(FIXTURE_PUBLIC_INPUT);
        assertFalse(adapter.verify(_publicInputs(bytes32(uint256(1) << 100)), proof));
        // Same shifted value, but not the recorded word.
        assertFalse(
            adapter.verify(
                _publicInputs(FIXTURE_PUBLIC_INPUT),
                _adapterProof(bytes32(uint256(FIXTURE_PUBLIC_INPUT) | 1))
            )
        );
    }

    function test_RejectsAPublicInputRecordedByAnotherAdapter() public {
        EraAirbenderV3Verifier other = _harness(_accepting(FIXTURE_CHAIN_HASH));
        other.submitProof(proofBytes);
        assertTrue(other.isVerified(FIXTURE_PUBLIC_INPUT));
        assertFalse(adapter.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _adapterProof(FIXTURE_PUBLIC_INPUT)));
    }

    /// The production adapter accepts the EraVM program's chains only, not upstream's test program.
    function test_ProductionAdapterRejectsAnotherProgram() public {
        EraAirbenderV3Verifier production = _production();
        // eravm-airbender-verifier-v31.7.0-alpha.2, `l1-chain-hashes --zk-compression-exit`.
        assertEq(production.CHAIN_HASH_0(), 0x6dbde47c19cb65b6e819fcb79085780e8a8b32c1a4e2348800c652dc3ab9d6ac);
        assertEq(production.CHAIN_HASH_1(), 0xd6b55219cc1217eb26647448a4b08071fa7e61fb71aa41bf56d78a788c165d85);
        assertEq(production.CHAIN_HASH_2(), 0xcafb03fe9fdf9cd1a8a8b8b689cf4c67760bc7b8d303cb5cf28a406a5e44b3bc);
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, FIXTURE_CHAIN_HASH));
        production.submitProof(proofBytes);
        assertFalse(production.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _adapterProof(FIXTURE_PUBLIC_INPUT)));
    }

    function test_AcceptsEveryAcceptedChainHash() public {
        bytes32[3] memory pins = [keccak256("0"), keccak256("1"), keccak256("2+")];
        EraAirbenderV3Verifier verifier = _reportingHarness(pins);
        for (uint256 i = 0; i < pins.length; ++i) {
            bytes32 publicInput = keccak256(abi.encode("batch", i));
            assertFalse(verifier.verify(_publicInputs(publicInput), _adapterProof(publicInput)), "not recorded yet");
            vm.expectEmit(address(verifier));
            emit EraAirbenderV3Verifier.MarkedVerified(publicInput, pins[i]);
            verifier.submitProof(abi.encode(publicInput, pins[i]));
            assertTrue(verifier.verify(_publicInputs(publicInput), _adapterProof(publicInput)));
        }
    }

    function testFuzz_RejectsAnyOtherProofLength(uint8 _length) public {
        vm.assume(_length != 1);
        adapter.submitProof(proofBytes);
        uint256[] memory proof = new uint256[](_length);
        if (_length > 0) {
            proof[0] = uint256(FIXTURE_PUBLIC_INPUT);
        }
        vm.expectRevert(InvalidProofFormat.selector);
        adapter.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), proof);
    }

    function test_RejectsSeveralPublicInputs() public {
        adapter.submitProof(proofBytes);
        assertFalse(adapter.verify(new uint256[](2), _adapterProof(FIXTURE_PUBLIC_INPUT)));
    }

    // --- Verification key hash ---

    function test_VerificationKeyHashIsTheDocumentedPreimage() public {
        bytes memory preimage = abi.encodePacked(
            CREATION_CODE_KECCAK256,
            SETUP_RUNTIME_KECCAK256,
            uint32(FINAL_PC),
            _accepting(FIXTURE_CHAIN_HASH)
        );
        assertEq(preimage.length, 164);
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
                    productionChainHashes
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
        assertEq(base, keccak256(abi.encodePacked(keccak256(code), hash, pc, chains)));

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
                permissionlessValidator,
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
        return
            new EraAirbenderV3Verifier(
                _verifierCreationCode(),
                setupData,
                setupRuntimeHash,
                finalPc,
                address(this),
                permissionlessValidator
            );
    }

    function _adapterProof(bytes32 _publicInput) internal pure returns (uint256[] memory proof) {
        proof = new uint256[](1);
        proof[0] = uint256(_publicInput);
    }

    function _accepting(bytes32 _chainHash) internal pure returns (bytes32[3] memory accepted) {
        accepted[0] = _chainHash;
    }

    function _publicInputs(bytes32 _publicInput) internal pure returns (uint256[] memory publicInputs) {
        publicInputs = new uint256[](1);
        publicInputs[0] = uint256(_publicInput) >> PUBLIC_INPUT_SHIFT;
    }
}
