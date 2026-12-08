// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

/// @title MockProxyUpgradeInitImpl
/// @notice Test-only implementation exercising the fixed `initializeUpgrade()` reinitializer
///         path: a row's `callInitializeUpgrade` boolean must trigger exactly one argument-less
///         call, atomically with the implementation swap. The stored counter is what the tests
///         assert; what a real reinitializer may read is in {IUpgradeInit.sol}.
/// @dev Not replay-safe: production implementations MUST be (see {IUpgradeInit.sol}); these
///      tests assert the call count instead.
contract MockProxyUpgradeInitImpl {
    uint256 public initializeUpgradeCalls;

    function initializeUpgrade() external {
        ++initializeUpgradeCalls;
    }

    function version() external pure returns (uint256) {
        return 42;
    }
}
