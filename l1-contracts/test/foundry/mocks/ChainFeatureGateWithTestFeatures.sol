// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {ChainFeatureGate, ChainFeatureRules} from "contracts/core/chain-features/ChainFeatureGate.sol";
import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";

/// @dev A test feature that the Bridgehub admin can set and that is sent to L2.
bytes32 constant L2_TEST_FEATURE = keccak256("l2TestFeature");

/// @dev A test feature that the Bridgehub admin can set and that can't be disabled again.
bytes32 constant ONE_WAY_TEST_FEATURE = keccak256("oneWayTestFeature");

/// @notice The gate with two test features. No production feature is sent to L2, and none that the Bridgehub admin
/// sets is one-way, so the tests of those rules run on these.
contract ChainFeatureGateWithTestFeatures is ChainFeatureGate {
    constructor(IL1Bridgehub _bridgehub) ChainFeatureGate(_bridgehub) {}

    function _rules(bytes32 _feature) internal pure override returns (ChainFeatureRules memory) {
        if (_feature == L2_TEST_FEATURE) {
            return ChainFeatureRules({governanceOnly: false, oneWay: false, sentToL2: true});
        }
        if (_feature == ONE_WAY_TEST_FEATURE) {
            return ChainFeatureRules({governanceOnly: false, oneWay: true, sentToL2: false});
        }
        return super._rules(_feature);
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}
