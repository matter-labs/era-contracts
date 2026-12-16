// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {DefaultCTMUpgrade} from "../default-upgrade/DefaultCTMUpgrade.s.sol";
import {DefaultTransitionReplacement} from "../default-upgrade/DefaultTransitionReplacement.s.sol";
import {ProtocolVersionFeatures} from "../../utils/ProtocolVersionFeatures.sol";

/// @notice The replacement of a transition committed on the v36 CTM: the default replacement, pinning the engine
///         `CTMUpgrade_v36` pins on the edge it replaces.
// solhint-disable-next-line contract-name-capwords
contract TransitionReplacement_v36 is DefaultTransitionReplacement {
    /// @inheritdoc DefaultCTMUpgrade
    /// @dev `V36Upgrade` on an edge into the first version whose AdminFacet checks an interop chain's DA pair after
    ///      the cut, which the departing AdminFacet doesn't.
    function deployUsedUpgradeContract() internal virtual override returns (address) {
        if (
            ProtocolVersionFeatures.introduces(
                getOldProtocolVersion(),
                getNewProtocolVersion(),
                ProtocolVersionFeatures.ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS
            )
        ) {
            return deploySimpleContract("V36Upgrade");
        }
        return super.deployUsedUpgradeContract();
    }

    function getCreationCalldata(string memory _contractName) internal view virtual override returns (bytes memory) {
        if (compareStrings(_contractName, "V36Upgrade")) {
            return abi.encode();
        }
        return super.getCreationCalldata(_contractName);
    }
}
