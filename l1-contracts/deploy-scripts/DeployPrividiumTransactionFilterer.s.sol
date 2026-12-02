// SPDX-License-Identifier: MIT

pragma solidity ^0.8.21;

import {PrividiumTransactionFilterer} from "../contracts/transactionFilterer/PrividiumTransactionFilterer.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";
import {AdminFunctions} from "./AdminFunctions.s.sol";
import {ChainInfoFromBridgehub, Utils} from "./utils/Utils.sol";
import {console} from "forge-std/console.sol";
import {Call} from "contracts/governance/Common.sol";
import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {TRANSACTION_FILTERING_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";

contract DeployPrividiumTransactionFilterer is AdminFunctions {
    /// @notice Returns the address to use as the deployer/owner for contracts.
    function getDeployerAddress() public view returns (address) {
        return tx.origin;
    }

    function run(address bridgehub, uint256 chainId, bool allowDeposits) external {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(bridgehub, chainId);

        vm.startBroadcast(getDeployerAddress());
        PrividiumTransactionFilterer impl = new PrividiumTransactionFilterer(chainInfo.l1AssetRouterProxy);
        address proxy = address(
            new TransparentUpgradeableProxy(
                address(impl),
                chainInfo.admin,
                abi.encodeCall(PrividiumTransactionFilterer.initialize, (getDeployerAddress()))
            )
        );
        vm.stopBroadcast();

        enableTransactionFiltering(bridgehub, chainId);
        super.setTransactionFilterer(bridgehub, chainId, proxy, true);
        PrividiumTransactionFilterer filtererProxy = PrividiumTransactionFilterer(proxy);

        vm.startBroadcast(getDeployerAddress());
        filtererProxy.grantWhitelist(chainInfo.admin);
        filtererProxy.setDepositsAllowed(allowDeposits);
        vm.stopBroadcast();

        console.log("PrividiumTransactionFilterer (proxy) deployed to:", proxy);
    }

    /// @notice Enables the chain's `TransactionFiltering` feature through the Bridgehub admin, unless it already is.
    /// See {protocol-docs/chain-features.md#features}.
    function enableTransactionFiltering(address _bridgehub, uint256 _chainId) public {
        address chainRegistrationSender = IL1Bridgehub(_bridgehub).chainRegistrationSender();
        if (
            IChainRegistrationSender(chainRegistrationSender).isChainFeatureEnabled(
                _chainId,
                TRANSACTION_FILTERING_FEATURE
            )
        ) {
            return;
        }
        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: chainRegistrationSender,
            value: 0,
            data: abi.encodeCall(
                IChainRegistrationSender.setChainFeatureEnabled,
                (_chainId, TRANSACTION_FILTERING_FEATURE, true)
            )
        });
        Utils.adminExecuteCalls(IL1Bridgehub(_bridgehub).admin(), address(0), calls);
    }
}
