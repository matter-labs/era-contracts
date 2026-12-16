// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {ETH_TOKEN_ADDRESS} from "contracts/common/Config.sol";
import {PubdataPricingMode} from "contracts/state-transition/chain-deps/ZKChainStorage.sol";
import {ChainAdminOwnable} from "contracts/governance/ChainAdminOwnable.sol";
import {IChainAdminOwnable} from "contracts/governance/IChainAdminOwnable.sol";
import {PrividiumTransactionFilterer} from "contracts/transactionFilterer/PrividiumTransactionFilterer.sol";

import {DeployPrividiumTransactionFilterer} from "deploy-scripts/DeployPrividiumTransactionFilterer.s.sol";

import {InteropGatingDeployer} from "./_SharedInteropGatingDeployer.t.sol";
/// @notice The existing chain-admin opt-ins work without a chain feature. Enabling interop is in `EnableInterop.t.sol`.
contract ChainFeaturesTests is InteropGatingDeployer {
    uint256 internal constant VALIDIUM_CHAIN_ID = 20;

    uint256 internal chainId;
    function setUp() public {
        _deployInteropGatingEcosystem();
        chainId = zkChainIds[0];
    }

    /// @notice Prividium onboarding sets the chain's transaction filterer through its ChainAdminOwnable.
    function test_prividiumOnboarding_setsTransactionFilterer() public {
        address chain = getZKChainAddress(chainId);
        DeployPrividiumTransactionFilterer script = new DeployPrividiumTransactionFilterer();

        _handAdminToChainAdminOwnable(chain);
        script.run(address(addresses.bridgehub), chainId, true);

        address filterer = IGetters(chain).getTransactionFilterer();
        assertNotEq(filterer, address(0));
        assertTrue(PrividiumTransactionFilterer(filterer).depositsAllowed());
    }

    /// @notice Registration in validium mode still applies its pricing choice without a feature-enable step.
    function test_registerZKChain_validiumModeSetsPubdataPricing() public {
        uint256 validiumChainId = _deployZKChainInner(ETH_TOKEN_ADDRESS, VALIDIUM_CHAIN_ID, true);
        address chain = getZKChainAddress(validiumChainId);
        assertNotEq(chain, address(0));
        assertEq(uint8(IGetters(chain).getPubdataPricingMode()), uint8(PubdataPricingMode.Validium));
    }

    /// @dev `DeployPrividiumTransactionFilterer` sets the filterer through the chain's `ChainAdmin`, while the test
    /// chains' admin is an EOA.
    function _handAdminToChainAdminOwnable(address _chain) internal {
        ChainAdminOwnable chainAdmin = new ChainAdminOwnable(makeAddr("chainAdminOwner"), address(0));
        vm.prank(IGetters(_chain).getAdmin());
        IAdmin(_chain).setPendingAdmin(address(chainAdmin));
        IChainAdminOwnable.Call[] memory calls = new IChainAdminOwnable.Call[](1);
        calls[0] = IChainAdminOwnable.Call({target: _chain, value: 0, data: abi.encodeCall(IAdmin.acceptAdmin, ())});
        vm.prank(chainAdmin.owner());
        chainAdmin.multicall(calls, true);
    }

    // add this to be excluded from coverage report
    function test() internal override {}
}
