// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {ZKsyncOSAirbenderV3Verifier} from "contracts/state-transition/verifiers/ZKsyncOSAirbenderV3Verifier.sol";
import {ZKsyncOSVerifier} from "contracts/state-transition/verifiers/ZKsyncOSVerifier.sol";
import {MultiProofVerifier} from "contracts/state-transition/verifiers/MultiProofVerifier.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {
    AirbenderV3VerificationFailed,
    DeployFailed,
    InvalidProofFormat,
    UnacceptedChainHash,
    Unauthorized
} from "contracts/common/L1ContractErrors.sol";
import {
    DisabledProofSystems,
    PUBLIC_INPUT_SHIFT,
    ZISK_SNARK_PROOF_LENGTH,
    ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE,
    ZKSYNC_OS_PLONK_VERIFICATION_TYPE
} from "contracts/common/Config.sol";

/// @notice Accepts the chain hashes it is constructed with instead of the production ones.
contract ZKsyncOSAirbenderV3VerifierHarness is ZKsyncOSAirbenderV3Verifier {
    bytes32[6] internal accepted;

    /// @dev The base constructor reads `_acceptedChainHashes()` for the verification key hash, so `_accepted` is
    /// stored while its arguments are evaluated, before it runs.
    constructor(
        bytes memory _gkrWhirVerifierCreationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc,
        bytes32[6] memory _accepted
    )
        ZKsyncOSAirbenderV3Verifier(
            _storeAccepted(_gkrWhirVerifierCreationCode, _accepted),
            _setupData,
            _setupRuntimeHash,
            _finalPc
        )
    {}

    function _acceptedChainHashes() internal view override returns (bytes32[6] memory) {
        return accepted;
    }

    /// @dev Stores `_accepted` and returns `_creationCode` unchanged.
    function _storeAccepted(bytes memory _creationCode, bytes32[6] memory _accepted) private returns (bytes memory) {
        accepted = _accepted;
        return _creationCode;
    }
}

/// @notice Deploys an adapter with CREATE2 from its own address, standing in for another network's deployer.
contract AdapterDeployer {
    function deploy(
        bytes32 _salt,
        bytes memory _creationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc
    ) external returns (ZKsyncOSAirbenderV3Verifier) {
        return new ZKsyncOSAirbenderV3Verifier{salt: _salt}(_creationCode, _setupData, _setupRuntimeHash, _finalPc);
    }
}

/// @notice Another contract for a different creation code in the verification key hash tests.
contract OtherAcceptingVerifier {
    function verify(uint256[] calldata, uint256[] calldata) external pure returns (bool) {
        return false;
    }
}

/// @notice Accepts every proof, standing in for the Airbender and ZiSK sub-verifiers of a multi-proof.
contract AcceptingVerifier {
    function verify(uint256[] calldata, uint256[] calldata) external pure returns (bool) {
        return true;
    }
}

contract ZKsyncOSAirbenderV3VerifierTest is Test {
    /// @dev The Airbender v3 artifacts zksync-airbender publishes (v0.7.0-rc.1, b18faac88), imported unmodified.
    string internal constant VERIFIER_ARTIFACT = "contracts/vendor/airbender-v3/verifier.json";
    string internal constant SETUP_MANIFEST = "contracts/vendor/airbender-v3/setup.json";
    /// @dev Upstream's pinned build of the verifier: its creation code, its runtime with the four immutables zeroed and
    /// the runtime's length, and the setup data contract's init code and runtime. A mismatch means an imported
    /// artifact changed: re-pin in the same change.
    bytes32 internal constant RUNTIME_KECCAK256 = 0xacc5732cd1d1798d08c5ba43c3f47d91cfd715e5f18e898fe8c90ff53bafb4b1;
    bytes32 internal constant CREATION_CODE_KECCAK256 =
        0xc5c184d1ff651cb9947f96ea465f65fa97dbea9c9a816428b98cf482db0b5d62;
    uint256 internal constant RUNTIME_LENGTH = 20_389;
    bytes32 internal constant SETUP_INITCODE_KECCAK256 =
        0xafe46a6af4f5bd5cdce039cac01ae401793e8a385f9e28edc2a32fd7129a968a;
    bytes32 internal constant SETUP_RUNTIME_KECCAK256 =
        0x0e6b2c3178d3cbbefec96074e4ad3a4092c58dde7baa8e3ded4cc29b04012bf6;
    uint256 internal constant FINAL_PC = 278_032;
    string internal constant PROOF_FIXTURE =
        "test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex";
    /// @dev The statement the fixture proves (zksync-airbender `verifier_evm/debug_data/ethproofs_soundcalc`): the
    /// test program's output registers x10..x17 and its recursion chain hash x18..x25.
    bytes32 internal constant FIXTURE_PUBLIC_INPUT = 0x9000000000000000000000000000000000000000000000000000000000000000;
    bytes32 internal constant FIXTURE_CHAIN_HASH = 0x612e1b71d97566bba4acdf70c0f59894960cc92b1c96d0e370d241f91928524b;
    /// @dev EIP-170's runtime size limit, which Osaka (mainnet) enforces.
    uint256 internal constant EIP170_LIMIT = 24_576;
    /// @dev EIP-3860's init code size limit.
    uint256 internal constant EIP3860_LIMIT = 49_152;

    address internal setupData;
    bytes32 internal setupRuntimeHash;
    uint32 internal finalPc;
    bytes internal proofBytes;
    /// @dev The adapter accepting the fixture's chain hash, and the verifier it deployed.
    ZKsyncOSAirbenderV3Verifier internal adapter;
    address internal gkrWhirVerifier;
    /// @dev The ZiSK switch this contract reports to `MultiProofVerifier`, standing in for the chain.
    bool internal ziskDisabled;

    /// @dev Deploys as `DeployCTM.deployAirbenderV3Verifiers` does: the setup data contract from the imported
    /// `setup.json`, then the adapter, which deploys the verifier.
    function setUp() public {
        string memory manifest = vm.readFile(SETUP_MANIFEST);
        setupData = _create(vm.parseJsonBytes(manifest, ".contract.initcode"));
        setupRuntimeHash = vm.parseJsonBytes32(manifest, ".contract.runtime_hash");
        finalPc = uint32(vm.parseJsonUint(manifest, ".final_pc"));
        proofBytes = vm.parseBytes(string.concat("0x", vm.readFile(PROOF_FIXTURE)));
        adapter = _harness(_accepting(FIXTURE_CHAIN_HASH));
        gkrWhirVerifier = adapter.GKR_WHIR_VERIFIER();
    }

    // --- The imported verifier and its deployment ---

    /// The runtime embeds per-deployment constructor arguments, so it is pinned with the immutables zeroed.
    function test_DeployedRuntimeMatchesThePin() public view {
        bytes memory code = gkrWhirVerifier.code;
        uint256[][] memory slots = _immutableSlots();
        for (uint256 i = 0; i < slots.length; ++i) {
            for (uint256 j = 0; j < slots[i].length; ++j) {
                uint256 offset = slots[i][j];
                assembly {
                    mstore(add(add(code, 0x20), offset), 0)
                }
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

    /// The adapter is the verifier's registry: the immutables, in declaration order, are the adapter, the setup data
    /// contract, the setup runtime hash and the final PC.
    function test_ImmutablesHoldTheConstructorArgumentsInDeclarationOrder() public view {
        uint256[][] memory slots = _immutableSlots();
        uint32 le = (finalPc << 24) | ((finalPc & 0xff00) << 8) | ((finalPc & 0xff0000) >> 8) | (finalPc >> 24);
        bytes32[4] memory expected = [
            bytes32(uint256(uint160(address(adapter)))),
            bytes32(uint256(uint160(setupData))),
            setupRuntimeHash,
            bytes32(bytes4(le))
        ];
        assertEq(slots.length, expected.length);
        bytes memory code = gkrWhirVerifier.code;
        for (uint256 i = 0; i < slots.length; ++i) {
            for (uint256 j = 0; j < slots[i].length; ++j) {
                uint256 offset = slots[i][j];
                bytes32 value;
                assembly {
                    value := mload(add(add(code, 0x20), offset))
                }
                assertEq(value, expected[i]);
            }
        }
    }

    /// The adapter CREATE2s the verifier with a zero salt, so its address follows from the adapter's and the init code.
    function test_AdapterDeploysTheVerifierAtItsCreate2Address() public view {
        bytes memory initCode = bytes.concat(
            _verifierCreationCode(),
            abi.encode(address(adapter), setupData, setupRuntimeHash, finalPc)
        );
        assertEq(gkrWhirVerifier, vm.computeCreate2Address(bytes32(0), keccak256(initCode), address(adapter)));
    }

    /// The adapter's init code carries the verifier's creation code, so it must stay within EIP-3860.
    function test_AdapterInitCodeFitsEip3860() public view {
        bytes memory initCode = bytes.concat(
            type(ZKsyncOSAirbenderV3Verifier).creationCode,
            abi.encode(_verifierCreationCode(), setupData, setupRuntimeHash, finalPc)
        );
        assertLe(initCode.length, EIP3860_LIMIT);
        assertLe(address(adapter).code.length, EIP170_LIMIT);
    }

    function test_ConstructorRevertsWhenTheVerifierDeploymentFails() public {
        bytes memory creationCode = _verifierCreationCode();
        // `GkrWhirVerifier`'s constructor rejects a setup data contract whose code hash is not the given one.
        vm.expectRevert(DeployFailed.selector);
        new ZKsyncOSAirbenderV3Verifier(creationCode, setupData, keccak256("another setup"), finalPc);
        // Empty creation code deploys an account without code.
        vm.expectRevert(DeployFailed.selector);
        new ZKsyncOSAirbenderV3Verifier("", setupData, setupRuntimeHash, finalPc);
    }

    // --- The first transaction: the direct verifier call records the public input in the adapter ---

    function test_DirectVerifierCallRecordsThePublicInput() public {
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
        vm.expectEmit(address(adapter));
        emit ZKsyncOSAirbenderV3Verifier.MarkedVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
        bytes memory result = _verifyDirectly(proofBytes);
        assertEq(result, abi.encode(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH));
        assertTrue(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function test_DirectVerifierCallRevertsOnATamperedProofAndRecordsNothing() public {
        bytes memory tampered = bytes.concat(proofBytes);
        tampered[tampered.length / 2] ^= 0x01;
        (bool success, ) = gkrWhirVerifier.call(tampered);
        assertFalse(success);
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    /// `GkrWhirVerifier` does not check the chain hash and does not catch `markVerified`'s revert: a valid proof of a
    /// program the adapter does not accept fails its own transaction and records nothing.
    function test_DirectVerifierCallRevertsOnAnUnacceptedChainHashAndRecordsNothing() public {
        ZKsyncOSAirbenderV3Verifier other = _harness(_accepting(keccak256("another program")));
        (bool success, bytes memory returnData) = other.GKR_WHIR_VERIFIER().call(proofBytes);
        assertFalse(success);
        assertEq(returnData, abi.encodeWithSelector(UnacceptedChainHash.selector, FIXTURE_CHAIN_HASH));
        assertFalse(other.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    /// The verifier records every statement it accepts, so it cannot run in a read-only context: a proof must be
    /// submitted in a transaction of its own.
    function test_DirectVerifierCallFailsUnderStaticcall() public view {
        (bool success, ) = gkrWhirVerifier.staticcall(proofBytes);
        assertFalse(success);
    }

    function testFuzz_MarkVerifiedRejectsAnyOtherCaller(address _caller) public {
        vm.assume(_caller != gkrWhirVerifier);
        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, _caller));
        adapter.markVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
    }

    function testFuzz_MarkVerifiedRejectsAnUnacceptedChainHash(bytes32 _chainHash) public {
        vm.assume(_chainHash != FIXTURE_CHAIN_HASH);
        vm.prank(gkrWhirVerifier);
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, _chainHash));
        adapter.markVerified(FIXTURE_PUBLIC_INPUT, _chainHash);
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    /// The adapter accepts one chain hash and leaves the other five slots zero: a zero chain hash still records
    /// nothing.
    function test_MarkVerifiedRejectsTheZeroChainHash() public {
        vm.prank(gkrWhirVerifier);
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, bytes32(0)));
        adapter.markVerified(FIXTURE_PUBLIC_INPUT, bytes32(0));
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    // --- The second transaction: the adapter accepts a recorded public input ---

    function test_AcceptsTheRecordedFixturePublicInput() public {
        uint256[] memory publicInputs = _publicInputs(FIXTURE_PUBLIC_INPUT);
        uint256[] memory proof = _adapterProof(FIXTURE_PUBLIC_INPUT);
        assertFalse(adapter.verify(publicInputs, proof), "not recorded yet");
        _verifyDirectly(proofBytes);
        assertTrue(adapter.verify(publicInputs, proof));
    }

    function test_RejectsAnotherPublicInput() public {
        _verifyDirectly(proofBytes);
        uint256[] memory proof = _adapterProof(FIXTURE_PUBLIC_INPUT);
        assertFalse(adapter.verify(_publicInputs(bytes32(uint256(1) << 100)), proof));
        // The same batch input with another word below the shift is not the recorded public input.
        assertFalse(
            adapter.verify(
                _publicInputs(FIXTURE_PUBLIC_INPUT),
                _adapterProof(bytes32(uint256(FIXTURE_PUBLIC_INPUT) | 1))
            )
        );
    }

    /// Each adapter counts only its own verifier's records.
    function test_RejectsAPublicInputRecordedByAnotherAdapter() public {
        ZKsyncOSAirbenderV3Verifier other = _harness(_accepting(FIXTURE_CHAIN_HASH));
        _verifyDirectlyOn(other.GKR_WHIR_VERIFIER(), proofBytes);
        assertTrue(other.isVerified(FIXTURE_PUBLIC_INPUT));
        assertFalse(adapter.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _adapterProof(FIXTURE_PUBLIC_INPUT)));
    }

    /// The production adapter rejects the fixture's chain hash, whose test program is not ZKsync OS, and zero.
    function test_ProductionAdapterRejectsTheFixtureAndZeroChainHashes() public {
        ZKsyncOSAirbenderV3Verifier production = _production();
        (bool success, bytes memory returnData) = production.GKR_WHIR_VERIFIER().call(proofBytes);
        assertFalse(success);
        assertEq(returnData, abi.encodeWithSelector(UnacceptedChainHash.selector, FIXTURE_CHAIN_HASH));
        vm.prank(production.GKR_WHIR_VERIFIER());
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, bytes32(0)));
        production.markVerified(FIXTURE_PUBLIC_INPUT, bytes32(0));
        assertFalse(production.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _adapterProof(FIXTURE_PUBLIC_INPUT)));
    }

    /// The production adapter accepts each of its six chain hashes, and all six are set.
    /// @dev Skipped while every production chain hash is zero: they are filled from the ZKsync OS release binaries
    /// ({docs/airbender-v3-verifier.md#updating-the-chain-hashes}), and until then the adapter accepts nothing. Once
    /// any is set, all six must be.
    function test_ProductionAdapterAcceptsEachOfItsChainHashes() public {
        ZKsyncOSAirbenderV3Verifier production = _production();
        bytes32[6] memory chainHashes = _chainHashesOf(production);
        bool anySet;
        for (uint256 i = 0; i < chainHashes.length; ++i) {
            anySet = anySet || chainHashes[i] != bytes32(0);
        }
        if (!anySet) {
            vm.skip(true);
        }
        for (uint256 i = 0; i < chainHashes.length; ++i) {
            assertTrue(chainHashes[i] != bytes32(0), "unset chain hash");
            bytes32 publicInput = keccak256(abi.encode("folded batch range", i));
            vm.prank(production.GKR_WHIR_VERIFIER());
            vm.expectEmit(address(production));
            emit ZKsyncOSAirbenderV3Verifier.MarkedVerified(publicInput, chainHashes[i]);
            production.markVerified(publicInput, chainHashes[i]);
            assertTrue(production.verify(_publicInputs(publicInput), _adapterProof(publicInput)));
        }
    }

    /// A public input marked under any accepted chain hash verifies, with the public input as the only proof word.
    function test_AcceptsEveryPinnedChainHash() public {
        bytes32[6] memory pins = [
            keccak256("0"),
            keccak256("1"),
            keccak256("2+"),
            keccak256("aggregated 0"),
            keccak256("aggregated 1"),
            keccak256("aggregated 2+")
        ];
        ZKsyncOSAirbenderV3Verifier verifier = _harness(pins);
        for (uint256 i = 0; i < pins.length; ++i) {
            bytes32 publicInput = keccak256(abi.encode("folded batch range", i));
            assertFalse(verifier.verify(_publicInputs(publicInput), _adapterProof(publicInput)), "not recorded yet");
            vm.prank(verifier.GKR_WHIR_VERIFIER());
            vm.expectEmit(address(verifier));
            emit ZKsyncOSAirbenderV3Verifier.MarkedVerified(publicInput, pins[i]);
            verifier.markVerified(publicInput, pins[i]);
            assertTrue(verifier.isVerified(publicInput));
            assertTrue(verifier.verify(_publicInputs(publicInput), _adapterProof(publicInput)));
        }
    }

    /// The proof words are the public input alone: the former `[publicInput, chainHash]` and any other length revert.
    function testFuzz_RejectsAnyOtherProofLength(uint8 _length) public {
        vm.assume(_length != 1);
        _verifyDirectly(proofBytes);
        uint256[] memory publicInputs = _publicInputs(FIXTURE_PUBLIC_INPUT);
        uint256[] memory proof = new uint256[](_length);
        if (_length > 0) {
            proof[0] = uint256(FIXTURE_PUBLIC_INPUT);
        }
        vm.expectRevert(InvalidProofFormat.selector);
        adapter.verify(publicInputs, proof);
    }

    function test_RejectsSeveralPublicInputs() public {
        _verifyDirectly(proofBytes);
        assertFalse(adapter.verify(new uint256[](2), _adapterProof(FIXTURE_PUBLIC_INPUT)));
    }

    /// The documented preimage: the creation code's keccak256 (`verifier.json`'s `creation_code_keccak256`), the setup
    /// runtime hash, the final PC as 4 big-endian bytes and the six accepted chain hashes, 260 bytes.
    function test_VerificationKeyHashIsTheDocumentedPreimage() public {
        bytes memory preimage = abi.encodePacked(
            CREATION_CODE_KECCAK256,
            SETUP_RUNTIME_KECCAK256,
            uint32(FINAL_PC),
            _accepting(FIXTURE_CHAIN_HASH)
        );
        assertEq(preimage.length, 260);
        assertEq(adapter.verificationKeyHash(), keccak256(preimage));

        ZKsyncOSAirbenderV3Verifier production = _production();
        bytes32[6] memory productionChainHashes = _chainHashesOf(production);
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

    /// Two deployments with different deployers, salts and setup data contracts deploy verifiers with different code
    /// hashes, since the immutables hold those addresses, but report the same verification key hash.
    function test_VerificationKeyHashDoesNotDependOnTheDeployment() public {
        ZKsyncOSAirbenderV3Verifier first = new ZKsyncOSAirbenderV3Verifier(
            _verifierCreationCode(),
            setupData,
            setupRuntimeHash,
            finalPc
        );
        address otherSetupData = _create(vm.parseJsonBytes(vm.readFile(SETUP_MANIFEST), ".contract.initcode"));
        assertTrue(otherSetupData != setupData);
        ZKsyncOSAirbenderV3Verifier second = new AdapterDeployer().deploy(
            keccak256("another network's salt"),
            _verifierCreationCode(),
            otherSetupData,
            setupRuntimeHash,
            finalPc
        );

        assertTrue(address(first) != address(second));
        assertTrue(first.GKR_WHIR_VERIFIER().codehash != second.GKR_WHIR_VERIFIER().codehash);
        assertEq(first.verificationKeyHash(), second.verificationKeyHash());
        // So does a harness, over its own chain hashes.
        assertEq(_harness(_accepting(FIXTURE_CHAIN_HASH)).verificationKeyHash(), adapter.verificationKeyHash());
    }

    /// Each input moves the hash: the creation code, the setup runtime hash, the final PC and every chain hash slot.
    /// A stand-in creation code deploys without checking the setup, so the setup values can vary freely.
    function test_VerificationKeyHashChangesWithEveryInput() public {
        bytes memory code = type(AcceptingVerifier).creationCode;
        bytes32 hash = keccak256("setup runtime");
        uint32 pc = 1234;
        bytes32[6] memory chains = [
            keccak256("0"),
            keccak256("1"),
            keccak256("2+"),
            keccak256("aggregated 0"),
            keccak256("aggregated 1"),
            keccak256("aggregated 2+")
        ];
        bytes32 base = _harnessOver(code, hash, pc, chains).verificationKeyHash();
        assertEq(base, keccak256(abi.encodePacked(keccak256(code), hash, pc, chains)));

        assertTrue(
            _harnessOver(type(OtherAcceptingVerifier).creationCode, hash, pc, chains).verificationKeyHash() != base
        );
        assertTrue(_harnessOver(code, keccak256("another setup"), pc, chains).verificationKeyHash() != base);
        assertTrue(_harnessOver(code, hash, pc + 1, chains).verificationKeyHash() != base);
        for (uint256 i = 0; i < chains.length; ++i) {
            bytes32[6] memory other = chains;
            other[i] = keccak256(abi.encode("another chain", i));
            assertTrue(_harnessOver(code, hash, pc, other).verificationKeyHash() != base);
        }
    }

    /// The fixture's chain hash in each aggregated slot alone: an aggregated chain hash accepts on its own.
    function test_AcceptsTheFixtureInEveryAggregatedSlot() public {
        for (uint256 i = 3; i < 6; ++i) {
            bytes32[6] memory pins;
            pins[i] = FIXTURE_CHAIN_HASH;
            ZKsyncOSAirbenderV3Verifier verifier = _harness(pins);
            _verifyDirectlyOn(verifier.GKR_WHIR_VERIFIER(), proofBytes);
            assertTrue(verifier.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _adapterProof(FIXTURE_PUBLIC_INPUT)));
        }
    }

    // --- The public input as a multi-proof's Airbender v3 section ---

    /// After the direct verifier call, `MultiProofVerifier` hands the rest of the proof, the public input in a ZKsync OS
    /// envelope, to the Airbender v3 `ZKsyncOSVerifier`, whose one-batch fold is the fixture's public input.
    function testFuzz_MultiProofVerifierAcceptsTheRecordedPublicInputAsItsAirbenderV3Section(
        bool _ziskDisabled
    ) public {
        ziskDisabled = _ziskDisabled;
        IVerifier accepting = IVerifier(address(new AcceptingVerifier()));
        IVerifier airbenderV3 = new ZKsyncOSVerifier(adapter);
        MultiProofVerifier multiProof = new MultiProofVerifier(accepting, accepting, airbenderV3, address(this), false);

        uint256 ziskLength = _ziskDisabled ? 0 : ZISK_SNARK_PROOF_LENGTH;
        // `[type, 0, N = 1, airbender (1), zisk, PLONK type, carried hash = 0, publicInput]`.
        uint256[] memory proof = new uint256[](7 + ziskLength);
        proof[0] = _ziskDisabled
            ? ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE
            : ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE;
        proof[2] = 1;
        proof[4 + ziskLength] = ZKSYNC_OS_PLONK_VERIFICATION_TYPE;
        proof[6 + ziskLength] = uint256(FIXTURE_PUBLIC_INPUT);
        uint256[] memory publicInputs = new uint256[](1);
        publicInputs[0] = uint256(FIXTURE_PUBLIC_INPUT);

        vm.expectRevert(AirbenderV3VerificationFailed.selector);
        multiProof.verify(publicInputs, proof);

        _verifyDirectly(proofBytes);
        assertTrue(multiProof.verify(publicInputs, proof));

        // The former section, `[PLONK type, 0, publicInput, chainHash]`, no longer fits the adapter.
        uint256[] memory withChainHash = new uint256[](proof.length + 1);
        for (uint256 i = 0; i < proof.length; ++i) {
            withChainHash[i] = proof[i];
        }
        withChainHash[proof.length] = uint256(FIXTURE_CHAIN_HASH);
        vm.expectRevert(InvalidProofFormat.selector);
        multiProof.verify(publicInputs, withChainHash);

        publicInputs[0] = uint256(1) << 100;
        vm.expectRevert(AirbenderV3VerificationFailed.selector);
        multiProof.verify(publicInputs, proof);
    }

    /// @dev Read by `MultiProofVerifier` from its caller, the chain in production.
    function disabledProofSystems() external view returns (DisabledProofSystems memory) {
        return DisabledProofSystems({boojum: false, airbender: false, zisk: ziskDisabled});
    }

    function _create(bytes memory _initCode) internal returns (address deployed) {
        assembly {
            deployed := create(0, add(_initCode, 0x20), mload(_initCode))
        }
        require(deployed != address(0), "deployment failed");
    }

    /// @dev The adapter as `DeployCTM` deploys it, over the production chain hashes.
    function _production() internal returns (ZKsyncOSAirbenderV3Verifier) {
        return new ZKsyncOSAirbenderV3Verifier(_verifierCreationCode(), setupData, setupRuntimeHash, finalPc);
    }

    /// @dev `_adapter`'s six accepted chain hashes, in the adapter's order.
    function _chainHashesOf(ZKsyncOSAirbenderV3Verifier _adapter) internal view returns (bytes32[6] memory) {
        return
            [
                _adapter.SINGLE_BATCH_CHAIN_HASH_0(),
                _adapter.SINGLE_BATCH_CHAIN_HASH_1(),
                _adapter.SINGLE_BATCH_CHAIN_HASH_2(),
                _adapter.AGGREGATED_CHAIN_HASH_0(),
                _adapter.AGGREGATED_CHAIN_HASH_1(),
                _adapter.AGGREGATED_CHAIN_HASH_2()
            ];
    }

    /// @dev The verifier's creation code, without constructor arguments, from the imported artifact.
    function _verifierCreationCode() internal view returns (bytes memory) {
        return vm.parseJsonBytes(vm.readFile(VERIFIER_ARTIFACT), ".creation_code");
    }

    /// @dev The runtime offsets of each immutable of the verifier, in declaration order (the registry, the setup data
    /// contract, the setup runtime hash, the final PC): upstream's build's `immutableReferences`, one 32-byte
    /// reference each. They are pinned with the runtime, which `test_DeployedRuntimeMatchesThePin` hashes with them
    /// zeroed.
    function _immutableSlots() internal pure returns (uint256[][] memory slots) {
        uint256[4] memory offsets = [uint256(11_208), 16, 55, 145];
        slots = new uint256[][](offsets.length);
        for (uint256 i = 0; i < offsets.length; ++i) {
            slots[i] = new uint256[](1);
            slots[i][0] = offsets[i];
        }
    }

    /// @dev An adapter accepting `_accepted`, over its own deployment of `_creationCode` with the given setup values.
    function _harnessOver(
        bytes memory _creationCode,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc,
        bytes32[6] memory _accepted
    ) internal returns (ZKsyncOSAirbenderV3Verifier) {
        return new ZKsyncOSAirbenderV3VerifierHarness(_creationCode, setupData, _setupRuntimeHash, _finalPc, _accepted);
    }

    /// @dev An adapter accepting `_accepted`, over its own verifier of the imported setup.
    function _harness(bytes32[6] memory _accepted) internal returns (ZKsyncOSAirbenderV3Verifier) {
        return
            new ZKsyncOSAirbenderV3VerifierHarness(
                _verifierCreationCode(),
                setupData,
                setupRuntimeHash,
                finalPc,
                _accepted
            );
    }

    /// @dev The first transaction: the raw proof straight to the adapter's verifier.
    function _verifyDirectly(bytes memory _proofBytes) internal returns (bytes memory) {
        return _verifyDirectlyOn(gkrWhirVerifier, _proofBytes);
    }

    function _verifyDirectlyOn(address _verifier, bytes memory _proofBytes) internal returns (bytes memory result) {
        bool success;
        (success, result) = _verifier.call(_proofBytes);
        assertTrue(success, "GkrWhirVerifier rejected the proof");
    }

    /// @dev The adapter's proof words: `[publicInput]`.
    function _adapterProof(bytes32 _publicInput) internal pure returns (uint256[] memory proof) {
        proof = new uint256[](1);
        proof[0] = uint256(_publicInput);
    }

    function _accepting(bytes32 _chainHash) internal pure returns (bytes32[6] memory accepted) {
        accepted[0] = _chainHash;
    }

    function _publicInputs(bytes32 _publicInput) internal pure returns (uint256[] memory publicInputs) {
        publicInputs = new uint256[](1);
        publicInputs[0] = uint256(_publicInput) >> PUBLIC_INPUT_SHIFT;
    }
}
