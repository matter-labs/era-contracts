// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AdminTest} from "./_Admin_Shared.t.sol";
import {Utils} from "foundry-test/l1/unit/concrete/Utils/Utils.sol";
import {UtilsFacet} from "foundry-test/l1/unit/concrete/Utils/UtilsFacet.sol";

import {AdminFacet} from "contracts/state-transition/chain-deps/facets/Admin.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {L2DACommitmentScheme, PubdataContent} from "contracts/common/Config.sol";
import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {DummyBridgehub} from "contracts/dev-contracts/test/DummyBridgehub.sol";
import {InvalidDAForPermanentRollup, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {
    NotSettlementLayer,
    PublishingDAAlreadyRequired,
    PublishingDANotAllowed
} from "contracts/state-transition/L1StateTransitionErrors.sol";

/// @notice The publishing DA requirement on the Admin facet alone. Enabling interop with it is covered in
/// `EnableInterop.t.sol`. See {protocol-docs/interop-gating.md#publishing-da-requirement}.
contract PermanentlyRequirePublishingDATest is AdminTest {
    address internal admin;
    address internal blobsValidator;
    address internal validiumValidator;

    function setUp() public override {
        rollupDAManager = new RollupDAManager();
        blobsValidator = makeAddr("blobsValidator");
        validiumValidator = makeAddr("validiumValidator");
        rollupDAManager.updateDAPair(blobsValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS, true);

        Diamond.FacetCut[] memory facetCuts = new Diamond.FacetCut[](2);
        bytes4[] memory adminSelectors = new bytes4[](4);
        adminSelectors[0] = IAdmin.permanentlyRequirePublishingDA.selector;
        adminSelectors[1] = IAdmin.setDAValidatorPair.selector;
        adminSelectors[2] = IAdmin.setPubdataContent.selector;
        adminSelectors[3] = IAdmin.makePermanentRollup.selector;
        facetCuts[0] = Diamond.FacetCut({
            facet: address(new AdminFacet(block.chainid, rollupDAManager)),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: adminSelectors
        });
        facetCuts[1] = Diamond.FacetCut({
            facet: address(new UtilsFacet()),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: Utils.getUtilsFacetSelectors()
        });

        dummyBridgehub = new DummyBridgehub();
        mockDiamondInitInteropCenterCallsWithAddress(address(dummyBridgehub), address(0), bytes32(0));
        mockChainTypeManagerVerifier(testnetVerifier);
        address diamondProxy = Utils.makeDiamondProxy(facetCuts, address(dummyBridgehub));
        adminFacet = IAdmin(diamondProxy);
        utilsFacet = UtilsFacet(diamondProxy);
        admin = utilsFacet.util_getAdmin();
    }

    function _requireWithBlobsPair() internal {
        vm.prank(admin);
        adminFacet.setDAValidatorPair(blobsValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS);
        vm.prank(admin);
        adminFacet.permanentlyRequirePublishingDA();
    }

    function test_permanentlyRequirePublishingDA() public {
        vm.prank(admin);
        adminFacet.setDAValidatorPair(blobsValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS);

        vm.expectEmit(true, true, true, true, address(adminFacet));
        emit IAdmin.PublishingDARequired();
        vm.prank(admin);
        adminFacet.permanentlyRequirePublishingDA();

        assertTrue(utilsFacet.util_getPublishingDARequired());
    }

    function test_permanentlyRequirePublishingDA_revertWhen_validiumPair() public {
        vm.prank(admin);
        adminFacet.setDAValidatorPair(validiumValidator, L2DACommitmentScheme.EMPTY_NO_DA);

        vm.prank(admin);
        vm.expectRevert(PublishingDANotAllowed.selector);
        adminFacet.permanentlyRequirePublishingDA();

        assertFalse(utilsFacet.util_getPublishingDARequired());
    }

    /// @dev A chain created without a DA pair has none the `RollupDAManager` allows.
    function test_permanentlyRequirePublishingDA_revertWhen_noPair() public {
        vm.prank(admin);
        vm.expectRevert(PublishingDANotAllowed.selector);
        adminFacet.permanentlyRequirePublishingDA();
    }

    function test_permanentlyRequirePublishingDA_revertWhen_alreadyRequired() public {
        _requireWithBlobsPair();

        vm.prank(admin);
        vm.expectRevert(PublishingDAAlreadyRequired.selector);
        adminFacet.permanentlyRequirePublishingDA();
    }

    function test_permanentlyRequirePublishingDA_revertWhen_notAdmin() public {
        address notAdmin = makeAddr("notAdmin");
        vm.prank(notAdmin);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, notAdmin));
        adminFacet.permanentlyRequirePublishingDA();
    }

    function test_permanentlyRequirePublishingDA_revertWhen_settlingOnGateway() public {
        utilsFacet.util_setSettlementLayer(makeAddr("gatewayChain"));

        vm.prank(admin);
        vm.expectRevert(NotSettlementLayer.selector);
        adminFacet.permanentlyRequirePublishingDA();
    }

    function test_setDAValidatorPair_afterRequirement_revertWhen_validiumPair() public {
        _requireWithBlobsPair();

        vm.prank(admin);
        vm.expectRevert(PublishingDANotAllowed.selector);
        adminFacet.setDAValidatorPair(validiumValidator, L2DACommitmentScheme.EMPTY_NO_DA);

        assertEq(
            uint8(utilsFacet.util_getL2DACommimentScheme()),
            uint8(L2DACommitmentScheme.BLOBS_ZKSYNC_OS),
            "the blobs pair stays"
        );
    }

    /// @dev The pair has to stay publishing, not fixed: switching to another allowed pair is fine.
    function test_setDAValidatorPair_afterRequirement_allowedPair() public {
        _requireWithBlobsPair();
        address calldataValidator = makeAddr("calldataValidator");
        rollupDAManager.updateDAPair(calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256, true);

        vm.prank(admin);
        adminFacet.setDAValidatorPair(calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256);

        assertEq(
            uint8(utilsFacet.util_getL2DACommimentScheme()),
            uint8(L2DACommitmentScheme.PUBDATA_KECCAK256),
            "switched to the other allowed pair"
        );
    }

    /// @dev Unlike a permanent rollup, the requirement leaves the pubdata content free: a validium-priced chain
    /// keeps `LOGS_ONLY`, so only the L2->L1 log region, IMT leaves included, has to be published.
    function test_setPubdataContent_afterRequirement_logsOnlyAllowed() public {
        _requireWithBlobsPair();

        vm.prank(admin);
        adminFacet.setPubdataContent(PubdataContent.LOGS_ONLY);

        assertEq(uint8(utilsFacet.util_getPubdataContent()), uint8(PubdataContent.LOGS_ONLY));
    }

    /// @dev A permanent rollup that also has the requirement keeps its own error.
    function test_setDAValidatorPair_permanentRollupWithRequirement_revertsWithPermanentRollupError() public {
        _requireWithBlobsPair();
        vm.prank(admin);
        adminFacet.makePermanentRollup();

        vm.prank(admin);
        vm.expectRevert(InvalidDAForPermanentRollup.selector);
        adminFacet.setDAValidatorPair(validiumValidator, L2DACommitmentScheme.EMPTY_NO_DA);
    }

    // add this to be excluded from coverage report
    function test() internal virtual override {}
}
