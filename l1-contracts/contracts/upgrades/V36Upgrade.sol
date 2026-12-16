// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {DefaultUpgrade} from "./DefaultUpgrade.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @title V36Upgrade
/// @notice The v35 -> v36 per-chain upgrade engine: the default engine, plus the publishing DA check the departing v35
///         AdminFacet doesn't run after the cut. From v36 on, the AdminFacet runs it after every cut itself. See
///         {docs/interop-gating.md#publishing-da-requirement}.
contract V36Upgrade is DefaultUpgrade {
    /// @inheritdoc DefaultUpgrade
    /// @dev After the cuts, so it reads the RollupDAManager of the AdminFacet they install.
    function upgradeFromTransition(address _transition) public override returns (bytes32 result) {
        result = super.upgradeFromTransition(_transition);
        _requireInteropDAPairAllowed();
    }
}
