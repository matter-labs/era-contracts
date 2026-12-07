// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {ZKsyncOSAirbenderV3Verifier} from "contracts/state-transition/verifiers/ZKsyncOSAirbenderV3Verifier.sol";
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

contract ZKsyncOSAirbenderV3VerifierTest is Test {
    string internal constant VERIFIER_ARTIFACT = "out-airbender-v3/GkrWhirVerifier.sol/GkrWhirVerifier.json";
    /// @dev The bytecode upstream generated for the vendored source (zksync-airbender#606, 6cef556b4). A mismatch
    /// means the source or the `airbender-v3-verifier` profile changed: re-pin in the same change as either.
    bytes32 internal constant RUNTIME_KECCAK256 = 0x43ed109472f52d0c535903c26b76d700ea4ca4b296455a53cad05e8e6637af3a;
    bytes32 internal constant CREATION_CODE_KECCAK256 =
        0x9a7f014c1d4edfaeb42488b5d905d0c54809af365888f3b0aa08677b5ed800c8;
    uint256 internal constant RUNTIME_LENGTH = 49_999;
    string internal constant PROOF_FIXTURE =
        "test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex";
    /// @dev The statement the fixture proves (zksync-airbender `verifier_evm/debug_data/ethproofs_soundcalc`): the
    /// test program's output registers x10..x17 and its recursion chain hash x18..x25.
    bytes32 internal constant FIXTURE_PUBLIC_INPUT = 0x9000000000000000000000000000000000000000000000000000000000000000;
    bytes32 internal constant FIXTURE_CHAIN_HASH = 0x32fd994f4971ce9d64ca6a93be9c9c894d46988e8a29afdf294b0e41d94d1823;

    address internal gkrWhirVerifier;
    bytes internal proofBytes;

    function setUp() public {
        bytes memory initCode = vm.getCode(VERIFIER_ARTIFACT);
        address deployed;
        assembly {
            deployed := create(0, add(initCode, 0x20), mload(initCode))
        }
        require(deployed != address(0), "GkrWhirVerifier deployment failed");
        gkrWhirVerifier = deployed;
        proofBytes = vm.parseBytes(string.concat("0x", vm.readFile(PROOF_FIXTURE)));
    }

    function test_DeployedRuntimeMatchesThePin() public view {
        assertEq(keccak256(gkrWhirVerifier.code), RUNTIME_KECCAK256);
        assertEq(gkrWhirVerifier.code.length, RUNTIME_LENGTH);
    }

    function test_CreationCodeMatchesThePin() public view {
        assertEq(keccak256(vm.getCode(VERIFIER_ARTIFACT)), CREATION_CODE_KECCAK256);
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
