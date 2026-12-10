// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {EraMultiProofVerifier} from "contracts/state-transition/verifiers/EraMultiProofVerifier.sol";
import {EraVerifierFflonk} from "contracts/state-transition/verifiers/EraVerifierFflonk.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {IEraAirbenderV3Verifier} from "contracts/state-transition/chain-interfaces/IEraAirbenderV3Verifier.sol";
import {
    AIRBENDER_PROOF_SYSTEM_MASK,
    AIRBENDER_V3_PROOF_LENGTH,
    BOOJUM_FFLONK_PROOF_LENGTH,
    BOOJUM_PROOF_SYSTEM_MASK,
    ERA_MULTI_PROOF_TYPE
} from "contracts/common/Config.sol";
import {
    AirbenderVerificationFailed,
    BoojumVerificationFailed,
    InvalidDisabledProofSystemsMask,
    InvalidProofFormat,
    InvalidPublicInputsLength,
    UnknownVerifierType
} from "contracts/common/L1ContractErrors.sol";
import {
    ChainStub,
    RevealingAirbenderV3Verifier,
    RevealingVerifier,
    StubAirbenderV3Verifier,
    StubVerifier
} from "./VerifierStubs.sol";
import {EraAirbenderV3Verifier} from "contracts/state-transition/verifiers/EraAirbenderV3Verifier.sol";
import {EraAirbenderV3VerifierHarness, StatementReporter} from "./EraAirbenderV3Verifier.t.sol";
import {PUBLIC_INPUT_SHIFT} from "contracts/common/Config.sol";

contract EraMultiProofVerifierTest is Test {
    uint256 internal constant BOOJUM_PUBLIC_INPUT = uint256(keccak256("boojum-transition-hash"));
    /// @dev The Airbender v3 proof word: the unshifted public input the chain's prover recorded.
    bytes32 internal constant AIRBENDER_WORD = keccak256("airbender-transition-hash");
    uint256 internal constant AIRBENDER_PUBLIC_INPUT = uint256(AIRBENDER_WORD) >> PUBLIC_INPUT_SHIFT;
    uint256 internal constant PROOF_LENGTH = 1 + BOOJUM_FFLONK_PROOF_LENGTH + AIRBENDER_V3_PROOF_LENGTH;
    uint8 internal constant BOTH = BOOJUM_PROOF_SYSTEM_MASK | AIRBENDER_PROOF_SYSTEM_MASK;

    StubVerifier internal boojum;
    StubAirbenderV3Verifier internal airbender;
    StubVerifier internal rejecting;
    StubAirbenderV3Verifier internal unrecorded;
    EraMultiProofVerifier internal verifier;
    ChainStub internal chain;

    function setUp() public {
        boojum = new StubVerifier(true, keccak256("boojum-key"));
        airbender = new StubAirbenderV3Verifier(true, keccak256("airbender-key"));
        rejecting = new StubVerifier(false, bytes32(0));
        unrecorded = new StubAirbenderV3Verifier(false, bytes32(0));
        verifier = new EraMultiProofVerifier(IVerifier(address(boojum)), airbender);
        chain = new ChainStub();
    }

    function _publicInputs() internal pure returns (uint256[] memory pi) {
        pi = new uint256[](2);
        pi[0] = BOOJUM_PUBLIC_INPUT;
        pi[1] = AIRBENDER_PUBLIC_INPUT;
    }

    /// `[type, boojum(24 words), airbender v3 public input(1 word)]`.
    function _proof() internal pure returns (uint256[] memory proof) {
        proof = new uint256[](PROOF_LENGTH);
        proof[0] = ERA_MULTI_PROOF_TYPE;
        for (uint256 i = 0; i < BOOJUM_FFLONK_PROOF_LENGTH; ++i) {
            proof[1 + i] = 0xb0 + i;
        }
        proof[1 + BOOJUM_FFLONK_PROOF_LENGTH] = uint256(AIRBENDER_WORD);
    }

    function _withAirbender(IEraAirbenderV3Verifier _airbender) internal returns (EraMultiProofVerifier) {
        return new EraMultiProofVerifier(IVerifier(address(boojum)), _airbender);
    }

    function _withBoojum(IVerifier _boojum) internal returns (EraMultiProofVerifier) {
        return new EraMultiProofVerifier(_boojum, airbender);
    }

    // ============ Verification ============

    function test_constructor_setsVerifiers() public view {
        assertEq(address(verifier.BOOJUM_VERIFIER()), address(boojum));
        assertEq(address(verifier.AIRBENDER_VERIFIER()), address(airbender));
    }

    function test_acceptsWhenBothAccept() public view {
        assertTrue(chain.callVerify(verifier, _publicInputs(), _proof()));
    }

    function test_revertsWhenBoojumRejects() public {
        EraMultiProofVerifier v = _withBoojum(IVerifier(address(rejecting)));
        vm.expectRevert(BoojumVerificationFailed.selector);
        chain.callVerify(v, _publicInputs(), _proof());
    }

    function test_revertsWhenAirbenderHasNoRecord() public {
        EraMultiProofVerifier v = _withAirbender(unrecorded);
        vm.expectRevert(AirbenderVerificationFailed.selector);
        chain.callVerify(v, _publicInputs(), _proof());
    }

    function test_passesFirstPublicInputAndBoojumSegmentToBoojum() public {
        EraMultiProofVerifier v = _withBoojum(IVerifier(address(new RevealingVerifier())));
        vm.expectRevert(
            abi.encodeWithSelector(
                RevealingVerifier.Revealed.selector,
                BOOJUM_PUBLIC_INPUT,
                1,
                0xb0,
                BOOJUM_FFLONK_PROOF_LENGTH
            )
        );
        chain.callVerify(v, _publicInputs(), _proof());
    }

    /// The record is looked up for the calling chain.
    function test_asksAirbenderForTheCallingChainsRecord() public {
        EraMultiProofVerifier v = _withAirbender(new RevealingAirbenderV3Verifier());
        vm.expectRevert(
            abi.encodeWithSelector(RevealingAirbenderV3Verifier.Revealed.selector, address(chain), AIRBENDER_WORD)
        );
        chain.callVerify(v, _publicInputs(), _proof());
    }

    /// The Airbender word must shift to the Airbender public input, even when recorded.
    function test_revertsWhenTheAirbenderWordIsForAnotherPublicInput() public {
        uint256[] memory pi = _publicInputs();
        pi[1] = AIRBENDER_PUBLIC_INPUT + 1;
        vm.expectRevert(AirbenderVerificationFailed.selector);
        chain.callVerify(verifier, pi, _proof());
    }

    /// A garbage Boojum segment is refused by the real FFLONK verifier.
    function test_realBoojumVerifierRejectsGarbage() public {
        EraMultiProofVerifier v = _withBoojum(IVerifier(address(new EraVerifierFflonk())));
        vm.expectRevert();
        chain.callVerify(v, _publicInputs(), _proof());
    }

    // ============ Disabled proof systems ============

    function test_skipsAirbenderWhenChainDisabledIt() public {
        EraMultiProofVerifier v = _withAirbender(unrecorded);
        chain.setDisabledProofSystems(AIRBENDER_PROOF_SYSTEM_MASK);
        assertTrue(chain.callVerify(v, _publicInputs(), _proof()));
    }

    function test_skipsBoojumWhenChainDisabledIt() public {
        EraMultiProofVerifier v = _withBoojum(IVerifier(address(rejecting)));
        chain.setDisabledProofSystems(BOOJUM_PROOF_SYSTEM_MASK);
        assertTrue(chain.callVerify(v, _publicInputs(), _proof()));
    }

    function test_revertsWhenChainDisabledEverything() public {
        chain.setDisabledProofSystems(BOTH);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, BOTH));
        chain.callVerify(verifier, _publicInputs(), _proof());
    }

    /// The mask is read from `msg.sender` on every call.
    function test_maskIsReadPerCallingChain() public {
        EraMultiProofVerifier v = _withAirbender(unrecorded);
        ChainStub airbenderDisabled = new ChainStub();
        airbenderDisabled.setDisabledProofSystems(AIRBENDER_PROOF_SYSTEM_MASK);

        vm.expectRevert(AirbenderVerificationFailed.selector);
        chain.callVerify(v, _publicInputs(), _proof());
        assertTrue(airbenderDisabled.callVerify(v, _publicInputs(), _proof()));
    }

    /// A CTM deployed without an Airbender verifier requires Boojum only, and Boojum cannot then be disabled.
    function test_unwiredVerifierIsNotRequired() public {
        EraMultiProofVerifier v = _withAirbender(IEraAirbenderV3Verifier(address(0)));
        assertEq(v.supportedProofSystems(), BOOJUM_PROOF_SYSTEM_MASK);
        assertEq(v.requiredProofSystems(0), BOOJUM_PROOF_SYSTEM_MASK);
        assertTrue(chain.callVerify(v, _publicInputs(), _proof()));

        chain.setDisabledProofSystems(BOOJUM_PROOF_SYSTEM_MASK);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, BOOJUM_PROOF_SYSTEM_MASK));
        chain.callVerify(v, _publicInputs(), _proof());
    }

    // ============ Envelope ============

    /// Two public inputs regardless of the mask.
    function test_revertsOnWrongPublicInputCount() public {
        uint256[] memory one = new uint256[](1);
        one[0] = BOOJUM_PUBLIC_INPUT;
        vm.expectRevert(InvalidPublicInputsLength.selector);
        chain.callVerify(verifier, one, _proof());

        chain.setDisabledProofSystems(AIRBENDER_PROOF_SYSTEM_MASK);
        vm.expectRevert(InvalidPublicInputsLength.selector);
        chain.callVerify(verifier, one, _proof());
        chain.setDisabledProofSystems(0);

        uint256[] memory three = new uint256[](3);
        vm.expectRevert(InvalidPublicInputsLength.selector);
        chain.callVerify(verifier, three, _proof());
    }

    function test_revertsOnUnknownProofType() public {
        uint256[] memory proof = _proof();
        proof[0] = ERA_MULTI_PROOF_TYPE + 1;
        vm.expectRevert(UnknownVerifierType.selector);
        chain.callVerify(verifier, _publicInputs(), proof);
    }

    /// v0.34.1's type id at the new length.
    function test_revertsOnTheAirbenderV2ProofType() public {
        uint256[] memory proof = _proof();
        proof[0] = 4;
        vm.expectRevert(UnknownVerifierType.selector);
        chain.callVerify(verifier, _publicInputs(), proof);
    }

    /// v0.34.1's layout, `[4, boojum(24 words), airbender v2(44 words)]`.
    function test_revertsOnTheAirbenderV2Layout() public {
        uint256[] memory proof = new uint256[](1 + BOOJUM_FFLONK_PROOF_LENGTH + 44);
        proof[0] = 4;
        vm.expectRevert(InvalidProofFormat.selector);
        chain.callVerify(verifier, _publicInputs(), proof);
    }

    /// The envelope is fixed-size; anything else is refused, including an empty proof.
    function test_revertsOnWrongProofLength() public {
        vm.expectRevert(InvalidProofFormat.selector);
        chain.callVerify(verifier, _publicInputs(), new uint256[](0));

        uint256[] memory tooShort = new uint256[](PROOF_LENGTH - 1);
        tooShort[0] = ERA_MULTI_PROOF_TYPE;
        vm.expectRevert(InvalidProofFormat.selector);
        chain.callVerify(verifier, _publicInputs(), tooShort);

        uint256[] memory tooLong = new uint256[](PROOF_LENGTH + 1);
        tooLong[0] = ERA_MULTI_PROOF_TYPE;
        vm.expectRevert(InvalidProofFormat.selector);
        chain.callVerify(verifier, _publicInputs(), tooLong);
    }

    // ============ Discovery ============

    function test_reportsPolicy() public view {
        assertEq(verifier.supportedProofSystems(), BOTH);
        assertEq(verifier.requiredProofSystems(0), BOTH);
        assertEq(verifier.requiredProofSystems(AIRBENDER_PROOF_SYSTEM_MASK), BOOJUM_PROOF_SYSTEM_MASK);
        assertEq(verifier.requiredProofSystems(BOOJUM_PROOF_SYSTEM_MASK), AIRBENDER_PROOF_SYSTEM_MASK);
        assertEq(verifier.acceptedProofType(), ERA_MULTI_PROOF_TYPE);
        assertFalse(verifier.IS_TESTNET_VERIFIER());
    }

    function test_requiredSystemsRejectsTheAllDisabledMask() public {
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, BOTH));
        verifier.requiredProofSystems(BOTH);
    }

    /// `verificationKeyHash(type)`: 0 Boojum, 2 Airbender; the retired PLONK type 1 is refused.
    function test_reportsKeysByType() public {
        assertEq(verifier.verificationKeyHash(), keccak256("boojum-key"));
        assertEq(verifier.verificationKeyHash(0), keccak256("boojum-key"));
        assertEq(verifier.verificationKeyHash(2), keccak256("airbender-key"));

        vm.expectRevert(UnknownVerifierType.selector);
        verifier.verificationKeyHash(1);
    }
}

/// @notice `EraMultiProofVerifier` over a real `EraAirbenderV3Verifier`. Its `GkrWhirVerifier` is a `StatementReporter`
/// and this contract stands in for the `ValidatorTimelock`: `EraAirbenderV3VerifierTest` covers the real proof.
contract EraMultiProofVerifierAirbenderV3Test is Test {
    bytes32 internal constant CHAIN_HASH = keccak256("eravm chain");
    bytes32 internal constant AIRBENDER_PUBLIC_INPUT = keccak256("prev airbender commitment || airbender commitment");
    uint256 internal constant BOOJUM_PUBLIC_INPUT = uint256(keccak256("boojum")) >> PUBLIC_INPUT_SHIFT;

    EraAirbenderV3Verifier internal adapter;
    EraMultiProofVerifier internal verifier;
    ChainStub internal chain;
    ChainStub internal otherChain;

    function setUp() public {
        bytes32[3] memory accepted;
        accepted[0] = CHAIN_HASH;
        adapter = new EraAirbenderV3VerifierHarness(
            type(StatementReporter).creationCode,
            address(0),
            bytes32(0),
            0,
            address(this),
            accepted
        );
        verifier = new EraMultiProofVerifier(IVerifier(address(new StubVerifier(true, bytes32(0)))), adapter);
        chain = new ChainStub();
        otherChain = new ChainStub();
    }

    function _publicInputs() internal pure returns (uint256[] memory pi) {
        pi = new uint256[](2);
        pi[0] = BOOJUM_PUBLIC_INPUT;
        pi[1] = uint256(AIRBENDER_PUBLIC_INPUT) >> PUBLIC_INPUT_SHIFT;
    }

    function _proof() internal pure returns (uint256[] memory proof) {
        proof = new uint256[](1 + BOOJUM_FFLONK_PROOF_LENGTH + AIRBENDER_V3_PROOF_LENGTH);
        proof[0] = ERA_MULTI_PROOF_TYPE;
        proof[1 + BOOJUM_FFLONK_PROOF_LENGTH] = uint256(AIRBENDER_PUBLIC_INPUT);
    }

    function _record(ChainStub _chain) internal {
        adapter.submitProof(address(_chain), abi.encode(AIRBENDER_PUBLIC_INPUT, CHAIN_HASH));
    }

    function test_acceptsARecordedPublicInput() public {
        vm.expectRevert(AirbenderVerificationFailed.selector);
        chain.callVerify(verifier, _publicInputs(), _proof());

        _record(chain);
        assertTrue(chain.callVerify(verifier, _publicInputs(), _proof()));
    }

    /// Records are per chain: another chain's prover, which shares the CTM's timelock, cannot prove this chain's batch.
    function test_rejectsARecordOfAnotherChain() public {
        _record(otherChain);
        assertTrue(otherChain.callVerify(verifier, _publicInputs(), _proof()));
        vm.expectRevert(AirbenderVerificationFailed.selector);
        chain.callVerify(verifier, _publicInputs(), _proof());
    }

    /// Same shifted value, but not the recorded word.
    function test_rejectsAnUnrecordedWordWithTheSameShiftedValue() public {
        _record(chain);
        uint256[] memory proof = _proof();
        proof[1 + BOOJUM_FFLONK_PROOF_LENGTH] = uint256(AIRBENDER_PUBLIC_INPUT) ^ 1;
        vm.expectRevert(AirbenderVerificationFailed.selector);
        chain.callVerify(verifier, _publicInputs(), proof);
    }

    function test_rejectsARecordForAnotherBatch() public {
        _record(chain);
        uint256[] memory pi = _publicInputs();
        pi[1] = uint256(keccak256("another batch")) >> PUBLIC_INPUT_SHIFT;
        vm.expectRevert(AirbenderVerificationFailed.selector);
        chain.callVerify(verifier, pi, _proof());
    }

    function test_skipsAirbenderV3WhenChainDisabledIt() public {
        chain.setDisabledProofSystems(AIRBENDER_PROOF_SYSTEM_MASK);
        assertTrue(chain.callVerify(verifier, _publicInputs(), _proof()));
    }

    function test_airbenderKeyIsTheAdaptersCompositeHash() public view {
        assertEq(verifier.verificationKeyHash(2), adapter.verificationKeyHash());
        assertEq(address(verifier.AIRBENDER_VERIFIER()), address(adapter));
    }
}
