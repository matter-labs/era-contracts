// SPDX-License-Identifier: MIT OR Apache-2.0
pragma solidity >=0.8.20 <0.9.0;

/// The registry every successfully verified statement is reported to (one call per proof).
interface IVerificationRegistry {
    /// `publicInput`     = final registers x10..x17 (a0..a7), each u32 LE, concatenated;
    /// `auxInput`        = final registers x18..x25 (s2..s9), same encoding: the recursion chain
    ///                     hash, which the verifier does not check — the registry must compare it
    ///                     with the expected chain of the program it accepts;
    /// The state of that chain (the registers after `auxInput`) is not reported: the verifier
    /// itself requires that the chain went through every step that precedes the wrap in its
    /// soundness mode, with the number of compression proofs of that mode, and that it has a
    /// bounded number of recursion layers.
    /// The registry must accept only approved verifier addresses (`msg.sender`). Check the
    /// verifier creation bytecode against the compiled artifact and its constructor arguments
    /// against the intended registry, setup address and program manifest before approval.
    function markVerified(bytes32 publicInput, bytes32 auxInput) external;
}
