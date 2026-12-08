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
    bytes32[4] internal accepted;

    constructor(
        bytes memory _gkrWhirVerifierCreationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc,
        bytes32[4] memory _accepted
    ) ZKsyncOSAirbenderV3Verifier(_gkrWhirVerifierCreationCode, _setupData, _setupRuntimeHash, _finalPc) {
        accepted = _accepted;
    }

    function _acceptedChainHashes() internal view override returns (bytes32[4] memory) {
        return accepted;
    }
}

/// @notice Accepts every proof, standing in for the Airbender and ZiSK sub-verifiers of a multi-proof.
contract AcceptingVerifier {
    function verify(uint256[] calldata, uint256[] calldata) external pure returns (bool) {
        return true;
    }
}

contract ZKsyncOSAirbenderV3VerifierTest is Test {
    string internal constant VERIFIER_ARTIFACT = "out/GkrWhirVerifier.sol/GkrWhirVerifier.json";
    string internal constant SETUP_MANIFEST = "contracts/state-transition/verifiers/GkrWhirVerifier.setup.json";
    /// @dev The vendored sources (zksync-airbender#612, 84e1ec28d) as this repository builds them (`foundry.toml`'s
    /// `airbender-v3-verifier` compiler profile): the verifier's creation code, its runtime with the four immutables
    /// zeroed, and the setup data contract's init code and runtime (upstream's, deployed from `setup.json`). The
    /// runtime is upstream's build (solc 0.8.38, Osaka, no metadata) byte for byte, then `METADATA_TRAILER`, so its
    /// pin is upstream's. A mismatch means a vendored source or the verifier's compiler settings changed: re-pin in
    /// the same change.
    bytes32 internal constant RUNTIME_KECCAK256 = 0xe6f7ec57ea15636e6c5371d4693190118330885f64dad9396e7ab04b4587894c;
    bytes32 internal constant CREATION_CODE_KECCAK256 =
        0x41d7eed3afc4ec79fb2267e3fe3694c57aebcb79d8b7a5a08eb0b0a9b97ca955;
    uint256 internal constant RUNTIME_LENGTH = 20_235;
    /// @dev What solc 0.8.28 appends to the runtime with `bytecode_hash = "none"`: INVALID, then the CBOR
    /// `{"solc": 0.8.28}` and its two-byte length.
    bytes internal constant METADATA_TRAILER = hex"fe_a1_64_736f6c63_43_00081c_000a";
    bytes32 internal constant SETUP_INITCODE_KECCAK256 =
        0x3f7bcec24a97b99474c7d16c1457837601f2c7bd02c2604bae662d7b046d1eab;
    bytes32 internal constant SETUP_RUNTIME_KECCAK256 =
        0xad8ed6c0df059aa4706acd69c7b17aee4c8ae9efac001db3dfc3e8baaf0140bd;
    uint256 internal constant FINAL_PC = 275_060;
    string internal constant PROOF_FIXTURE =
        "test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex";
    /// @dev The statement the fixture proves (zksync-airbender `verifier_evm/debug_data/ethproofs_soundcalc`): the
    /// test program's output registers x10..x17 and its recursion chain hash x18..x25.
    bytes32 internal constant FIXTURE_PUBLIC_INPUT = 0x9000000000000000000000000000000000000000000000000000000000000000;
    bytes32 internal constant FIXTURE_CHAIN_HASH = 0x43c172b69f5440c824731869bed6720f004ec52ab0b3d57f1b932d08457e1d46;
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

    /// @dev Deploys as `DeployCTM.deployAirbenderV3Verifiers` does: the setup data contract from
    /// `GkrWhirVerifier.setup.json`, then the adapter, which deploys the verifier.
    function setUp() public {
        string memory manifest = vm.readFile(SETUP_MANIFEST);
        setupData = _create(vm.parseJsonBytes(manifest, ".contract.initcode"));
        setupRuntimeHash = vm.parseJsonBytes32(manifest, ".contract.runtime_hash");
        finalPc = uint32(vm.parseJsonUint(manifest, ".final_pc"));
        proofBytes = vm.parseBytes(string.concat("0x", vm.readFile(PROOF_FIXTURE)));
        adapter = _harness(_accepting(FIXTURE_CHAIN_HASH));
        gkrWhirVerifier = adapter.GKR_WHIR_VERIFIER();
    }

    // --- The vendored verifier and its deployment ---

    /// The runtime embeds per-deployment constructor arguments, so it is pinned with the immutables zeroed, and without
    /// the metadata trailer, which upstream's build omits.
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
        assertLe(code.length, EIP170_LIMIT);
        assertEq(code.length, RUNTIME_LENGTH + METADATA_TRAILER.length);
        bytes memory trailer = new bytes(METADATA_TRAILER.length);
        for (uint256 i = 0; i < trailer.length; ++i) {
            trailer[i] = code[RUNTIME_LENGTH + i];
        }
        assertEq(trailer, METADATA_TRAILER);
        assembly {
            mstore(code, RUNTIME_LENGTH)
        }
        assertEq(keccak256(code), RUNTIME_KECCAK256);
    }

    function test_CreationCodeMatchesThePin() public view {
        assertEq(keccak256(vm.getCode(VERIFIER_ARTIFACT)), CREATION_CODE_KECCAK256);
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
            vm.getCode(VERIFIER_ARTIFACT),
            abi.encode(address(adapter), setupData, setupRuntimeHash, finalPc)
        );
        assertEq(gkrWhirVerifier, vm.computeCreate2Address(bytes32(0), keccak256(initCode), address(adapter)));
    }

    /// The adapter's init code carries the verifier's creation code, so it must stay within EIP-3860.
    function test_AdapterInitCodeFitsEip3860() public view {
        bytes memory initCode = bytes.concat(
            type(ZKsyncOSAirbenderV3Verifier).creationCode,
            abi.encode(vm.getCode(VERIFIER_ARTIFACT), setupData, setupRuntimeHash, finalPc)
        );
        assertLe(initCode.length, EIP3860_LIMIT);
        assertLe(address(adapter).code.length, EIP170_LIMIT);
    }

    function test_ConstructorRevertsWhenTheVerifierDeploymentFails() public {
        bytes memory creationCode = vm.getCode(VERIFIER_ARTIFACT);
        // `GkrWhirVerifier`'s constructor rejects a setup data contract whose code hash is not the given one.
        vm.expectRevert(DeployFailed.selector);
        new ZKsyncOSAirbenderV3Verifier(creationCode, setupData, keccak256("another setup"), finalPc);
        // Empty creation code deploys an account without code.
        vm.expectRevert(DeployFailed.selector);
        new ZKsyncOSAirbenderV3Verifier("", setupData, setupRuntimeHash, finalPc);
    }

    // --- The first transaction: the direct verifier call records the statement in the adapter ---

    function test_DirectVerifierCallRecordsTheStatement() public {
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH));
        vm.expectEmit(address(adapter));
        emit ZKsyncOSAirbenderV3Verifier.MarkedVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
        bytes memory result = _verifyDirectly(proofBytes);
        assertEq(result, abi.encode(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH));
        assertTrue(adapter.isVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH));
    }

    function test_DirectVerifierCallRevertsOnATamperedProofAndRecordsNothing() public {
        bytes memory tampered = bytes.concat(proofBytes);
        tampered[tampered.length / 2] ^= 0x01;
        (bool success, ) = gkrWhirVerifier.call(tampered);
        assertFalse(success);
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH));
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

    // --- The second transaction: the adapter accepts a recorded statement ---

    function test_AcceptsTheRecordedFixtureStatement() public {
        uint256[] memory publicInputs = _publicInputs(FIXTURE_PUBLIC_INPUT);
        uint256[] memory statement = _statement(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
        assertFalse(adapter.verify(publicInputs, statement), "not recorded yet");
        _verifyDirectly(proofBytes);
        assertTrue(adapter.verify(publicInputs, statement));
    }

    function test_RejectsAnotherPublicInput() public {
        _verifyDirectly(proofBytes);
        uint256[] memory statement = _statement(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
        assertFalse(adapter.verify(_publicInputs(bytes32(uint256(1) << 100)), statement));
        // The same batch input with another statement word below the shift is not the recorded statement.
        assertFalse(
            adapter.verify(
                _publicInputs(FIXTURE_PUBLIC_INPUT),
                _statement(bytes32(uint256(FIXTURE_PUBLIC_INPUT) | 1), FIXTURE_CHAIN_HASH)
            )
        );
    }

    function test_RejectsAnUnacceptedChainHash() public {
        ZKsyncOSAirbenderV3Verifier other = _harness(_accepting(keccak256("another program")));
        _verifyDirectlyOn(other.GKR_WHIR_VERIFIER(), proofBytes);
        assertTrue(other.isVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH));
        assertFalse(
            other.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _statement(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH))
        );
    }

    /// Each adapter counts only its own verifier's records.
    function test_RejectsAStatementRecordedByAnotherAdapter() public {
        ZKsyncOSAirbenderV3Verifier other = _harness(_accepting(FIXTURE_CHAIN_HASH));
        _verifyDirectlyOn(other.GKR_WHIR_VERIFIER(), proofBytes);
        assertFalse(
            adapter.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _statement(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH))
        );
    }

    function test_ProductionChainHashesAcceptNothingYet() public {
        ZKsyncOSAirbenderV3Verifier production = new ZKsyncOSAirbenderV3Verifier(
            vm.getCode(VERIFIER_ARTIFACT),
            setupData,
            setupRuntimeHash,
            finalPc
        );
        _verifyDirectlyOn(production.GKR_WHIR_VERIFIER(), proofBytes);
        assertFalse(
            production.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _statement(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH))
        );
        // The unset (zero) chain hashes accept no statement either, even a recorded one.
        vm.prank(production.GKR_WHIR_VERIFIER());
        production.markVerified(FIXTURE_PUBLIC_INPUT, bytes32(0));
        assertFalse(
            production.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _statement(FIXTURE_PUBLIC_INPUT, bytes32(0)))
        );
    }

    function test_AcceptsEveryPinnedChainHash() public {
        bytes32 publicInput = keccak256("folded batch range");
        bytes32[4] memory pins = [keccak256("0"), keccak256("1"), keccak256("2+"), keccak256("aggregated")];
        ZKsyncOSAirbenderV3Verifier verifier = _harness(pins);
        for (uint256 i = 0; i < pins.length; ++i) {
            vm.prank(verifier.GKR_WHIR_VERIFIER());
            verifier.markVerified(publicInput, pins[i]);
            assertTrue(verifier.verify(_publicInputs(publicInput), _statement(publicInput, pins[i])));
        }
    }

    function testFuzz_RejectsAnyOtherProofLength(uint8 _length) public {
        vm.assume(_length != 2);
        uint256[] memory publicInputs = _publicInputs(FIXTURE_PUBLIC_INPUT);
        uint256[] memory proof = new uint256[](_length);
        vm.expectRevert(InvalidProofFormat.selector);
        adapter.verify(publicInputs, proof);
    }

    function test_RejectsSeveralPublicInputs() public {
        _verifyDirectly(proofBytes);
        assertFalse(adapter.verify(new uint256[](2), _statement(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH)));
    }

    function test_VerificationKeyHashCommitsToCodeAndChainHashes() public {
        bytes32[4] memory pins = _accepting(FIXTURE_CHAIN_HASH);
        assertEq(adapter.verificationKeyHash(), keccak256(abi.encodePacked(gkrWhirVerifier.codehash, pins)));
        pins[3] = keccak256("another aggregated chain");
        assertTrue(_harness(pins).verificationKeyHash() != adapter.verificationKeyHash());
    }

    // --- The statement as a multi-proof's Airbender v3 section ---

    /// After the direct verifier call, `MultiProofVerifier` hands the rest of the proof, the statement in a ZKsync OS
    /// envelope, to the Airbender v3 `ZKsyncOSVerifier`, whose one-batch fold is the fixture's public input.
    function testFuzz_MultiProofVerifierAcceptsTheRecordedStatementAsItsAirbenderV3Section(bool _ziskDisabled) public {
        ziskDisabled = _ziskDisabled;
        IVerifier accepting = IVerifier(address(new AcceptingVerifier()));
        IVerifier airbenderV3 = new ZKsyncOSVerifier(adapter);
        MultiProofVerifier multiProof = new MultiProofVerifier(accepting, accepting, airbenderV3);

        uint256 ziskLength = _ziskDisabled ? 0 : ZISK_SNARK_PROOF_LENGTH;
        // `[type, 0, N = 1, airbender (1), zisk, PLONK type, carried hash = 0, publicInput, chainHash]`.
        uint256[] memory proof = new uint256[](8 + ziskLength);
        proof[0] = _ziskDisabled
            ? ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE
            : ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE;
        proof[2] = 1;
        proof[4 + ziskLength] = ZKSYNC_OS_PLONK_VERIFICATION_TYPE;
        proof[6 + ziskLength] = uint256(FIXTURE_PUBLIC_INPUT);
        proof[7 + ziskLength] = uint256(FIXTURE_CHAIN_HASH);
        uint256[] memory publicInputs = new uint256[](1);
        publicInputs[0] = uint256(FIXTURE_PUBLIC_INPUT);

        vm.expectRevert(AirbenderV3VerificationFailed.selector);
        multiProof.verify(publicInputs, proof);

        _verifyDirectly(proofBytes);
        assertTrue(multiProof.verify(publicInputs, proof));

        publicInputs[0] = uint256(1) << 100;
        vm.expectRevert(AirbenderV3VerificationFailed.selector);
        multiProof.verify(publicInputs, proof);
    }

    /// @dev Read by `MultiProofVerifier` from its caller, the chain in production.
    function disabledProofSystems() external view returns (DisabledProofSystems memory) {
        return DisabledProofSystems({boojum: false, airbender: false, zisk: ziskDisabled});
    }

    /// @dev A `deployedBytecode.immutableReferences` entry; `vm.parseJson` orders its fields by name.
    struct ImmutableReference {
        uint256 length;
        uint256 start;
    }

    function _create(bytes memory _initCode) internal returns (address deployed) {
        assembly {
            deployed := create(0, add(_initCode, 0x20), mload(_initCode))
        }
        require(deployed != address(0), "deployment failed");
    }

    /// @dev The runtime offsets of each immutable of the verifier artifact, by ascending AST id (declaration order).
    function _immutableSlots() internal view returns (uint256[][] memory slots) {
        string memory json = vm.readFile(VERIFIER_ARTIFACT);
        string memory key = ".deployedBytecode.immutableReferences";
        string[] memory ids = vm.parseJsonKeys(json, key);
        for (uint256 i = 1; i < ids.length; ++i) {
            for (uint256 j = i; j > 0 && vm.parseUint(ids[j - 1]) > vm.parseUint(ids[j]); --j) {
                (ids[j - 1], ids[j]) = (ids[j], ids[j - 1]);
            }
        }
        slots = new uint256[][](ids.length);
        for (uint256 i = 0; i < ids.length; ++i) {
            ImmutableReference[] memory refs = abi.decode(
                vm.parseJson(json, string.concat(key, ".", ids[i])),
                (ImmutableReference[])
            );
            slots[i] = new uint256[](refs.length);
            for (uint256 j = 0; j < refs.length; ++j) {
                assertEq(refs[j].length, 32);
                slots[i][j] = refs[j].start;
            }
        }
    }

    /// @dev An adapter accepting `_accepted`, over its own verifier of the vendored setup.
    function _harness(bytes32[4] memory _accepted) internal returns (ZKsyncOSAirbenderV3Verifier) {
        return
            new ZKsyncOSAirbenderV3VerifierHarness(
                vm.getCode(VERIFIER_ARTIFACT),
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

    /// @dev The adapter's proof words: `[publicInput, chainHash]`.
    function _statement(bytes32 _publicInput, bytes32 _chainHash) internal pure returns (uint256[] memory statement) {
        statement = new uint256[](2);
        statement[0] = uint256(_publicInput);
        statement[1] = uint256(_chainHash);
    }

    function _accepting(bytes32 _chainHash) internal pure returns (bytes32[4] memory accepted) {
        accepted[0] = _chainHash;
    }

    function _publicInputs(bytes32 _publicInput) internal pure returns (uint256[] memory publicInputs) {
        publicInputs = new uint256[](1);
        publicInputs[0] = uint256(_publicInput) >> PUBLIC_INPUT_SHIFT;
    }
}
