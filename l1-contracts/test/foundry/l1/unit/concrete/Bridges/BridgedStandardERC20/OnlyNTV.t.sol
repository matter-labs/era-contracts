// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BeaconProxy} from "@openzeppelin/contracts-v4/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts-v4/proxy/beacon/UpgradeableBeacon.sol";
import {IERC20} from "@openzeppelin/contracts-v4/token/ERC20/IERC20.sol";
import {BridgedStandardERC20} from "contracts/bridge/BridgedStandardERC20.sol";
import {IBridgedStandardToken} from "contracts/bridge/interfaces/IBridgedStandardToken.sol";
import {L2NativeTokenVault} from "contracts/bridge/ntv/L2NativeTokenVault.sol";
import {Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {L2_NATIVE_TOKEN_VAULT_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {TEST_CHAIN_ID} from "test/foundry/TestConstants.sol";

/// @dev Model the old bridge initializer, which recorded the origin token and minted before vaults existed.
contract PreVaultBridgedToken is BridgedStandardERC20 {
    function initializeLegacy(address _originToken, uint256 _amount) external initializer {
        __ERC20_init("Legacy Token", "OLD");
        l2Bridge = msg.sender;
        originToken = _originToken;
        _mint(msg.sender, _amount);
    }
}

contract BridgedStandardERC20OnlyNTVTest is Test {
    BridgedStandardERC20 internal token;
    address internal originToken;

    function setUp() public {
        originToken = makeAddr("origin token");
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(new PreVaultBridgedToken()));
        bytes memory init = abi.encodeCall(PreVaultBridgedToken.initializeLegacy, (originToken, 1 ether));
        token = BridgedStandardERC20(address(new BeaconProxy(address(beacon), init)));
        beacon.upgradeTo(address(new BridgedStandardERC20()));

        // Isolate the token upgrade from the L2 system deployment. The vault supplies the origin chain.
        L2NativeTokenVault vault = L2NativeTokenVault(L2_NATIVE_TOKEN_VAULT_ADDR);
        vm.mockCall(address(vault), abi.encodeWithSelector(vault.L1_CHAIN_ID.selector), abi.encode(TEST_CHAIN_ID));
        assertEq(token.originToken(), originToken);
        assertEq(token.nativeTokenVault(), address(0));
        assertEq(token.assetId(), bytes32(0));
        assertEq(token.balanceOf(address(this)), 1 ether);
    }

    function test_firstMintBindsLegacyTokenToVault() public {
        vm.expectEmit(address(token));
        emit IERC20.Transfer(address(0), address(this), 1 ether);
        vm.expectEmit(address(token));
        emit IBridgedStandardToken.BridgeMint(address(this), 1 ether);
        vm.prank(L2_NATIVE_TOKEN_VAULT_ADDR);
        token.bridgeMint(address(this), 1 ether);

        _assertMigrated(2 ether);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, address(this)));
        token.bridgeMint(address(this), 1 ether);
        _assertMigrated(2 ether);
    }

    function test_firstBurnBindsLegacyTokenToVault() public {
        vm.expectEmit(address(token));
        emit IERC20.Transfer(address(this), address(0), 1 ether);
        vm.expectEmit(address(token));
        emit IBridgedStandardToken.BridgeBurn(address(this), 1 ether);
        vm.prank(L2_NATIVE_TOKEN_VAULT_ADDR);
        token.bridgeBurn(address(this), 1 ether);

        _assertMigrated(0);
    }

    function test_unauthorizedFirstMintRollsBackMigration() public {
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, address(this)));
        token.bridgeMint(address(this), 1 ether);
        assertEq(token.nativeTokenVault(), address(0));
        assertEq(token.assetId(), bytes32(0));
        assertEq(token.totalSupply(), 1 ether);
        assertEq(token.balanceOf(address(this)), 1 ether);
    }

    function _assertMigrated(uint256 _supply) private view {
        assertEq(token.nativeTokenVault(), L2_NATIVE_TOKEN_VAULT_ADDR);
        assertEq(token.assetId(), DataEncoding.encodeNTVAssetId(TEST_CHAIN_ID, originToken));
        assertEq(token.originToken(), originToken);
        assertEq(token.totalSupply(), _supply);
        assertEq(token.balanceOf(address(this)), _supply);
    }
}
