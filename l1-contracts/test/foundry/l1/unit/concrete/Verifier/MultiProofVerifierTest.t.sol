// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    ProofSystem,
    DisabledProofSystems,
    ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE,
    ZISK_SNARK_PROOF_LENGTH
} from "contracts/common/Config.sol";

import {Test} from "forge-std/Test.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {IMultiProofVerifier} from "contracts/state-transition/chain-interfaces/IMultiProofVerifier.sol";
import {MultiProofVerifier} from "contracts/state-transition/verifiers/MultiProofVerifier.sol";
import {Ownable2Step} from "@openzeppelin/contracts-v4/access/Ownable2Step.sol";
import {MultiProofTestnetVerifier} from "contracts/state-transition/verifiers/MultiProofTestnetVerifier.sol";
import {ZiskTestnetVerifier} from "contracts/state-transition/verifiers/ZiskTestnetVerifier.sol";
import {ZKsyncOSVerifier} from "contracts/state-transition/verifiers/ZKsyncOSVerifier.sol";
import {ZKsyncOSTestnetVerifier} from "contracts/state-transition/verifiers/ZKsyncOSTestnetVerifier.sol";
import {
    EmptyProof,
    InvalidDisabledProofSystemsMask,
    NonZeroCarriedHash,
    ProofTooShort,
    InvalidMockProof,
    InvalidProofFormat,
    UnknownProofType,
    AirbenderVerificationFailed,
    AirbenderV3VerificationFailed,
    ZiskVerificationFailed,
    ZeroAddress
} from "contracts/common/L1ContractErrors.sol";

import {DeployCTML1OrGateway} from "deploy-scripts/ctm/DeployCTML1OrGateway.sol";

/// @dev Mock verifier that always returns true.
contract MockPassVerifier is IVerifier {
    function verify(uint256[] calldata, uint256[] calldata) external pure returns (bool) {
        return true;
    }
    function verificationKeyHash() external pure returns (bytes32) {
        return bytes32(uint256(1));
    }
}

/// @dev Mock verifier that always returns false.
contract MockFailVerifier is IVerifier {
    function verify(uint256[] calldata, uint256[] calldata) external pure returns (bool) {
        return false;
    }
    function verificationKeyHash() external pure returns (bytes32) {
        return bytes32(uint256(2));
    }
}

/// @dev Mock verifier that passes only when called with the expected
///      single-element public-inputs array. Used to assert the Airbender side
///      receives the previous_hash-seeded chain.
contract MockExpectArgsVerifier is IVerifier {
    uint256 public immutable EXPECTED_ARG;

    constructor(uint256 _expectedArg) {
        EXPECTED_ARG = _expectedArg;
    }

    function verify(uint256[] calldata _publicInputs, uint256[] calldata) external view returns (bool) {
        return _publicInputs.length == 1 && _publicInputs[0] == EXPECTED_ARG;
    }
    function verificationKeyHash() external pure returns (bytes32) {
        return bytes32(uint256(4));
    }
}

/// @dev Mock range verifier that passes only when it receives the RAW batch
///      public inputs (not a pre-chained single value) and exactly the SNARK-length
///      SNARK proof — i.e. exactly what the reconstructing range verifier
///      needs to rebuild the ZiSK public values itself.
contract MockExpectPublicInputsVerifier is IVerifier {
    bytes32 public immutable EXPECTED_PIS_HASH;

    constructor(uint256[] memory _pis) {
        EXPECTED_PIS_HASH = keccak256(abi.encode(_pis));
    }

    function verify(uint256[] calldata _publicInputs, uint256[] calldata) external view returns (bool) {
        return keccak256(abi.encode(_publicInputs)) == EXPECTED_PIS_HASH;
    }

    function verificationKeyHash() external pure returns (bytes32) {
        return bytes32(uint256(6));
    }
}

contract MockExpectZiskCallVerifier is IVerifier {
    bytes32 public immutable EXPECTED_PIS_HASH;

    constructor(uint256[] memory _pis) {
        EXPECTED_PIS_HASH = keccak256(abi.encode(_pis));
    }

    function verify(uint256[] calldata _publicInputs, uint256[] calldata _proof) external view returns (bool) {
        return _proof.length == ZISK_SNARK_PROOF_LENGTH && keccak256(abi.encode(_publicInputs)) == EXPECTED_PIS_HASH;
    }
    function verificationKeyHash() external pure returns (bytes32) {
        return bytes32(uint256(5));
    }
}

/// @notice Flow tests for MultiProofVerifier: the type-6 and type-7 decode, the
///         split into Airbender, ZiSK and Airbender v3 sections, the forwarding
///         of inputs, and the revert conditions. The ZiSK SNARK crypto
///         (public-values reconstruction and the pairing) is exercised against
///         real vectors/fixtures in MultiProofRangeVectorTest and
///         ZiskVerifierRealProofTest; here the range verifier is mocked.
contract MultiProofVerifierTest is Test {
    IMultiProofVerifier internal verifier;
    MultiProofTestnetVerifier internal testnetVerifier;
    MockPassVerifier internal passVerifier;
    MockFailVerifier internal failVerifier;

    /// @dev The verifier reads the requirement from its caller, which in
    ///      production is the chain's diamond. The test contract calls it
    ///      directly, so it stands in for that chain.
    uint8 internal disabledProofSystemsMask;

    function disabledProofSystems() external view returns (DisabledProofSystems memory) {
        return
            DisabledProofSystems({
                boojum: disabledProofSystemsMask & uint8(1 << uint8(ProofSystem.Boojum)) != 0,
                airbender: disabledProofSystemsMask & uint8(1 << uint8(ProofSystem.Airbender)) != 0,
                zisk: disabledProofSystemsMask & uint8(1 << uint8(ProofSystem.Zisk)) != 0
            });
    }

    function setUp() public {
        passVerifier = new MockPassVerifier();
        failVerifier = new MockFailVerifier();
        verifier = new MultiProofVerifier(
            IVerifier(address(passVerifier)),
            IVerifier(address(passVerifier)),
            IVerifier(address(passVerifier)),
            address(this),
            false
        );
        // MultiProofTestnetVerifier wraps MultiProofVerifier — adds mock proof support.
        testnetVerifier = new MultiProofTestnetVerifier(IVerifier(address(verifier)));
    }

    /// @dev A single-batch public-inputs array.
    function _singlePublicInputs() internal pure returns (uint256[] memory pis) {
        pis = new uint256[](1);
        pis[0] = 42;
    }

    /// @dev A 3-batch public-inputs array.
    function _rangePublicInputs() internal pure returns (uint256[] memory pis) {
        pis = new uint256[](3);
        pis[0] = 42;
        pis[1] = 43;
        pis[2] = 44;
    }

    /// @dev Build a type-7 proof: [type, prevHash, N, airbender[N], zisk[ZISK_SNARK_PROOF_LENGTH], airbenderV3[2]].
    ///      The ZiSK section is opaque here (the mock range verifier
    ///      reconstructs the public values it needs from the batch inputs).
    function _type7Proof(uint256 _previousHash, uint256 _airbenderLen) internal pure returns (uint256[] memory proof) {
        proof = _multiProof(
            ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE,
            _previousHash,
            _airbenderLen,
            ZISK_SNARK_PROOF_LENGTH
        );
    }

    /// @dev Build a type-6 proof: [type, prevHash, N, airbender[N], airbenderV3[2]].
    function _type6Proof(uint256 _previousHash, uint256 _airbenderLen) internal pure returns (uint256[] memory proof) {
        proof = _multiProof(ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE, _previousHash, _airbenderLen, 0);
    }

    function _multiProof(
        uint256 _type,
        uint256 _previousHash,
        uint256 _airbenderLen,
        uint256 _ziskLen
    ) internal pure returns (uint256[] memory proof) {
        proof = new uint256[](3 + _airbenderLen + _ziskLen + 2);
        proof[0] = _type;
        proof[1] = _previousHash;
        proof[2] = _airbenderLen;
        for (uint256 i = 3; i < proof.length; ++i) {
            proof[i] = 100 + i;
        }
    }

    function _fakeComponent(uint256 _publicInput) internal pure returns (uint256[] memory proof) {
        proof = new uint256[](ZISK_SNARK_PROOF_LENGTH);
        proof[0] = 3;
        proof[1] = 0;
        proof[2] = 13;
        proof[3] = _publicInput;
    }

    /// @dev Every section is its sub-verifier's canonical mock component.
    function _fakeAllProof(bool _withZisk, uint256 _publicInput) internal pure returns (uint256[] memory proof) {
        uint256 ziskLen = _withZisk ? ZISK_SNARK_PROOF_LENGTH : 0;
        proof = new uint256[](3 + 4 + ziskLen + 4);
        proof[0] = _withZisk
            ? ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE
            : ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE;
        proof[1] = 0;
        proof[2] = 4;
        _writeZKsyncOSMock(proof, 3, _publicInput);
        if (_withZisk) {
            uint256[] memory ziskProof = _fakeComponent(_publicInput);
            for (uint256 i = 0; i < ziskProof.length; ++i) {
                proof[7 + i] = ziskProof[i];
            }
        }
        _writeZKsyncOSMock(proof, 7 + ziskLen, _publicInput);
    }

    /// @dev The ZKsync OS testnet verifier's mock proof: [type=3, carried hash, magic(13), publicInput].
    function _writeZKsyncOSMock(uint256[] memory _proof, uint256 _at, uint256 _publicInput) internal pure {
        _proof[_at] = 3;
        _proof[_at + 1] = 0;
        _proof[_at + 2] = 13;
        _proof[_at + 3] = _publicInput;
    }

    // --- Deployment / config ---

    function test_deployment() public view {
        assertEq(address(verifier.AIRBENDER_VERIFIER()), address(passVerifier));
        assertEq(address(verifier.ZISK_RANGE_VERIFIER()), address(passVerifier));
        assertEq(address(verifier.AIRBENDER_V3_VERIFIER()), address(passVerifier));
    }

    function test_isTestnetVerifier_false() public view {
        assertFalse(verifier.isTestnetVerifier());
    }

    /// @dev The Airbender sub-verifier reports a key hash the others do not,
    ///      so this tells which one is forwarded: the Airbender one.
    function test_verificationKeyHash_isAirbenderKeyHash() public {
        MultiProofVerifier split = new MultiProofVerifier(
            IVerifier(address(passVerifier)),
            IVerifier(address(failVerifier)),
            IVerifier(address(failVerifier)),
            address(this),
            false
        );

        assertEq(split.verificationKeyHash(), passVerifier.verificationKeyHash());
    }

    // --- Proof-type gating ---

    function test_emptyProof_reverts() public {
        vm.expectRevert(EmptyProof.selector);
        verifier.verify(_singlePublicInputs(), new uint256[](0));
    }

    /// @dev A multi-proof shorter than its three header words is refused
    ///      before the Airbender length is read.
    function test_proofShorterThanHeader_reverts() public {
        uint256[] memory proof = new uint256[](2);
        proof[0] = ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE;

        vm.expectRevert(ProofTooShort.selector);
        verifier.verify(_singlePublicInputs(), proof);
    }

    function test_mockProof_rejected_in_prod() public {
        uint256[] memory publicInputs = _singlePublicInputs();

        uint256[] memory proof = new uint256[](4);
        proof[0] = 3;
        proof[1] = 0;
        proof[2] = 13;
        proof[3] = 42;

        vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, 3));
        verifier.verify(publicInputs, proof);
    }

    /// @dev The envelopes without an Airbender v3 section, type 2 (Airbender
    ///      alone) and type 5 (Airbender and ZiSK), are refused in both modes.
    function testFuzz_envelopesWithoutAirbenderV3_rejected(bool _ziskDisabled) public {
        disabledProofSystemsMask = _ziskDisabled ? uint8(1 << uint8(ProofSystem.Zisk)) : 0;
        uint256[2] memory types = [uint256(2), 5];
        for (uint256 i = 0; i < types.length; ++i) {
            uint256[] memory proof = _type7Proof(0, 2);
            proof[0] = types[i];
            vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, types[i]));
            verifier.verify(_singlePublicInputs(), proof);
        }
    }

    /// @dev The header word carries the proof type alone: this format holds no
    ///      verifier version, so every bit above the type field is reserved. A
    ///      payload that sets one would otherwise read as a plain type 7.
    function test_headerReservedBitsSet_rejected() public {
        uint256[] memory proof = _type7Proof(0, 2);
        proof[0] = (1 << 8) | ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE;

        vm.expectRevert(InvalidProofFormat.selector);
        verifier.verify(_singlePublicInputs(), proof);
    }

    function test_proofTooShort_reverts() public {
        uint256[] memory publicInputs = _singlePublicInputs();
        // Declares 2 Airbender words but does not carry the ZiSK SNARK words.
        uint256[] memory proof = new uint256[](3 + 2 + 10);
        proof[0] = ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE;
        proof[2] = 2;

        vm.expectRevert(ProofTooShort.selector);
        verifier.verify(publicInputs, proof);

        // Without ZiSK, declares more Airbender words than it carries.
        disabledProofSystemsMask = uint8(1 << uint8(ProofSystem.Zisk));
        proof[0] = ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE;
        proof[2] = proof.length - 2;

        vm.expectRevert(ProofTooShort.selector);
        verifier.verify(publicInputs, proof);
    }

    // --- Happy path / sub-verifier outcomes ---

    function test_multiProof_allPass() public {
        assertTrue(verifier.verify(_singlePublicInputs(), _type7Proof(0, 2)));
        assertTrue(verifier.verify(_rangePublicInputs(), _type7Proof(0, 2)));

        disabledProofSystemsMask = uint8(1 << uint8(ProofSystem.Zisk));
        assertTrue(verifier.verify(_singlePublicInputs(), _type6Proof(0, 2)));
        assertTrue(verifier.verify(_rangePublicInputs(), _type6Proof(0, 2)));
    }

    function test_multiProof_airbenderFails_reverts() public {
        MultiProofVerifier failing = new MultiProofVerifier(
            IVerifier(address(failVerifier)),
            IVerifier(address(passVerifier)),
            IVerifier(address(passVerifier)),
            address(this),
            false
        );

        vm.expectRevert(AirbenderVerificationFailed.selector);
        failing.verify(_singlePublicInputs(), _type7Proof(0, 2));
    }

    function test_multiProof_ziskFails_reverts() public {
        MultiProofVerifier failing = new MultiProofVerifier(
            IVerifier(address(passVerifier)),
            IVerifier(address(failVerifier)),
            IVerifier(address(passVerifier)),
            address(this),
            false
        );

        vm.expectRevert(ZiskVerificationFailed.selector);
        failing.verify(_singlePublicInputs(), _type7Proof(0, 2));
    }

    /// @dev Turning ZiSK off does not turn Airbender v3 off: a rejected
    ///      Airbender v3 proof fails the range in both modes.
    function test_multiProof_airbenderV3Fails_revertsInBothModes() public {
        MultiProofVerifier failing = new MultiProofVerifier(
            IVerifier(address(passVerifier)),
            IVerifier(address(passVerifier)),
            IVerifier(address(failVerifier)),
            address(this),
            false
        );

        vm.expectRevert(AirbenderV3VerificationFailed.selector);
        failing.verify(_singlePublicInputs(), _type7Proof(0, 2));

        disabledProofSystemsMask = uint8(1 << uint8(ProofSystem.Zisk));
        vm.expectRevert(AirbenderV3VerificationFailed.selector);
        failing.verify(_singlePublicInputs(), _type6Proof(0, 2));
    }

    /// @dev A chain that turns the requirement off settles without ZiSK: a
    ///      ZiSK verifier that rejects everything is not reached.
    function test_ziskDisabled_settlesWithoutZisk() public {
        MultiProofVerifier lane = new MultiProofVerifier(
            IVerifier(address(passVerifier)),
            IVerifier(address(failVerifier)),
            IVerifier(address(passVerifier)),
            address(this),
            false
        );

        vm.expectRevert(ZiskVerificationFailed.selector);
        lane.verify(_rangePublicInputs(), _type7Proof(0, 2));

        disabledProofSystemsMask = uint8(1 << uint8(ProofSystem.Zisk));
        assertTrue(lane.verify(_rangePublicInputs(), _type6Proof(0, 2)));
        vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, 7));
        lane.verify(_rangePublicInputs(), _type7Proof(0, 2));
    }

    /// @dev The verifier does not trust the stored mask: a value the setter could never write, such as
    ///      one clearing the Airbender lane while the owner does not allow it, is refused rather than acted on.
    function testFuzz_disabledProofSystems_rejectsUnsupportedFlags(bool _boojum, bool _zisk) public {
        disabledProofSystemsMask =
            (_boojum ? uint8(1 << uint8(ProofSystem.Boojum)) : uint8(1 << uint8(ProofSystem.Airbender))) |
            (_zisk ? uint8(1 << uint8(ProofSystem.Zisk)) : 0);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, disabledProofSystemsMask));
        verifier.verify(_rangePublicInputs(), _type7Proof(0, 2));
    }

    function test_testnet_realProofMode_followsChainSwitch() public {
        disabledProofSystemsMask = uint8(1 << uint8(ProofSystem.Zisk));
        assertEq(testnetVerifier.getProofMode(disabledProofSystemsMask), 6);
        assertTrue(testnetVerifier.verify(_singlePublicInputs(), _type6Proof(0, 2)));
        vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, 7));
        testnetVerifier.verify(_singlePublicInputs(), _type7Proof(0, 2));

        disabledProofSystemsMask = 0;
        assertEq(testnetVerifier.getProofMode(disabledProofSystemsMask), 7);
        vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, 6));
        testnetVerifier.verify(_singlePublicInputs(), _type6Proof(0, 2));
        assertTrue(testnetVerifier.verify(_singlePublicInputs(), _type7Proof(0, 2)));
    }

    // --- Opting out of Airbender v2 ---

    uint8 internal constant AIRBENDER_BIT = uint8(1 << uint8(ProofSystem.Airbender));
    uint8 internal constant ZISK_BIT = uint8(1 << uint8(ProofSystem.Zisk));

    function test_constructor_setsOwnerAndInitialGate() public {
        assertEq(Ownable2Step(address(verifier)).owner(), address(this));
        assertFalse(verifier.airbenderV2Optional());

        address governance = makeAddr("ctmGovernance");
        vm.expectEmit(false, false, false, true);
        emit IMultiProofVerifier.AirbenderV2OptionalSet(false, true);
        IMultiProofVerifier carried = new MultiProofVerifier(
            IVerifier(address(passVerifier)),
            IVerifier(address(passVerifier)),
            IVerifier(address(passVerifier)),
            governance,
            true
        );
        assertEq(Ownable2Step(address(carried)).owner(), governance);
        assertTrue(carried.airbenderV2Optional());
    }

    function test_constructor_rejectsZeroOwner() public {
        vm.expectRevert(ZeroAddress.selector);
        new MultiProofVerifier(
            IVerifier(address(passVerifier)),
            IVerifier(address(passVerifier)),
            IVerifier(address(passVerifier)),
            address(0),
            false
        );
    }

    function testFuzz_setAirbenderV2Optional_onlyOwner(address _caller, bool _value) public {
        vm.assume(_caller != address(this));
        vm.prank(_caller);
        vm.expectRevert("Ownable: caller is not the owner");
        verifier.setAirbenderV2Optional(_value);
        assertFalse(verifier.airbenderV2Optional());
    }

    function test_setAirbenderV2Optional_emitsAndSets() public {
        vm.expectEmit(address(verifier));
        emit IMultiProofVerifier.AirbenderV2OptionalSet(false, true);
        verifier.setAirbenderV2Optional(true);
        assertTrue(verifier.airbenderV2Optional());

        vm.expectEmit(address(verifier));
        emit IMultiProofVerifier.AirbenderV2OptionalSet(true, false);
        verifier.setAirbenderV2Optional(false);
        assertFalse(verifier.airbenderV2Optional());
    }

    /// @dev Every mask under both gate values: the ZiSK bit is always allowed,
    ///      the Airbender bit only while the gate is on, anything else never.
    function testFuzz_getProofMode_everyMaskAndGate(uint8 _mask, bool _airbenderV2Optional) public {
        verifier.setAirbenderV2Optional(_airbenderV2Optional);
        uint8 allowed = _airbenderV2Optional ? ZISK_BIT | AIRBENDER_BIT : ZISK_BIT;
        if (_mask & ~allowed != 0) {
            vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, _mask));
            verifier.getProofMode(_mask);
            return;
        }
        uint256 expected;
        if (_mask == 0) {
            expected = ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE;
        } else if (_mask == ZISK_BIT) {
            expected = ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE;
        } else if (_mask == AIRBENDER_BIT) {
            expected = ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE;
        } else {
            expected = ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE;
        }
        assertEq(verifier.getProofMode(_mask), expected);
        assertEq(testnetVerifier.getProofMode(_mask), expected);
    }

    function test_getProofMode_table() public {
        uint8 boojumBit = uint8(1 << uint8(ProofSystem.Boojum));
        assertEq(verifier.getProofMode(0), 7);
        assertEq(verifier.getProofMode(ZISK_BIT), 6);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, AIRBENDER_BIT));
        verifier.getProofMode(AIRBENDER_BIT);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, AIRBENDER_BIT | ZISK_BIT));
        verifier.getProofMode(AIRBENDER_BIT | ZISK_BIT);

        verifier.setAirbenderV2Optional(true);
        assertEq(verifier.getProofMode(0), 7);
        assertEq(verifier.getProofMode(ZISK_BIT), 6);
        assertEq(verifier.getProofMode(AIRBENDER_BIT), 9);
        assertEq(verifier.getProofMode(AIRBENDER_BIT | ZISK_BIT), 8);
        // Boojum stays rejected.
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, boojumBit | AIRBENDER_BIT));
        verifier.getProofMode(boojumBit | AIRBENDER_BIT);
    }

    /// @dev A chain that opted out proves with the Airbender v3 section alone
    ///      (type 8) or with ZiSK (type 9); the Airbender verifier is never called.
    function testFuzz_airbenderOptedOut_acceptsTheTypesWithoutAirbender(bool _withZisk) public {
        IMultiProofVerifier lane = _optionalLane(IVerifier(address(failVerifier)));
        disabledProofSystemsMask = _withZisk ? AIRBENDER_BIT : AIRBENDER_BIT | ZISK_BIT;
        uint256[] memory proof = _withoutAirbenderProof(_withZisk);
        assertEq(proof[0], lane.getProofMode(disabledProofSystemsMask));
        vm.expectCall(address(failVerifier), abi.encodeWithSelector(IVerifier.verify.selector), 0);
        assertTrue(lane.verify(_rangePublicInputs(), proof));
    }

    /// @dev An opted-out chain also takes the envelope with an Airbender
    ///      section, and verifies every section of it: the server can switch
    ///      formats on its own.
    function testFuzz_airbenderOptedOut_acceptsAndFullyVerifiesTheFullType(bool _withZisk) public {
        disabledProofSystemsMask = _withZisk ? AIRBENDER_BIT : AIRBENDER_BIT | ZISK_BIT;
        uint256[] memory full = _withZisk ? _type7Proof(0, 2) : _type6Proof(0, 2);

        assertTrue(_optionalLane(IVerifier(address(passVerifier))).verify(_rangePublicInputs(), full));
        IMultiProofVerifier failing = _optionalLane(IVerifier(address(failVerifier)));
        vm.expectRevert(AirbenderVerificationFailed.selector);
        failing.verify(_rangePublicInputs(), full);

        // The full type of the other ZiSK mode, and the other type without Airbender, stay refused.
        uint256[] memory otherFull = _withZisk ? _type6Proof(0, 2) : _type7Proof(0, 2);
        vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, otherFull[0]));
        failing.verify(_rangePublicInputs(), otherFull);
        uint256[] memory otherWithout = _withoutAirbenderProof(!_withZisk);
        vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, otherWithout[0]));
        failing.verify(_rangePublicInputs(), otherWithout);
    }

    /// @dev A chain that did not opt out never takes a type without Airbender.
    function testFuzz_airbenderRequired_rejectsTheTypesWithoutAirbender(bool _withZisk, bool _gate) public {
        verifier.setAirbenderV2Optional(_gate);
        disabledProofSystemsMask = _withZisk ? 0 : ZISK_BIT;
        for (uint256 i = 0; i < 2; ++i) {
            uint256[] memory proof = _withoutAirbenderProof(i == 0);
            vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, proof[0]));
            verifier.verify(_rangePublicInputs(), proof);
        }
    }

    /// @dev Turning the gate off again makes an opted-out chain fail, whatever
    ///      it submits, until its admin enables Airbender again.
    function testFuzz_airbenderOptedOut_failsOnceTheGateIsOff(bool _withZisk) public {
        verifier.setAirbenderV2Optional(true);
        disabledProofSystemsMask = _withZisk ? AIRBENDER_BIT : AIRBENDER_BIT | ZISK_BIT;
        uint256[] memory without = _withoutAirbenderProof(_withZisk);
        uint256[] memory full = _withZisk ? _type7Proof(0, 2) : _type6Proof(0, 2);
        assertTrue(verifier.verify(_rangePublicInputs(), without));
        assertTrue(verifier.verify(_rangePublicInputs(), full));

        verifier.setAirbenderV2Optional(false);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, disabledProofSystemsMask));
        verifier.verify(_rangePublicInputs(), without);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, disabledProofSystemsMask));
        verifier.verify(_rangePublicInputs(), full);
        vm.expectRevert(abi.encodeWithSelector(InvalidDisabledProofSystemsMask.selector, disabledProofSystemsMask));
        testnetVerifier.verify(_rangePublicInputs(), full);

        // The admin enables Airbender again: the full type settles.
        disabledProofSystemsMask = _withZisk ? 0 : ZISK_BIT;
        assertTrue(verifier.verify(_rangePublicInputs(), full));
    }

    /// @dev Without Airbender the ZiSK section starts right after the two
    ///      header words and Airbender v3 takes every remaining word.
    function testFuzz_withoutAirbender_subVerifiersReceiveExactSections(
        bool _withZisk,
        uint8 _airbenderV3Len,
        uint256 _seed
    ) public {
        uint256[] memory pis = _rangePublicInputs();
        uint256 ziskLen = _withZisk ? ZISK_SNARK_PROOF_LENGTH : 0;
        uint256 airbenderV3Start = 2 + ziskLen;
        uint256[] memory proof = new uint256[](airbenderV3Start + _airbenderV3Len);
        proof[0] = _withZisk
            ? ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE
            : ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE;
        for (uint256 i = 2; i < proof.length; ++i) {
            proof[i] = uint256(keccak256(abi.encode(_seed, i)));
        }
        disabledProofSystemsMask = _withZisk ? AIRBENDER_BIT : AIRBENDER_BIT | ZISK_BIT;

        MockPassVerifier airbender = new MockPassVerifier();
        MockPassVerifier zisk = new MockPassVerifier();
        MockPassVerifier airbenderV3 = new MockPassVerifier();
        MultiProofVerifier split = new MultiProofVerifier(
            IVerifier(address(airbender)),
            IVerifier(address(zisk)),
            IVerifier(address(airbenderV3)),
            address(this),
            true
        );

        vm.expectCall(address(airbender), abi.encodeWithSelector(IVerifier.verify.selector), 0);
        if (_withZisk) {
            vm.expectCall(
                address(zisk),
                abi.encodeCall(IVerifier.verify, (pis, _slice(proof, 2, airbenderV3Start))),
                1
            );
        } else {
            vm.expectCall(address(zisk), abi.encodeWithSelector(IVerifier.verify.selector), 0);
        }
        vm.expectCall(
            address(airbenderV3),
            abi.encodeCall(IVerifier.verify, (pis, _slice(proof, airbenderV3Start, proof.length))),
            1
        );
        assertTrue(split.verify(pis, proof));
    }

    function test_withoutAirbender_headerAndLengthChecks() public {
        verifier.setAirbenderV2Optional(true);
        disabledProofSystemsMask = AIRBENDER_BIT | ZISK_BIT;
        uint256[] memory proof = new uint256[](1);
        proof[0] = ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE;
        vm.expectRevert(ProofTooShort.selector);
        verifier.verify(_singlePublicInputs(), proof);

        proof = _withoutAirbenderProof(false);
        proof[1] = 1;
        vm.expectRevert(NonZeroCarriedHash.selector);
        verifier.verify(_singlePublicInputs(), proof);

        // With ZiSK the proof must carry the whole SNARK section.
        disabledProofSystemsMask = AIRBENDER_BIT;
        proof = new uint256[](2 + ZISK_SNARK_PROOF_LENGTH - 1);
        proof[0] = ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE;
        vm.expectRevert(ProofTooShort.selector);
        verifier.verify(_singlePublicInputs(), proof);
    }

    /// @dev A lane that lets chains opt out of Airbender v2, over `_airbender`.
    function _optionalLane(IVerifier _airbender) internal returns (IMultiProofVerifier) {
        return
            new MultiProofVerifier(
                _airbender,
                IVerifier(address(passVerifier)),
                IVerifier(address(passVerifier)),
                address(this),
                true
            );
    }

    /// @dev Build a type-9 (`_withZisk`) or type-8 proof: [type, 0, zisk[ZISK_SNARK_PROOF_LENGTH] (type 9), airbenderV3[2]].
    function _withoutAirbenderProof(bool _withZisk) internal pure returns (uint256[] memory proof) {
        uint256 ziskLen = _withZisk ? ZISK_SNARK_PROOF_LENGTH : 0;
        proof = new uint256[](2 + ziskLen + 2);
        proof[0] = _withZisk
            ? ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE
            : ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE;
        for (uint256 i = 2; i < proof.length; ++i) {
            proof[i] = 100 + i;
        }
    }

    // --- Forwarding to the sub-verifiers ---

    /// @dev The Airbender side receives the raw batch public inputs. The
    ///      wrapped ZKsync OS verifier owns the fold that the settlement layer
    ///      defines, so this contract hands them over whole.
    function test_airbender_receivesRawBatchInputs() public {
        uint256[] memory pis = _rangePublicInputs();

        MultiProofVerifier expecting = new MultiProofVerifier(
            IVerifier(address(new MockExpectPublicInputsVerifier(pis))),
            IVerifier(address(passVerifier)),
            IVerifier(address(passVerifier)),
            address(this),
            false
        );

        assertTrue(expecting.verify(pis, _type7Proof(0, 2)));
    }

    /// @dev The ZiSK range verifier receives the RAW batch public inputs (so it
    ///      can rebuild the self-contained seed-0 chain itself) and exactly the
    ///      SNARK section — never a pre-chained single value and never
    ///      the ten dropped public-values words.
    /// @dev A carried hash is refused before either side is reached, so the
    ///      proof carries zero in that slot.
    function test_zisk_receivesRawBatchInputsAndSnarkProof() public {
        uint256[] memory pis = _rangePublicInputs();
        MultiProofVerifier expecting = new MultiProofVerifier(
            IVerifier(address(passVerifier)),
            IVerifier(address(new MockExpectZiskCallVerifier(pis))),
            IVerifier(address(passVerifier)),
            address(this),
            false
        );

        assertTrue(expecting.verify(pis, _type7Proof(0, 2)));
    }

    /// @dev Each sub-verifier receives exactly its own section: the Airbender
    ///      words after the three header words, then the ZiSK SNARK words when
    ///      ZiSK is enabled, then every remaining word for Airbender v3. A chain
    ///      with ZiSK disabled never calls the ZiSK verifier.
    function testFuzz_subVerifiers_receiveExactSections(
        bool _withZisk,
        uint8 _airbenderLen,
        uint8 _airbenderV3Len,
        uint256 _seed
    ) public {
        uint256[] memory pis = _rangePublicInputs();
        uint256 ziskStart = 3 + uint256(_airbenderLen);
        uint256 ziskLen = _withZisk ? ZISK_SNARK_PROOF_LENGTH : 0;
        uint256 airbenderV3Start = ziskStart + ziskLen;
        uint256[] memory proof = new uint256[](airbenderV3Start + _airbenderV3Len);
        proof[0] = _withZisk
            ? ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE
            : ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE;
        proof[2] = _airbenderLen;
        for (uint256 i = 3; i < proof.length; ++i) {
            proof[i] = uint256(keccak256(abi.encode(_seed, i)));
        }
        disabledProofSystemsMask = _withZisk ? 0 : uint8(1 << uint8(ProofSystem.Zisk));

        MockPassVerifier airbender = new MockPassVerifier();
        MockPassVerifier zisk = new MockPassVerifier();
        MockPassVerifier airbenderV3 = new MockPassVerifier();
        MultiProofVerifier split = new MultiProofVerifier(
            IVerifier(address(airbender)),
            IVerifier(address(zisk)),
            IVerifier(address(airbenderV3)),
            address(this),
            false
        );

        vm.expectCall(address(airbender), abi.encodeCall(IVerifier.verify, (pis, _slice(proof, 3, ziskStart))), 1);
        if (_withZisk) {
            vm.expectCall(
                address(zisk),
                abi.encodeCall(IVerifier.verify, (pis, _slice(proof, ziskStart, airbenderV3Start))),
                1
            );
        } else {
            vm.expectCall(address(zisk), abi.encodeWithSelector(IVerifier.verify.selector), 0);
        }
        vm.expectCall(
            address(airbenderV3),
            abi.encodeCall(IVerifier.verify, (pis, _slice(proof, airbenderV3Start, proof.length))),
            1
        );
        assertTrue(split.verify(pis, proof));
    }

    function _slice(uint256[] memory _words, uint256 _from, uint256 _to) internal pure returns (uint256[] memory out) {
        out = new uint256[](_to - _from);
        for (uint256 i = 0; i < out.length; ++i) {
            out[i] = _words[_from + i];
        }
    }

    // --- Sub-verifier seen by the deployment tooling ---

    /// @dev The chain's verifier is a multi-proof wrapper, and the deployment
    ///      and upgrade tooling reads the PLONK sub-verifier off it. Both
    ///      wrappers must answer with the sub-verifier of the one ZKsync OS
    ///      verifier at the end of the wrapping chain, so this drives the real
    ///      tooling helper rather than the getter directly.
    function test_deployTooling_readsSubVerifierThroughWrappers() public {
        address plonk = address(new MockPassVerifier());
        ZKsyncOSVerifier airbenderVerifier = new ZKsyncOSVerifier(IVerifier(plonk));
        MultiProofVerifier multiProof = new MultiProofVerifier(
            IVerifier(address(airbenderVerifier)),
            IVerifier(address(new MockPassVerifier())),
            IVerifier(address(new MockPassVerifier())),
            address(this),
            false
        );
        MultiProofTestnetVerifier testnetWrapper = new MultiProofTestnetVerifier(IVerifier(address(multiProof)));

        (, address readPlonk) = DeployCTML1OrGateway.getSubVerifiers(address(multiProof));
        assertEq(readPlonk, plonk, "plonk through MultiProofVerifier");

        (, readPlonk) = DeployCTML1OrGateway.getSubVerifiers(address(testnetWrapper));
        assertEq(readPlonk, plonk, "plonk through MultiProofTestnetVerifier");
    }

    /// @dev An Airbender inner verifier that holds no sub-verifier has no answer
    ///      to give, so the read reverts rather than reporting a zero address the
    ///      tooling would treat as an unwired sub-verifier.
    function test_subVerifierRead_revertsWithoutZKsyncOSVerifier() public {
        vm.expectRevert();
        verifier.PLONK_VERIFIER();
    }

    // --- MultiProofTestnetVerifier(MultiProofVerifier) composition ---

    function test_testnet_emptyProof_accepted() public view {
        uint256[] memory proof = new uint256[](0);
        assertTrue(testnetVerifier.verify(_singlePublicInputs(), proof));
    }

    function test_testnet_mockProof_passes() public view {
        uint256[] memory proof = new uint256[](4);
        proof[0] = 3;
        proof[1] = 0;
        proof[2] = 13;
        proof[3] = uint256(42) >> 32;

        assertTrue(testnetVerifier.verify(_singlePublicInputs(), proof));
    }

    /// @dev The mock route must expect the value the settlement layer defines,
    ///      for one batch and for many. A mock proof built against a second fold
    ///      would pass here and be refused on a real chain.
    function test_testnet_mockProof_expectsTheSettlementLayerFold() public {
        ZKsyncOSVerifier settlementFold = new ZKsyncOSVerifier(IVerifier(address(passVerifier)));

        uint256[][] memory cases = new uint256[][](2);
        cases[0] = _singlePublicInputs();
        cases[1] = _rangePublicInputs();

        for (uint256 i = 0; i < cases.length; ++i) {
            uint256[] memory proof = new uint256[](4);
            proof[0] = 3;
            proof[1] = 0;
            proof[2] = 13;
            proof[3] = settlementFold.computeZKsyncOSHash(0, cases[i]);

            assertTrue(testnetVerifier.verify(cases[i], proof), "mock route rejected the settlement fold");
        }
    }

    /// @dev The carried-hash slot is reserved on the mock route too, so a mock
    ///      proof cannot open a continuation the real route refuses.
    function test_testnet_mockProof_revertsOnCarriedHash() public {
        uint256[] memory proof = new uint256[](4);
        proof[0] = 3;
        proof[1] = 1;
        proof[2] = 13;
        proof[3] = uint256(42) >> 32;

        vm.expectRevert(NonZeroCarriedHash.selector);
        testnetVerifier.verify(_singlePublicInputs(), proof);
    }

    function test_testnet_multiProof_delegated() public view {
        assertTrue(testnetVerifier.verify(_singlePublicInputs(), _type7Proof(0, 2)));
    }

    function test_testnet_singleProofType2_rejected() public {
        uint256[] memory proof = new uint256[](30);
        proof[0] = 2;

        vm.expectRevert(abi.encodeWithSelector(UnknownProofType.selector, 2));
        testnetVerifier.verify(_singlePublicInputs(), proof);
    }

    /// @dev FakeAll still exercises the decoder and every component binding in
    ///      both modes; each testnet sub-verifier accepts only its own canonical
    ///      mock component.
    function testFuzz_testnet_fakeAll_passes(bool _withZisk) public {
        MultiProofVerifier multiProof = new MultiProofVerifier(
            IVerifier(address(new ZKsyncOSTestnetVerifier(IVerifier(address(failVerifier))))),
            IVerifier(address(new ZiskTestnetVerifier(IVerifier(address(failVerifier))))),
            IVerifier(address(new ZKsyncOSTestnetVerifier(IVerifier(address(failVerifier))))),
            address(this),
            false
        );
        disabledProofSystemsMask = _withZisk ? 0 : uint8(1 << uint8(ProofSystem.Zisk));

        uint256[] memory publicInputs = _rangePublicInputs();
        uint256 folded = new ZKsyncOSVerifier(IVerifier(address(passVerifier))).computeZKsyncOSHash(0, publicInputs);

        assertTrue(multiProof.verify(publicInputs, _fakeAllProof(_withZisk, folded)));
    }

    /// @dev FakeZisk combines the ordinary Airbender and Airbender v3 proof
    ///      routes with the canonical ZiSK mock component in one type-7 envelope.
    function test_testnet_type7FakeZisk_passes() public {
        MultiProofVerifier multiProof = new MultiProofVerifier(
            IVerifier(address(new ZKsyncOSTestnetVerifier(IVerifier(address(passVerifier))))),
            IVerifier(address(new ZiskTestnetVerifier(IVerifier(address(failVerifier))))),
            IVerifier(address(new ZKsyncOSTestnetVerifier(IVerifier(address(passVerifier))))),
            address(this),
            false
        );

        uint256[] memory publicInputs = _rangePublicInputs();
        uint256 folded = new ZKsyncOSVerifier(IVerifier(address(passVerifier))).computeZKsyncOSHash(0, publicInputs);
        uint256[] memory proof = _type7Proof(0, 4);
        proof[3] = 2;
        proof[4] = 0;
        uint256[] memory fakeZisk = _fakeComponent(folded);
        for (uint256 i = 0; i < fakeZisk.length; ++i) {
            proof[7 + i] = fakeZisk[i];
        }
        proof[7 + ZISK_SNARK_PROOF_LENGTH] = 2;
        proof[8 + ZISK_SNARK_PROOF_LENGTH] = 0;

        assertTrue(multiProof.verify(publicInputs, proof));
    }
}

contract ZiskTestnetVerifierTest is Test {
    MockPassVerifier internal passVerifier;
    MockFailVerifier internal failVerifier;

    function setUp() public {
        passVerifier = new MockPassVerifier();
        failVerifier = new MockFailVerifier();
    }

    function _publicInputs() internal pure returns (uint256[] memory inputs) {
        inputs = new uint256[](3);
        inputs[0] = 42;
        inputs[1] = 43;
        inputs[2] = 44;
    }

    function _fakeProof(uint256 _foldedPublicInput) internal pure returns (uint256[] memory proof) {
        proof = new uint256[](ZISK_SNARK_PROOF_LENGTH);
        proof[0] = 3;
        proof[1] = 0;
        proof[2] = 13;
        proof[3] = _foldedPublicInput;
    }

    function test_fakeProof_acceptsCanonicalPaddedComponent() public {
        ZiskTestnetVerifier verifier = new ZiskTestnetVerifier(IVerifier(address(failVerifier)));
        uint256[] memory inputs = _publicInputs();
        uint256 folded = new ZKsyncOSVerifier(IVerifier(address(passVerifier))).computeZKsyncOSHash(0, inputs);

        assertTrue(verifier.verify(inputs, _fakeProof(folded)));
    }

    function test_fakeProof_rejectsMismatchedPublicInput() public {
        ZiskTestnetVerifier verifier = new ZiskTestnetVerifier(IVerifier(address(failVerifier)));

        vm.expectRevert(InvalidMockProof.selector);
        verifier.verify(_publicInputs(), _fakeProof(1));
    }

    function test_fakeProof_rejectsNonzeroPadding() public {
        ZiskTestnetVerifier verifier = new ZiskTestnetVerifier(IVerifier(address(failVerifier)));
        uint256[] memory inputs = _publicInputs();
        uint256 folded = new ZKsyncOSVerifier(IVerifier(address(passVerifier))).computeZKsyncOSHash(0, inputs);
        uint256[] memory proof = _fakeProof(folded);
        proof[ZISK_SNARK_PROOF_LENGTH - 1] = 1;

        vm.expectRevert(InvalidMockProof.selector);
        verifier.verify(inputs, proof);
    }

    function test_realProof_delegatesToInnerVerifier() public {
        ZiskTestnetVerifier verifier = new ZiskTestnetVerifier(IVerifier(address(passVerifier)));
        uint256[] memory proof = new uint256[](ZISK_SNARK_PROOF_LENGTH);
        proof[0] = 1;

        assertTrue(verifier.verify(_publicInputs(), proof));
    }

    /// @dev ZiSK proof words are field elements, not a typed envelope. A real
    ///      proof whose first word equals the mock type must still delegate
    ///      unless the complete mock marker is present.
    function test_realProof_startingWithMockType_delegatesToInnerVerifier() public {
        ZiskTestnetVerifier verifier = new ZiskTestnetVerifier(IVerifier(address(passVerifier)));
        uint256[] memory proof = new uint256[](ZISK_SNARK_PROOF_LENGTH);
        proof[0] = 3;
        proof[1] = 1;

        assertTrue(verifier.verify(_publicInputs(), proof));
    }

    function test_verificationKeyHash_delegatesToInnerVerifier() public {
        ZiskTestnetVerifier verifier = new ZiskTestnetVerifier(IVerifier(address(passVerifier)));

        assertEq(verifier.verificationKeyHash(), passVerifier.verificationKeyHash());
    }
}
