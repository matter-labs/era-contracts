// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {Ownable2Step} from "@openzeppelin/contracts-v4/access/Ownable2Step.sol";

import {
    EmptyProof,
    InvalidProofFormat,
    UnknownProofType,
    ProofTooShort,
    AirbenderVerificationFailed,
    AirbenderV3VerificationFailed,
    ZiskVerificationFailed,
    InvalidDisabledProofSystemsMask,
    NonZeroCarriedHash,
    ZeroAddress
} from "../../common/L1ContractErrors.sol";

import {IVerifier} from "../chain-interfaces/IVerifier.sol";
import {IZKsyncOSVerifier} from "../chain-interfaces/IZKsyncOSVerifier.sol";
import {IGetters} from "../chain-interfaces/IGetters.sol";
import {
    ProofSystem,
    DisabledProofSystems,
    ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE,
    ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE,
    ZISK_SNARK_PROOF_LENGTH
} from "../../common/Config.sol";

/// @title Multi-Proof Verifier
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Verifies the real proof format selected by each chain's ZiSK and Airbender (v2) switches.
/// @dev See {protocol-docs/multi-proof-verification.md}. The sub-verifiers are immutable. The one mutable value is
/// `airbenderV2Optional`, the gate the owner (CTM governance) sets to let chains opt out of Airbender v2.
contract MultiProofVerifier is IVerifier, IZKsyncOSVerifier, Ownable2Step {
    /// @notice Inner verifier for Airbender proofs, meaning Airbender v2. It is
    ///         the ZKsync OS verifier, which owns the PLONK sub-verifier that
    ///         this contract exposes.
    /// @dev Immutable: a settable sub-verifier would let one key point either
    ///      side at a contract that accepts everything, which is the one thing
    ///      requiring two proof systems exists to prevent. Replacing a
    ///      sub-verifier means deploying this contract again and repointing the
    ///      chain's verifier slot. The owner can only let chains drop this
    ///      verifier (`airbenderV2Optional`), never swap it.
    IVerifier public immutable AIRBENDER_VERIFIER;
    /// @notice Verifier for the aggregated ZiSK proof. It reconstructs the
    ///         ZiSK public values from its own pinned VKs and checks the SNARK
    ///         for every range size, single batch or many.
    IVerifier public immutable ZISK_RANGE_VERIFIER;
    /// @notice Inner verifier for Airbender v3 proofs: a ZKsync OS verifier
    ///         whose PLONK sub-verifier slot holds `ZKsyncOSAirbenderV3Verifier`.
    /// @dev Required in every mode. It has no `ProofSystem` bit, so a chain
    ///      admin cannot turn it off the way it turns off ZiSK: dropping it
    ///      takes a verifier without it, which only a protocol upgrade installs.
    IVerifier public immutable AIRBENDER_V3_VERIFIER;

    /// @notice Whether a chain may opt out of Airbender v2 by setting the `ProofSystem.Airbender` bit of its disabled
    ///         proof systems. That bit is Airbender v2 (`AIRBENDER_VERIFIER`). Airbender v3 has no such bit and is
    ///         always required, whatever this flag says.
    /// @dev Read at every verification: when the owner clears it, a chain that opted out fails to prove until its
    ///      admin enables Airbender v2 again.
    bool public airbenderV2Optional;

    /// @notice Emitted when the owner sets `airbenderV2Optional`.
    event AirbenderV2OptionalSet(bool oldAirbenderV2Optional, bool newAirbenderV2Optional);

    /// @param _airbenderVerifier The Airbender v2 (ZKsync OS) verifier.
    /// @param _ziskRangeVerifier The ZiSK range verifier.
    /// @param _airbenderV3Verifier The Airbender v3 (ZKsync OS) verifier.
    /// @param _owner The owner, CTM governance: the only account that sets `airbenderV2Optional`.
    /// @param _airbenderV2Optional The initial `airbenderV2Optional`, so that a verifier upgrade can carry it over.
    constructor(
        IVerifier _airbenderVerifier,
        IVerifier _ziskRangeVerifier,
        IVerifier _airbenderV3Verifier,
        address _owner,
        bool _airbenderV2Optional
    ) {
        if (_owner == address(0)) {
            revert ZeroAddress();
        }
        AIRBENDER_VERIFIER = _airbenderVerifier;
        ZISK_RANGE_VERIFIER = _ziskRangeVerifier;
        AIRBENDER_V3_VERIFIER = _airbenderV3Verifier;
        _transferOwnership(_owner);
        airbenderV2Optional = _airbenderV2Optional;
        emit AirbenderV2OptionalSet(false, _airbenderV2Optional);
    }

    /// @notice Sets whether chains may opt out of Airbender v2. Only the owner (CTM governance) can call it.
    /// @param _airbenderV2Optional Whether a chain may set the `ProofSystem.Airbender` (Airbender v2) bit of its
    /// disabled proof systems.
    function setAirbenderV2Optional(bool _airbenderV2Optional) external onlyOwner {
        emit AirbenderV2OptionalSet(airbenderV2Optional, _airbenderV2Optional);
        airbenderV2Optional = _airbenderV2Optional;
    }

    /// @inheritdoc IVerifier
    function verify(
        uint256[] calldata _publicInputs,
        uint256[] calldata _proof
    ) public view virtual override returns (bool) {
        return verifyForChain(msg.sender, _publicInputs, _proof);
    }

    /// @notice Verifies a proof using an explicitly supplied chain's policy.
    /// @param _chain Chain whose disabled proof systems determine the accepted format.
    /// @param _publicInputs Batch public inputs.
    /// @param _proof Encoded proof.
    /// @dev Used by the testnet wrapper to preserve its caller's context. The chain's
    /// executor calls `verify`, which always uses msg.sender as the chain.
    function verifyForChain(
        address _chain,
        uint256[] calldata _publicInputs,
        uint256[] calldata _proof
    ) public view returns (bool) {
        if (_proof.length == 0) {
            revert EmptyProof();
        }
        if (_proof[0] >> 8 != 0) {
            revert InvalidProofFormat();
        }
        uint256 proofType = _proof[0];
        DisabledProofSystems memory disabled = IGetters(_chain).disabledProofSystems();
        uint8 disabledMask = (disabled.boojum ? uint8(1 << uint8(ProofSystem.Boojum)) : 0) |
            (disabled.airbender ? uint8(1 << uint8(ProofSystem.Airbender)) : 0) |
            (disabled.zisk ? uint8(1 << uint8(ProofSystem.Zisk)) : 0);
        uint256 requiredType = getProofMode(disabledMask);
        bool optedOutOfAirbender = requiredType == ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE ||
            requiredType == ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE;
        bool withZisk = requiredType == ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE ||
            requiredType == ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE;
        bool withAirbender;
        if (proofType == requiredType) {
            withAirbender = !optedOutOfAirbender;
        } else if (
            optedOutOfAirbender &&
            proofType ==
                (
                    withZisk
                        ? ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE
                        : ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE
                )
        ) {
            // A chain that opted out of Airbender v2 still accepts the envelope with an Airbender section, and verifies
            // every section of it, so the server can switch formats without coordinating with the chain admin.
            withAirbender = true;
        } else {
            revert UnknownProofType(proofType);
        }
        return _verifyMultiProof(_publicInputs, _proof, withAirbender, withZisk);
    }

    /// @inheritdoc IZKsyncOSVerifier
    function isTestnetVerifier() external pure override returns (bool) {
        return false;
    }

    /// @inheritdoc IZKsyncOSVerifier
    /// @dev The ZiSK bit is always allowed, the Airbender bit only while `airbenderV2Optional`, and any other bit
    /// (Boojum) never.
    function getProofMode(uint8 _disabledProofSystems) public view returns (uint256) {
        uint8 ziskBit = uint8(1 << uint8(ProofSystem.Zisk));
        uint8 airbenderBit = uint8(1 << uint8(ProofSystem.Airbender));
        uint8 allowed = airbenderV2Optional ? ziskBit | airbenderBit : ziskBit;
        if (_disabledProofSystems & ~allowed != 0) {
            revert InvalidDisabledProofSystemsMask(_disabledProofSystems);
        }
        bool withZisk = _disabledProofSystems & ziskBit == 0;
        if (_disabledProofSystems & airbenderBit == 0) {
            return
                withZisk
                    ? ZKSYNC_OS_AIRBENDER_V3_ZISK_MULTI_PROOF_VERIFICATION_TYPE
                    : ZKSYNC_OS_AIRBENDER_V3_MULTI_PROOF_VERIFICATION_TYPE;
        }
        return
            withZisk
                ? ZKSYNC_OS_AIRBENDER_V3_ZISK_ONLY_MULTI_PROOF_VERIFICATION_TYPE
                : ZKSYNC_OS_AIRBENDER_V3_ONLY_VERIFICATION_TYPE;
    }

    /// @inheritdoc IVerifier
    function verificationKeyHash() external view override returns (bytes32) {
        return AIRBENDER_VERIFIER.verificationKeyHash();
    }

    /// @notice The PLONK sub-verifier of the wrapped ZKsync OS verifier.
    /// @dev The sub-verifier lives in the wrapped ZKsync OS verifier, so
    ///      deployment and upgrade tooling that introspects this contract
    ///      reads that one copy.
    // solhint-disable-next-line func-name-mixedcase
    function PLONK_VERIFIER() external view returns (IVerifier) {
        return IZKsyncOSVerifier(address(AIRBENDER_VERIFIER)).PLONK_VERIFIER();
    }

    /// @dev Verify a multi-proof containing an Airbender v3 sub-proof, an
    ///      Airbender one when `_withAirbender` and a ZiSK one when `_withZisk`.
    ///      With Airbender (types 6 and 7) the proof is
    ///      `[type, 0, N, airbender (N words), zisk (type 7 only), airbender v3 (the rest)]`;
    ///      without it (types 8 and 9) the `N` word goes with the section:
    ///      `[type, 0, zisk (type 9 only), airbender v3 (the rest)]`. The ZiSK
    ///      section is `ZISK_SNARK_PROOF_LENGTH` words.
    function _verifyMultiProof(
        uint256[] calldata _publicInputs,
        uint256[] calldata _proof,
        bool _withAirbender,
        bool _withZisk
    ) internal view returns (bool) {
        // proof[0] = type, proof[1] = carried hash, and with Airbender proof[2] = N
        if (_proof.length < (_withAirbender ? 3 : 2)) {
            revert ProofTooShort();
        }

        // The carried-hash slot holds a continuation input that the settlement
        // layer does not accept, so it stays reserved and must be zero.
        if (_proof[1] != 0) {
            revert NonZeroCarriedHash();
        }

        uint256 ziskStart = _withAirbender ? 3 + _proof[2] : 2;
        // The ZiSK section is the SNARK alone. The ZiSK public values are not
        // carried: the range verifier reconstructs them on-chain.
        uint256 airbenderV3Start = _withZisk ? ziskStart + ZISK_SNARK_PROOF_LENGTH : ziskStart;
        if (_proof.length < airbenderV3Start) {
            revert ProofTooShort();
        }

        // --- Airbender verification ---
        // The batch public inputs reach the ZKsync OS verifier whole. That
        // verifier owns the fold the settlement layer defines, so folding here
        // as well would apply the truncation of a one-element fold twice, and
        // the Airbender lane behind this wrapper would see a value the lane
        // without the wrapper never sees.
        if (_withAirbender && !AIRBENDER_VERIFIER.verify(_publicInputs, _proof[3:ziskStart])) {
            revert AirbenderVerificationFailed();
        }

        // --- ZiSK verification ---
        // Every range, single batch or many, is ONE aggregated proof. The
        // range verifier reconstructs the ZiSK public values from its own
        // pinned VKs and these batch public inputs (the self-contained seed-0
        // chain), then checks the SNARK. Nothing about the state transition is
        // read from the submitted proof, so the cross-proof binding is
        // inherent: a ZiSK proof attesting to a different transition would
        // reconstruct a different signal and fail here. Only the SNARK words
        // are passed through.
        if (_withZisk && !ZISK_RANGE_VERIFIER.verify(_publicInputs, _proof[ziskStart:airbenderV3Start])) {
            revert ZiskVerificationFailed();
        }

        // --- Airbender v3 verification ---
        // The section runs to the end of the proof, so no submitted word goes
        // unchecked. Its ZKsync OS verifier folds the batch public inputs as
        // the Airbender one does.
        if (!AIRBENDER_V3_VERIFIER.verify(_publicInputs, _proof[airbenderV3Start:])) {
            revert AirbenderV3VerificationFailed();
        }

        return true;
    }
}
