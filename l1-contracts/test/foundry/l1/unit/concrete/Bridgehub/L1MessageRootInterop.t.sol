// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {L1MessageRoot} from "contracts/core/message-root/L1MessageRoot.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {INTEROP_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";

/// @notice What is left of interop in `L1MessageRoot` since v0.36.0 moved the flag to the `ChainRegistrationSender`.
/// The Bridgehub and the sender are mocked to isolate the message root; the sender's rules are in
/// `ChainRegistrationSenderFeatures.t.sol`, the end-to-end flow in `EnableInterop.t.sol` and the move across the
/// upgrade in `UpgradeTest_Local.t.sol`. See {protocol-docs/chain-features.md#upgrading-to-v0360}.
contract L1MessageRootInteropTest is Test {
    uint256 internal constant CHAIN_ID = 271;

    address internal bridgehub;
    address internal chainRegistrationSender;
    L1MessageRoot internal messageRoot;

    function setUp() public {
        bridgehub = makeAddr("bridgehub");
        chainRegistrationSender = makeAddr("chainRegistrationSender");

        // `initialize` requires a Bridgehub without chains.
        vm.mockCall(
            bridgehub,
            abi.encodeWithSelector(IBridgehubBase.getAllZKChainChainIDs.selector),
            abi.encode(new uint256[](0))
        );
        messageRoot = L1MessageRoot(
            address(
                new TransparentUpgradeableProxy(
                    address(new L1MessageRoot(bridgehub, makeAddr("chainAssetHandler"))),
                    makeAddr("proxyAdmin"),
                    abi.encodeCall(L1MessageRoot.initialize, ())
                )
            )
        );
        vm.mockCall(
            bridgehub,
            abi.encodeCall(IBridgehubBase.chainRegistrationSender, ()),
            abi.encode(chainRegistrationSender)
        );
    }

    /// @notice `isInteropEnabled` answers what the sender records, for the callers that still read it here.
    function testFuzz_isInteropEnabled_forwardsToTheSender(uint256 _chainId, bool _enabled) public {
        vm.mockCall(
            chainRegistrationSender,
            abi.encodeCall(IChainRegistrationSender.isChainFeatureEnabled, (_chainId, INTEROP_FEATURE)),
            abi.encode(_enabled)
        );
        vm.expectCall(
            chainRegistrationSender,
            abi.encodeCall(IChainRegistrationSender.isChainFeatureEnabled, (_chainId, INTEROP_FEATURE))
        );
        assertEq(messageRoot.isInteropEnabled(_chainId), _enabled);
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}
