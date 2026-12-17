// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {GetDiamondCutData} from "deploy-scripts/utils/GetDiamondCutData.sol";

import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";

contract GetDiamondCutDataTest is Test {
    /// @dev Decodes the data of a real `NewChainCreationParams` log, with a cut of two facet cuts.
    function test_decodeNewChainCreationParams() public {
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = bytes4(0x11223344);
        selectors[1] = bytes4(0x55667788);
        Diamond.FacetCut[] memory facetCuts = new Diamond.FacetCut[](2);
        facetCuts[0] = Diamond.FacetCut({
            facet: makeAddr("facetA"),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: selectors
        });
        facetCuts[1] = Diamond.FacetCut({
            facet: makeAddr("facetB"),
            action: Diamond.Action.Remove,
            isFreezable: false,
            selectors: new bytes4[](0)
        });
        Diamond.DiamondCutData memory cut = Diamond.DiamondCutData({
            facetCuts: facetCuts,
            initAddress: makeAddr("init"),
            initCalldata: hex"deadbeef"
        });
        bytes memory forceDeployments = abi.encode(uint256(7), "force deployments");
        address genesisUpgrade = makeAddr("genesisUpgrade");

        vm.recordLogs();
        // solhint-disable-next-line func-named-parameters
        emit IChainTypeManager.NewChainCreationParams(
            genesisUpgrade,
            bytes32(uint256(1)),
            2,
            bytes32(uint256(3)),
            cut,
            keccak256(abi.encode(cut)),
            forceDeployments,
            keccak256(forceDeployments)
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], IChainTypeManager.NewChainCreationParams.selector);

        (bytes memory diamondCutData, bytes memory forceDeploymentsData) = GetDiamondCutData
            ._decodeNewChainCreationParams(logs[0].data);
        assertEq(diamondCutData, abi.encode(cut));
        assertEq(forceDeploymentsData, forceDeployments);
    }
}
