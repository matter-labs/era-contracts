// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BeaconProxy} from "@openzeppelin/contracts-v4/proxy/beacon/BeaconProxy.sol";
import {IERC20} from "@openzeppelin/contracts-v4/token/ERC20/IERC20.sol";
import {L2NativeTokenVault} from "contracts/bridge/ntv/L2NativeTokenVault.sol";
import {IAssetHandler} from "contracts/bridge/interfaces/IAssetHandler.sol";
import {IBridgedStandardToken} from "contracts/bridge/interfaces/IBridgedStandardToken.sol";
import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {AssetIdMismatch, DeployingBridgedTokenForNativeToken} from "contracts/common/L1ContractErrors.sol";
import {L2_ASSET_ROUTER_ADDR, L2_NATIVE_TOKEN_VAULT_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {L2_ASSET_TRACKER} from "contracts/common/l2-helpers/L2ContractInterfaces.sol";
import {SharedL2ContractL1Deployer} from "./_SharedL2ContractL1Deployer.sol";

contract L2NativeTokenVaultBridgeMintL1Test is Test, SharedL2ContractL1Deployer {
    L2NativeTokenVault internal vault = L2NativeTokenVault(L2_NATIVE_TOKEN_VAULT_ADDR);

    function test_bridgeMint_preservesL1TokenAddress() external {
        _assertFirstMint(L1_CHAIN_ID, L1_CHAIN_ID, bytes32(uint256(uint160(L1_TOKEN_ADDRESS))));
    }

    function test_bridgeMint_zeroOriginDefaultsToL1() external {
        _assertFirstMint(L1_CHAIN_ID, 0, bytes32(uint256(uint160(L1_TOKEN_ADDRESS))));
    }

    function test_bridgeMint_namespacesOtherChainsByOrigin() external {
        uint256 origin = INTEROP_DESTINATION_CHAIN_ID;
        _assertFirstMint(origin, origin, keccak256(abi.encode(origin, L1_TOKEN_ADDRESS)));
    }

    function test_bridgeMint_revertsOnMismatchedAssetId() external {
        bytes32 expected = DataEncoding.encodeNTVAssetId(L1_CHAIN_ID, L1_TOKEN_ADDRESS);
        bytes32 supplied = DataEncoding.encodeNTVAssetId(INTEROP_DESTINATION_CHAIN_ID, L1_TOKEN_ADDRESS);
        bytes memory data = _mintData(L1_CHAIN_ID, makeAddr("receiver"), 1);

        vm.expectRevert(abi.encodeWithSelector(AssetIdMismatch.selector, expected, supplied));
        vm.prank(L2_ASSET_ROUTER_ADDR);
        vault.bridgeMint(L1_CHAIN_ID, supplied, data);
    }

    function test_bridgeMint_rejectsLocalTokenAsBridged() external {
        bytes32 assetId = DataEncoding.encodeNTVAssetId(block.chainid, L1_TOKEN_ADDRESS);
        bytes memory data = _mintData(block.chainid, makeAddr("receiver"), 1);

        vm.expectRevert(DeployingBridgedTokenForNativeToken.selector);
        vm.prank(L2_ASSET_ROUTER_ADDR);
        vault.bridgeMint(L1_CHAIN_ID, assetId, data);
    }

    function _assertFirstMint(uint256 _origin, uint256 _encodedOrigin, bytes32 _salt) internal {
        bytes32 assetId = DataEncoding.encodeNTVAssetId(_origin, L1_TOKEN_ADDRESS);
        // Derive the address independently so a matching change to prediction and deployment cannot pass.
        address expected = vm.computeCreate2Address(
            _salt,
            keccak256(abi.encodePacked(type(BeaconProxy).creationCode, abi.encode(vault.bridgedTokenBeacon(), ""))),
            address(vault)
        );
        assertEq(vault.calculateCreate2TokenAddress(_origin, L1_TOKEN_ADDRESS), expected);
        assertEq(expected.code.length, 0);
        assertEq(vault.tokenAddress(assetId), address(0));
        assertEq(vault.assetId(expected), bytes32(0));
        assertEq(vault.originChainId(assetId), 0);

        address receiver = makeAddr("receiver");
        uint256 amount = 1 ether;
        bytes memory data = _mintData(_encodedOrigin, receiver, amount);
        vm.expectEmit(expected);
        emit IBridgedStandardToken.BridgeInitialize(
            L1_TOKEN_ADDRESS,
            TOKEN_DEFAULT_NAME,
            TOKEN_DEFAULT_SYMBOL,
            TOKEN_DEFAULT_DECIMALS
        );
        vm.expectEmit(address(vault));
        emit IAssetHandler.BridgeMint(_origin, assetId, receiver, amount);
        vm.prank(L2_ASSET_ROUTER_ADDR);
        vault.bridgeMint(_origin, assetId, data);

        assertEq(vault.originChainId(assetId), _origin);
        assertEq(vault.tokenAddress(assetId), expected);
        assertEq(vault.assetId(expected), assetId);
        assertEq(vault.originToken(assetId), L1_TOKEN_ADDRESS);
        assertEq(IBridgedStandardToken(expected).nativeTokenVault(), address(vault));
        assertEq(IERC20(expected).balanceOf(receiver), amount);
        assertTrue(L2_ASSET_TRACKER.isAssetRegistered(assetId));
    }

    function _mintData(uint256 _encodedOrigin, address _receiver, uint256 _amount) internal returns (bytes memory) {
        bytes memory metadata = DataEncoding.encodeTokenData(
            _encodedOrigin,
            abi.encode(TOKEN_DEFAULT_NAME),
            abi.encode(TOKEN_DEFAULT_SYMBOL),
            abi.encode(TOKEN_DEFAULT_DECIMALS)
        );
        return DataEncoding.encodeBridgeMintData(makeAddr("depositor"), _receiver, L1_TOKEN_ADDRESS, _amount, metadata);
    }
}
