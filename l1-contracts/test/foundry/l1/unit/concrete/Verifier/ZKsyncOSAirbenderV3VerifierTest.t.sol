// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {ZKsyncOSAirbenderV3Verifier} from "contracts/state-transition/verifiers/ZKsyncOSAirbenderV3Verifier.sol";
import {ZKsyncOSAirbenderV3Registry} from "contracts/state-transition/verifiers/ZKsyncOSAirbenderV3Registry.sol";
import {
    AddressHasNoCode,
    EmptyProofLength,
    InvalidProofFormat,
    UnexpectedVerifierOutputLength,
    ZeroAddress
} from "contracts/common/L1ContractErrors.sol";
import {PUBLIC_INPUT_SHIFT} from "contracts/common/Config.sol";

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
    string internal constant VERIFIER_PIN = "../tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml";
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

    /// protocol-ops judges a deployed GkrWhirVerifier by its runtime with the immutables zeroed.
    function test_DeployedRuntimeMatchesTheReviewPin() public view {
        string memory pin = vm.readFile(VERIFIER_PIN);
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
        assertEq(keccak256(code), vm.parseTomlBytes32(pin, ".verifier[0].runtime_keccak256"));
        assertEq(code.length, vm.parseTomlUint(pin, ".verifier[0].runtime_length"));
        assertLe(code.length, EIP170_LIMIT);
    }

    /// protocol-ops' deployer plan admits a GkrWhirVerifier deployment only with this creation code.
    function test_CreationCodeMatchesTheReviewPin() public view {
        string memory pin = vm.readFile(VERIFIER_PIN);
        assertEq(
            keccak256(vm.getCode(VERIFIER_ARTIFACT)),
            vm.parseTomlBytes32(pin, ".verifier[0].creation_code_keccak256")
        );
    }

    /// protocol-ops holds the setup data contract and the verifier's program values to the same pin.
    function test_SetupDataMatchesTheReviewPin() public view {
        string memory pin = vm.readFile(VERIFIER_PIN);
        string memory manifest = vm.readFile(SETUP_MANIFEST);
        assertEq(
            keccak256(vm.parseJsonBytes(manifest, ".contract.initcode")),
            vm.parseTomlBytes32(pin, ".verifier[0].setup_initcode_keccak256")
        );
        assertEq(setupData.codehash, setupRuntimeHash);
        assertEq(setupRuntimeHash, vm.parseTomlBytes32(pin, ".verifier[0].setup_runtime_keccak256"));
        assertEq(uint256(finalPc), vm.parseTomlUint(pin, ".verifier[0].final_pc"));
        assertLe(setupData.code.length, EIP170_LIMIT);
    }

    /// protocol-ops reads the immutables in declaration order: registry, setup data, setup runtime hash, final PC.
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
