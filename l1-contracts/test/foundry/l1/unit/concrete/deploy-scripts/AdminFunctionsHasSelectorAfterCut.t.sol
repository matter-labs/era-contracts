// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {AdminFunctions} from "deploy-scripts/AdminFunctions.s.sol";
import {IZKChain} from "contracts/state-transition/chain-interfaces/IZKChain.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";

/// @notice Stands in for the diamond's live selector routing.
contract MockChainLoupe {
    mapping(bytes4 selector => address facet) public facetAddress;

    function setFacetAddress(bytes4 _selector, address _facet) external {
        facetAddress[_selector] = _facet;
    }
}

contract AdminFunctionsSelectorHarness is AdminFunctions {
    function hasSelectorAfterCut(
        IZKChain _chain,
        Diamond.DiamondCutData memory _diamondCut,
        bytes4 _selector
    ) external view returns (bool) {
        return _hasSelectorAfterCut(_chain, _diamondCut.facetCuts, _selector);
    }
}

/// @notice Unit tests for the check `AdminFunctions.upgradeChainFromCTM` runs before it adds
/// `setZKsyncOSL1TxFiltering` after the cut.
contract AdminFunctionsHasSelectorAfterCutTest is Test {
    address internal constant FACET = address(0xFACE);
    address internal constant REPLACED_FACET = address(0xBEEF);
    bytes4 internal constant SETTER = IAdmin.setZKsyncOSL1TxFiltering.selector;

    AdminFunctionsSelectorHarness internal harness;
    MockChainLoupe internal chain;

    function setUp() public {
        harness = new AdminFunctionsSelectorHarness();
        chain = new MockChainLoupe();
    }

    function _facetCut(
        Diamond.Action _action,
        bytes4[] memory _selectors
    ) internal pure returns (Diamond.FacetCut memory) {
        return
            Diamond.FacetCut({
                facet: _action == Diamond.Action.Remove ? address(0) : FACET,
                action: _action,
                isFreezable: false,
                selectors: _selectors
            });
    }

    /// @dev The cut a CTM upgrade stores: remove every selector the chain has, then add the new facets'.
    function _cut(
        bytes4[] memory _removed,
        bytes4[] memory _added
    ) internal pure returns (Diamond.DiamondCutData memory) {
        Diamond.FacetCut[] memory facetCuts = new Diamond.FacetCut[](2);
        facetCuts[0] = _facetCut(Diamond.Action.Remove, _removed);
        facetCuts[1] = _facetCut(Diamond.Action.Add, _added);
        return Diamond.DiamondCutData({facetCuts: facetCuts, initAddress: address(0), initCalldata: ""});
    }

    function _selectorsWithoutSetter() internal pure returns (bytes4[] memory selectors) {
        selectors = new bytes4[](2);
        selectors[0] = IAdmin.setPendingAdmin.selector;
        selectors[1] = IGetters.getProtocolVersion.selector;
    }

    function _selectorsWithSetter() internal pure returns (bytes4[] memory selectors) {
        selectors = new bytes4[](3);
        selectors[0] = IAdmin.setPendingAdmin.selector;
        selectors[1] = SETTER;
        selectors[2] = IGetters.getProtocolVersion.selector;
    }

    function _hasSetterAfterCut(Diamond.DiamondCutData memory _diamondCut) internal view returns (bool) {
        return harness.hasSelectorAfterCut(IZKChain(address(chain)), _diamondCut, SETTER);
    }

    /// @dev A chain several versions behind gets the cut stored for its own version, which can land below
    /// the one that installs the setter. Enabling filtering after it would revert the whole multicall.
    function test_cutWithoutSetter_chainWithoutSetter_isFalse() public view {
        assertFalse(_hasSetterAfterCut(_cut(_selectorsWithoutSetter(), _selectorsWithoutSetter())));
    }

    function test_cutAddingSetter_isTrue() public view {
        assertTrue(_hasSetterAfterCut(_cut(_selectorsWithoutSetter(), _selectorsWithSetter())));
    }

    /// @dev An upgrade between two versions that both have the setter removes and re-adds it.
    function test_cutReaddingSetter_chainWithSetter_isTrue() public {
        chain.setFacetAddress(SETTER, FACET);
        assertTrue(_hasSetterAfterCut(_cut(_selectorsWithSetter(), _selectorsWithSetter())));
    }

    /// @dev A cut that leaves the facets alone (a verifier-only upgrade) keeps the chain's setter.
    function test_cutWithoutFacetChanges_chainWithSetter_isTrue() public {
        chain.setFacetAddress(SETTER, FACET);
        Diamond.DiamondCutData memory cut = Diamond.DiamondCutData({
            facetCuts: new Diamond.FacetCut[](0),
            initAddress: address(0),
            initCalldata: ""
        });
        assertTrue(_hasSetterAfterCut(cut));
    }

    function test_cutWithoutFacetChanges_chainWithoutSetter_isFalse() public view {
        Diamond.DiamondCutData memory cut = Diamond.DiamondCutData({
            facetCuts: new Diamond.FacetCut[](0),
            initAddress: address(0),
            initCalldata: ""
        });
        assertFalse(_hasSetterAfterCut(cut));
    }

    function test_cutRemovingSetter_chainWithSetter_isFalse() public {
        chain.setFacetAddress(SETTER, FACET);
        assertFalse(_hasSetterAfterCut(_cut(_selectorsWithSetter(), _selectorsWithoutSetter())));
    }

    function test_cutReplacingSetter_chainWithSetter_isTrue() public {
        chain.setFacetAddress(SETTER, REPLACED_FACET);
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = SETTER;
        Diamond.FacetCut[] memory facetCuts = new Diamond.FacetCut[](1);
        facetCuts[0] = _facetCut(Diamond.Action.Replace, selectors);
        Diamond.DiamondCutData memory cut = Diamond.DiamondCutData({
            facetCuts: facetCuts,
            initAddress: address(0),
            initCalldata: ""
        });
        assertTrue(_hasSetterAfterCut(cut));
    }

    /// @dev Only an `Add` installs a selector: one listed under `Remove` or `Replace` does not count.
    function test_setterOnlyInRemoveOrReplace_chainWithoutSetter_isFalse() public view {
        Diamond.FacetCut[] memory facetCuts = new Diamond.FacetCut[](2);
        facetCuts[0] = _facetCut(Diamond.Action.Remove, _selectorsWithSetter());
        facetCuts[1] = _facetCut(Diamond.Action.Replace, _selectorsWithSetter());
        Diamond.DiamondCutData memory cut = Diamond.DiamondCutData({
            facetCuts: facetCuts,
            initAddress: address(0),
            initCalldata: ""
        });
        assertFalse(_hasSetterAfterCut(cut));
    }
}
