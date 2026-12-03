// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {
    ChainFeatureRules,
    ChainRegistrationSender
} from "contracts/core/chain-registration/ChainRegistrationSender.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IL1MessageRoot} from "contracts/core/message-root/IL1MessageRoot.sol";

/// @dev A test feature that the Bridgehub admin can set and that is sent to L2.
bytes32 constant L2_TEST_FEATURE = keccak256("l2TestFeature");

/// @notice The sender with a feature that is sent to L2. No production feature is yet, so the tests of that path run
/// on this one.
contract ChainRegistrationSenderWithTestFeatures is ChainRegistrationSender {
    constructor(
        IBridgehubBase _bridgehub,
        IL1MessageRoot _messageRoot
    ) ChainRegistrationSender(_bridgehub, _messageRoot) {}

    function _chainFeatureRules(bytes32 _feature) internal pure override returns (ChainFeatureRules memory) {
        if (_feature == L2_TEST_FEATURE) {
            return ChainFeatureRules({governanceOnly: false, sentToL2: true});
        }
        return super._chainFeatureRules(_feature);
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}
