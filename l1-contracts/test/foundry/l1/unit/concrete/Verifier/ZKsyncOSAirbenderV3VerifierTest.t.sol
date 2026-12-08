// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {ZKsyncOSAirbenderV3Verifier} from "contracts/state-transition/verifiers/ZKsyncOSAirbenderV3Verifier.sol";
import {ZKsyncOSAirbenderV3Registry} from "contracts/state-transition/verifiers/ZKsyncOSAirbenderV3Registry.sol";
import {ZKsyncOSVerifier} from "contracts/state-transition/verifiers/ZKsyncOSVerifier.sol";
import {MultiProofVerifier} from "contracts/state-transition/verifiers/MultiProofVerifier.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {
    AddressHasNoCode,
    AirbenderV3VerificationFailed,
    EmptyProofLength,
    InvalidProofFormat,
    UnexpectedVerifierOutputLength,
    ZeroAddress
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

    constructor(address _gkrWhirVerifier, bytes32[4] memory _accepted) ZKsyncOSAirbenderV3Verifier(_gkrWhirVerifier) {
        accepted = _accepted;
    }

    function _acceptedChainHashes() internal view override returns (bytes32[4] memory) {
        return accepted;
    }
}

/// @notice Returns fixed bytes for any calldata, standing in for the generated verifier.
contract FixedOutputVerifier {
    bytes internal output;

    constructor(bytes memory _output) {
        output = _output;
    }

    fallback(bytes calldata) external returns (bytes memory) {
        return output;
    }
}

/// @notice Accepts every proof, standing in for the Airbender and ZiSK sub-verifiers of a multi-proof.
contract AcceptingVerifier {
    function verify(uint256[] calldata, uint256[] calldata) external pure returns (bool) {
        return true;
    }
}

/// @notice A registry that records every report, as zksync-airbender's `TestRegistry` does.
contract RecordingRegistry {
    uint256 public count;

    function markVerified(bytes32, bytes32) external {
        ++count;
    }
}

contract ZKsyncOSAirbenderV3VerifierTest is Test {
    string internal constant VERIFIER_ARTIFACT = "out-airbender-v3/GkrWhirVerifier.sol/GkrWhirVerifier.json";
    string internal constant SETUP_MANIFEST = "contracts-vendored/airbender-v3/setup.json";
    /// @dev The bytecode upstream generated for the vendored sources (zksync-airbender#609, 1132405b5): the verifier's
    /// creation code, its runtime with the four immutables zeroed, and the setup data contract's init code and runtime.
    /// A mismatch means a vendored source or the `airbender-v3-verifier` profile changed: re-pin in the same change.
    bytes32 internal constant RUNTIME_KECCAK256 = 0xe6f7ec57ea15636e6c5371d4693190118330885f64dad9396e7ab04b4587894c;
    bytes32 internal constant CREATION_CODE_KECCAK256 =
        0xe459328e72338cceb7ebaccbd942a1f6a8964c7a1a855aa23f82879e9da0a727;
    uint256 internal constant RUNTIME_LENGTH = 20_235;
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

    address internal registry;
    address internal setupData;
    bytes32 internal setupRuntimeHash;
    uint32 internal finalPc;
    address internal gkrWhirVerifier;
    bytes internal proofBytes;
    /// @dev The ZiSK switch this contract reports to `MultiProofVerifier`, standing in for the chain.
    bool internal ziskDisabled;

    /// @dev Deploys as `DeployCTM.deployVerifiers` does: the registry, the setup data contract from the vendored
    /// `setup.json`, then the verifier over both and the manifest's program values.
    function setUp() public {
        registry = address(new ZKsyncOSAirbenderV3Registry());
        string memory manifest = vm.readFile(SETUP_MANIFEST);
        setupData = _create(vm.parseJsonBytes(manifest, ".contract.initcode"));
        setupRuntimeHash = vm.parseJsonBytes32(manifest, ".contract.runtime_hash");
        finalPc = uint32(vm.parseJsonUint(manifest, ".final_pc"));
        gkrWhirVerifier = _deployGkrWhirVerifier(registry);
        proofBytes = vm.parseBytes(string.concat("0x", vm.readFile(PROOF_FIXTURE)));
    }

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

    /// The immutables, in declaration order: registry, setup data, setup runtime hash, final PC.
    function test_ImmutablesHoldTheConstructorArgumentsInDeclarationOrder() public view {
        uint256[][] memory slots = _immutableSlots();
        uint32 le = (finalPc << 24) | ((finalPc & 0xff00) << 8) | ((finalPc & 0xff0000) >> 8) | (finalPc >> 24);
        bytes32[4] memory expected = [
            bytes32(uint256(uint160(registry))),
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

    function test_RegistryAcceptsReportsUnderStaticcall() public view {
        (bool success, bytes memory result) = registry.staticcall(
            abi.encodeWithSignature("markVerified(bytes32,bytes32)", FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH)
        );
        assertTrue(success);
        assertEq(result.length, 0);
    }

    /// `IVerifier.verify` is `view`, so the verifier's report reaches its registry under STATICCALL.
    function test_ARegistryThatWritesStateFailsEveryProof() public {
        address recording = _deployGkrWhirVerifier(address(new RecordingRegistry()));
        ZKsyncOSAirbenderV3Verifier verifier = _harness(recording, _accepting(FIXTURE_CHAIN_HASH));
        uint256[] memory publicInputs = _publicInputs(FIXTURE_PUBLIC_INPUT);
        uint256[] memory proof = _proof(proofBytes);
        vm.expectRevert();
        // The state write halts the registry, which then consumes all the gas it was given: bound it.
        verifier.verify{gas: 50_000_000}(publicInputs, proof);
    }

    function test_AcceptsTheFixtureProof() public {
        ZKsyncOSAirbenderV3Verifier verifier = _harness(gkrWhirVerifier, _accepting(FIXTURE_CHAIN_HASH));
        assertTrue(verifier.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _proof(proofBytes)));
    }

    function test_RejectsAnotherPublicInput() public {
        ZKsyncOSAirbenderV3Verifier verifier = _harness(gkrWhirVerifier, _accepting(FIXTURE_CHAIN_HASH));
        assertFalse(verifier.verify(_publicInputs(bytes32(uint256(1) << 100)), _proof(proofBytes)));
    }

    function test_RejectsAnUnacceptedChainHash() public {
        ZKsyncOSAirbenderV3Verifier verifier = _harness(gkrWhirVerifier, _accepting(keccak256("another program")));
        assertFalse(verifier.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _proof(proofBytes)));
    }

    function test_ProductionChainHashesAcceptNothingYet() public {
        ZKsyncOSAirbenderV3Verifier verifier = new ZKsyncOSAirbenderV3Verifier(gkrWhirVerifier);
        assertFalse(verifier.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _proof(proofBytes)));
    }

    function test_RevertsOnATamperedProof() public {
        ZKsyncOSAirbenderV3Verifier verifier = _harness(gkrWhirVerifier, _accepting(FIXTURE_CHAIN_HASH));
        bytes memory tampered = bytes.concat(proofBytes);
        tampered[tampered.length / 2] ^= 0x01;
        vm.expectRevert();
        verifier.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _proof(tampered));
    }

    /// The fixture as the Airbender v3 section of a multi-proof, in both modes: `MultiProofVerifier` hands the rest
    /// of the proof to the Airbender v3 `ZKsyncOSVerifier`, whose one-batch fold is the fixture's public input.
    function testFuzz_MultiProofVerifierAcceptsTheFixtureAsItsAirbenderV3Section(bool _ziskDisabled) public {
        ziskDisabled = _ziskDisabled;
        IVerifier accepting = IVerifier(address(new AcceptingVerifier()));
        IVerifier airbenderV3 = new ZKsyncOSVerifier(_harness(gkrWhirVerifier, _accepting(FIXTURE_CHAIN_HASH)));
        MultiProofVerifier multiProof = new MultiProofVerifier(accepting, accepting, airbenderV3);

        uint256[] memory section = _proof(proofBytes);
        uint256 ziskLength = _ziskDisabled ? 0 : ZISK_SNARK_PROOF_LENGTH;
        // `[type, 0, N = 1, airbender (1), zisk, PLONK type, carried hash = 0, section]`.
        uint256[] memory proof = new uint256[](6 + ziskLength + section.length);
        proof[0] = _ziskDisabled
            ? ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE
            : ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE;
        proof[2] = 1;
        proof[4 + ziskLength] = ZKSYNC_OS_PLONK_VERIFICATION_TYPE;
        for (uint256 i = 0; i < section.length; ++i) {
            proof[6 + ziskLength + i] = section[i];
        }
        uint256[] memory publicInputs = new uint256[](1);
        publicInputs[0] = uint256(FIXTURE_PUBLIC_INPUT);
        assertTrue(multiProof.verify(publicInputs, proof));

        publicInputs[0] = uint256(1) << 100;
        vm.expectRevert(AirbenderV3VerificationFailed.selector);
        multiProof.verify(publicInputs, proof);
    }

    /// @dev Read by `MultiProofVerifier` from its caller, the chain in production.
    function disabledProofSystems() external view returns (DisabledProofSystems memory) {
        return DisabledProofSystems({boojum: false, airbender: false, zisk: ziskDisabled});
    }

    function test_AcceptsEveryPinnedChainHash() public {
        bytes32 publicInput = keccak256("folded batch range");
        bytes32[4] memory pins = [keccak256("0"), keccak256("1"), keccak256("2+"), keccak256("aggregated")];
        for (uint256 i = 0; i < pins.length; ++i) {
            address statement = address(new FixedOutputVerifier(abi.encode(publicInput, pins[i])));
            ZKsyncOSAirbenderV3Verifier verifier = _harness(statement, pins);
            assertTrue(verifier.verify(_publicInputs(publicInput), _proof(hex"00")));
        }
    }

    function test_RejectsMalformedVerifierOutput() public {
        address statement = address(new FixedOutputVerifier(abi.encode(FIXTURE_PUBLIC_INPUT)));
        ZKsyncOSAirbenderV3Verifier verifier = _harness(statement, _accepting(FIXTURE_CHAIN_HASH));
        vm.expectRevert(abi.encodeWithSelector(UnexpectedVerifierOutputLength.selector, 32));
        verifier.verify(_publicInputs(FIXTURE_PUBLIC_INPUT), _proof(hex"00"));
    }

    function test_RejectsMalformedProofWords() public {
        ZKsyncOSAirbenderV3Verifier verifier = _harness(gkrWhirVerifier, _accepting(FIXTURE_CHAIN_HASH));
        uint256[] memory publicInputs = _publicInputs(FIXTURE_PUBLIC_INPUT);

        vm.expectRevert(EmptyProofLength.selector);
        verifier.verify(publicInputs, new uint256[](1));

        uint256[] memory proof = _proof(proofBytes);
        proof[0] += 32;
        vm.expectRevert(InvalidProofFormat.selector);
        verifier.verify(publicInputs, proof);

        proof[0] = 0;
        vm.expectRevert(InvalidProofFormat.selector);
        verifier.verify(publicInputs, proof);
    }

    function test_RejectsSeveralPublicInputs() public {
        ZKsyncOSAirbenderV3Verifier verifier = _harness(gkrWhirVerifier, _accepting(FIXTURE_CHAIN_HASH));
        assertFalse(verifier.verify(new uint256[](2), _proof(proofBytes)));
    }

    function test_ConstructorRejectsAMissingVerifier() public {
        vm.expectRevert(ZeroAddress.selector);
        new ZKsyncOSAirbenderV3Verifier(address(0));
        address noCode = makeAddr("no code");
        vm.expectRevert(abi.encodeWithSelector(AddressHasNoCode.selector, noCode));
        new ZKsyncOSAirbenderV3Verifier(noCode);
    }

    function test_VerificationKeyHashCommitsToCodeAndChainHashes() public {
        bytes32[4] memory pins = _accepting(FIXTURE_CHAIN_HASH);
        ZKsyncOSAirbenderV3Verifier verifier = _harness(gkrWhirVerifier, pins);
        assertEq(verifier.verificationKeyHash(), keccak256(abi.encodePacked(gkrWhirVerifier.codehash, pins)));
        pins[3] = keccak256("another aggregated chain");
        assertTrue(_harness(gkrWhirVerifier, pins).verificationKeyHash() != verifier.verificationKeyHash());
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

    /// @dev The vendored `GkrWhirVerifier` over `_registry`, the setup data contract and the manifest's program values.
    function _deployGkrWhirVerifier(address _registry) internal returns (address) {
        return
            _create(
                bytes.concat(vm.getCode(VERIFIER_ARTIFACT), abi.encode(_registry, setupData, setupRuntimeHash, finalPc))
            );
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

    function _harness(
        address _gkrWhirVerifier,
        bytes32[4] memory _accepted
    ) internal returns (ZKsyncOSAirbenderV3Verifier) {
        return new ZKsyncOSAirbenderV3VerifierHarness(_gkrWhirVerifier, _accepted);
    }

    function _accepting(bytes32 _chainHash) internal pure returns (bytes32[4] memory accepted) {
        accepted[0] = _chainHash;
    }

    function _publicInputs(bytes32 _publicInput) internal pure returns (uint256[] memory publicInputs) {
        publicInputs = new uint256[](1);
        publicInputs[0] = uint256(_publicInput) >> PUBLIC_INPUT_SHIFT;
    }

    /// @dev `[byteLength, data...]`, the data packed big-endian into words and zero-padded.
    function _proof(bytes memory _bytes) internal pure returns (uint256[] memory proof) {
        uint256 words = (_bytes.length + 31) / 32;
        proof = new uint256[](words + 1);
        proof[0] = _bytes.length;
        bytes memory padded = bytes.concat(_bytes, new bytes(words * 32 - _bytes.length));
        for (uint256 i = 0; i < words; ++i) {
            uint256 word;
            assembly {
                word := mload(add(add(padded, 0x20), mul(i, 0x20)))
            }
            proof[i + 1] = word;
        }
    }
}
