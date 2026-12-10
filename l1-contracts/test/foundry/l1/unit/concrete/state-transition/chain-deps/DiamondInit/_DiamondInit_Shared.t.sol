// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {Utils} from "foundry-test/l1/unit/concrete/Utils/Utils.sol";
import {UtilsFacet} from "foundry-test/l1/unit/concrete/Utils/UtilsFacet.sol";

import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";
import {EraMultiProofTestnetVerifier} from "contracts/state-transition/verifiers/EraMultiProofTestnetVerifier.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {IEraAirbenderV3Verifier} from "contracts/state-transition/chain-interfaces/IEraAirbenderV3Verifier.sol";
import {UtilsCallMockerTest} from "foundry-test/l1/unit/concrete/Utils/UtilsCallMocker.t.sol";
import {DummyBridgehub} from "contracts/dev-contracts/test/DummyBridgehub.sol";
import {InitializeData} from "contracts/state-transition/chain-interfaces/IDiamondInit.sol";

contract DiamondInitTest is UtilsCallMockerTest {
    Diamond.FacetCut[] internal facetCuts;
    address internal testnetVerifier =
        address(new EraMultiProofTestnetVerifier(IVerifier(address(0)), IEraAirbenderV3Verifier(address(0))));
    DummyBridgehub internal dummyBridgehub;
    InitializeData internal initializeData;

    function setUp() public virtual {
        facetCuts.push(
            Diamond.FacetCut({
                facet: address(new UtilsFacet()),
                action: Diamond.Action.Add,
                isFreezable: true,
                selectors: Utils.getUtilsFacetSelectors()
            })
        );
        dummyBridgehub = new DummyBridgehub();
        initializeData = Utils.makeInitializeData(address(dummyBridgehub));

        mockDiamondInitInteropCenterCallsWithAddress(address(dummyBridgehub), address(0), bytes32(0));
    }

    // add this to be excluded from coverage report
    function test() internal virtual override {}
}
