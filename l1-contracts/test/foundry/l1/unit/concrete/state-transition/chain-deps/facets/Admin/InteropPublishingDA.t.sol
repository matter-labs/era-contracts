// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AdminTest} from "./_Admin_Shared.t.sol";
import {Utils} from "foundry-test/l1/unit/concrete/Utils/Utils.sol";
import {UtilsFacet} from "foundry-test/l1/unit/concrete/Utils/UtilsFacet.sol";

import {AdminFacet} from "contracts/state-transition/chain-deps/facets/Admin.sol";
import {ZKChainBase} from "contracts/state-transition/chain-deps/facets/ZKChainBase.sol";
import {GettersFacet} from "contracts/state-transition/chain-deps/facets/Getters.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {L2DACommitmentScheme, PubdataContent} from "contracts/common/Config.sol";
import {L2_BRIDGEHUB_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {INTEROP_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";
import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {DummyBridgehub} from "contracts/dev-contracts/test/DummyBridgehub.sol";
import {AddressHasNoCode, InvalidDAForPermanentRollup} from "contracts/common/L1ContractErrors.sol";
import {PublishingDANotAllowed} from "contracts/state-transition/L1StateTransitionErrors.sol";

/// @notice A diamond-cut initializer that writes the DA validator pair without `setDAValidatorPair`'s check.
contract DAValidatorPairOverwrite is ZKChainBase {
    function overwriteDAValidatorPair(
        address _l1DAValidator,
        L2DACommitmentScheme _l2DACommitmentScheme
    ) external returns (bytes32) {
        s.l1DAValidator = _l1DAValidator;
        s.l2DACommitmentScheme = _l2DACommitmentScheme;
        return Diamond.DIAMOND_INIT_SUCCESS_RETURN_VALUE;
    }
}

/// @notice The publishing DA requirement of a chain with interop enabled, on the Admin facet alone. The interop
/// flag is set on the dummy Bridgehub, which doubles as the `ChainRegistrationSender`; enabling interop itself is
/// covered in `EnableInterop.t.sol`. See {docs/interop-gating.md#publishing-da-requirement}.
contract InteropPublishingDATest is AdminTest {
    address internal admin;
    address internal chainTypeManager;
    address internal blobsValidator;
    address internal validiumValidator;
    IGetters internal getters;

    function setUp() public override {
        rollupDAManager = new RollupDAManager();
        blobsValidator = makeAddr("blobsValidator");
        validiumValidator = makeAddr("validiumValidator");
        rollupDAManager.updateDAPair(blobsValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS, true);

        Diamond.FacetCut[] memory facetCuts = new Diamond.FacetCut[](3);
        facetCuts[0] = Diamond.FacetCut({
            facet: address(new AdminFacet(block.chainid, rollupDAManager)),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: _adminSelectors()
        });
        facetCuts[1] = Diamond.FacetCut({
            facet: address(new UtilsFacet()),
            action: Diamond.Action.Add,
            isFreezable: true,
            selectors: Utils.getUtilsFacetSelectors()
        });
        bytes4[] memory getterSelectors = new bytes4[](1);
        getterSelectors[0] = IGetters.getDAValidatorPair.selector;
        facetCuts[2] = Diamond.FacetCut({
            facet: address(new GettersFacet()),
            action: Diamond.Action.Add,
            isFreezable: false,
            selectors: getterSelectors
        });

        dummyBridgehub = new DummyBridgehub();
        mockDiamondInitInteropCenterCallsWithAddress(address(dummyBridgehub), address(0), bytes32(0));
        mockChainTypeManagerVerifier(testnetVerifier);
        address diamondProxy = Utils.makeDiamondProxy(facetCuts, address(dummyBridgehub));
        adminFacet = IAdmin(diamondProxy);
        getters = IGetters(diamondProxy);
        utilsFacet = UtilsFacet(diamondProxy);
        admin = utilsFacet.util_getAdmin();
        chainTypeManager = utilsFacet.util_getChainTypeManager();

        vm.prank(admin);
        adminFacet.setDAValidatorPair(blobsValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS);
    }

    function _adminSelectors() internal pure returns (bytes4[] memory selectors) {
        selectors = new bytes4[](5);
        selectors[0] = IAdmin.setDAValidatorPair.selector;
        selectors[1] = IAdmin.setPubdataContent.selector;
        selectors[2] = IAdmin.makePermanentRollup.selector;
        selectors[3] = IAdmin.executeUpgrade.selector;
        selectors[4] = IAdmin.getRollupDAManager.selector;
    }

    function _enableInterop() internal {
        dummyBridgehub.setChainFeatureEnabled(utilsFacet.util_getChainId(), INTEROP_FEATURE, true);
    }

    /// @dev A cut replacing the AdminFacet with one built over `_rollupDAManager`.
    function _adminFacetReplacement(
        RollupDAManager _rollupDAManager
    ) internal returns (Diamond.DiamondCutData memory cutData) {
        Diamond.FacetCut[] memory facetCuts = new Diamond.FacetCut[](1);
        facetCuts[0] = Diamond.FacetCut({
            facet: address(new AdminFacet(block.chainid, _rollupDAManager)),
            action: Diamond.Action.Replace,
            isFreezable: true,
            selectors: _adminSelectors()
        });
        cutData = Diamond.DiamondCutData({facetCuts: facetCuts, initAddress: address(0), initCalldata: ""});
    }

    /// @dev A cut routing only `_selector` to an AdminFacet built over `_rollupDAManager`, which `Diamond` allows.
    function _adminSelectorReplacement(
        RollupDAManager _rollupDAManager,
        bytes4 _selector
    ) internal returns (Diamond.DiamondCutData memory cutData) {
        cutData = _adminFacetReplacement(_rollupDAManager);
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = _selector;
        cutData.facetCuts[0].selectors = selectors;
    }

    function test_setDAValidatorPair_withoutInterop_validiumPairAllowed() public {
        vm.prank(admin);
        adminFacet.setDAValidatorPair(validiumValidator, L2DACommitmentScheme.EMPTY_NO_DA);

        (address validator, L2DACommitmentScheme scheme) = getters.getDAValidatorPair();
        assertEq(validator, validiumValidator);
        assertEq(uint8(scheme), uint8(L2DACommitmentScheme.EMPTY_NO_DA));
    }

    /// @dev The sender is unset only while the ecosystem is being set up, so its getter is mocked.
    function test_setDAValidatorPair_revertWhen_chainRegistrationSenderUnset() public {
        vm.mockCall(
            address(dummyBridgehub),
            abi.encodeCall(IBridgehubBase.chainRegistrationSender, ()),
            abi.encode(address(0))
        );

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(AddressHasNoCode.selector, address(0)));
        adminFacet.setDAValidatorPair(validiumValidator, L2DACommitmentScheme.EMPTY_NO_DA);

        (address validator, ) = getters.getDAValidatorPair();
        assertEq(validator, blobsValidator, "pair unchanged");
    }

    function test_setDAValidatorPair_withInterop_revertWhen_validiumPair() public {
        _enableInterop();

        vm.prank(admin);
        vm.expectRevert(PublishingDANotAllowed.selector);
        adminFacet.setDAValidatorPair(validiumValidator, L2DACommitmentScheme.EMPTY_NO_DA);

        (address validator, L2DACommitmentScheme scheme) = getters.getDAValidatorPair();
        assertEq(validator, blobsValidator);
        assertEq(uint8(scheme), uint8(L2DACommitmentScheme.BLOBS_ZKSYNC_OS));
    }

    /// @dev The pair has to stay publishing, not fixed: switching to another allowed pair is fine.
    function test_setDAValidatorPair_withInterop_allowedPair() public {
        _enableInterop();
        address calldataValidator = makeAddr("calldataValidator");
        rollupDAManager.updateDAPair(calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256, true);

        vm.prank(admin);
        adminFacet.setDAValidatorPair(calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256);

        (address validator, L2DACommitmentScheme scheme) = getters.getDAValidatorPair();
        assertEq(validator, calldataValidator);
        assertEq(uint8(scheme), uint8(L2DACommitmentScheme.PUBDATA_KECCAK256));
    }

    /// @dev Unlike a permanent rollup, interop leaves the pubdata content free: a validium-priced chain keeps
    /// `LOGS_ONLY`, so only the L2->L1 log region, IMT leaves included, has to be published.
    function test_setPubdataContent_withInterop_logsOnlyAllowed() public {
        _enableInterop();

        vm.prank(admin);
        adminFacet.setPubdataContent(PubdataContent.LOGS_ONLY);

        assertEq(uint8(utilsFacet.util_getPubdataContent()), uint8(PubdataContent.LOGS_ONLY));
    }

    /// @dev A permanent rollup with interop keeps reporting the permanent rollup error.
    function test_setDAValidatorPair_permanentRollupWithInterop_revertWhen_validiumPair() public {
        vm.prank(admin);
        adminFacet.makePermanentRollup();
        _enableInterop();

        vm.prank(admin);
        vm.expectRevert(InvalidDAForPermanentRollup.selector);
        adminFacet.setDAValidatorPair(validiumValidator, L2DACommitmentScheme.EMPTY_NO_DA);
    }

    /// @dev A settlement layer's copy of the diamond can't read the flag, which lives on L1: it doesn't call its
    /// Bridgehub, which has no `ChainRegistrationSender` there, and keeps only the permanent rollup restriction.
    function test_setDAValidatorPair_onSettlementLayerCopy_flagNotRead() public {
        utilsFacet.util_setBridgehub(L2_BRIDGEHUB_ADDR);

        vm.prank(admin);
        adminFacet.setDAValidatorPair(validiumValidator, L2DACommitmentScheme.EMPTY_NO_DA);

        (address validator, ) = getters.getDAValidatorPair();
        assertEq(validator, validiumValidator);
    }

    /// @dev A cut outside a chain upgrade engine, which replaces the RollupDAManager: the AdminFacet's own check.
    function test_executeUpgrade_withInterop_revertWhen_newRollupDAManagerDisallowsPair() public {
        _enableInterop();
        Diamond.DiamondCutData memory cutData = _adminFacetReplacement(new RollupDAManager());

        vm.prank(chainTypeManager);
        vm.expectRevert(PublishingDANotAllowed.selector);
        adminFacet.executeUpgrade(cutData);

        assertEq(adminFacet.getRollupDAManager(), address(rollupDAManager));
    }

    function test_executeUpgrade_withInterop_newRollupDAManagerAllowsPair() public {
        _enableInterop();
        RollupDAManager newRollupDAManager = new RollupDAManager();
        newRollupDAManager.updateDAPair(blobsValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS, true);

        Diamond.DiamondCutData memory cutData = _adminFacetReplacement(newRollupDAManager);

        vm.prank(chainTypeManager);
        adminFacet.executeUpgrade(cutData);

        assertEq(adminFacet.getRollupDAManager(), address(newRollupDAManager));
        (address validator, L2DACommitmentScheme scheme) = getters.getDAValidatorPair();
        assertEq(validator, blobsValidator);
        assertEq(uint8(scheme), uint8(L2DACommitmentScheme.BLOBS_ZKSYNC_OS));
    }

    /// @dev The check also catches a pair the RollupDAManager owner disallowed after the chain set it.
    function test_executeUpgrade_withInterop_revertWhen_pairDisallowedSince() public {
        _enableInterop();
        rollupDAManager.updateDAPair(blobsValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS, false);

        vm.prank(chainTypeManager);
        vm.expectRevert(PublishingDANotAllowed.selector);
        adminFacet.executeUpgrade(
            Diamond.DiamondCutData({facetCuts: new Diamond.FacetCut[](0), initAddress: address(0), initCalldata: ""})
        );
    }

    /// @dev The check runs after the cut's initializer, so an initializer can't leave a disallowed pair behind.
    function test_executeUpgrade_withInterop_revertWhen_initializerSetsDisallowedPair() public {
        _enableInterop();
        Diamond.DiamondCutData memory cutData = Diamond.DiamondCutData({
            facetCuts: new Diamond.FacetCut[](0),
            initAddress: address(new DAValidatorPairOverwrite()),
            initCalldata: abi.encodeCall(
                DAValidatorPairOverwrite.overwriteDAValidatorPair,
                (validiumValidator, L2DACommitmentScheme.EMPTY_NO_DA)
            )
        });

        vm.prank(chainTypeManager);
        vm.expectRevert(PublishingDANotAllowed.selector);
        adminFacet.executeUpgrade(cutData);
    }

    /// @dev The way out for a cut that installs a manager disallowing the chain's pair: its initializer moves the
    /// chain to a pair the new manager allows.
    function test_executeUpgrade_withInterop_initializerMovesToPairNewRollupDAManagerAllows() public {
        _enableInterop();
        address calldataValidator = makeAddr("calldataValidator");
        RollupDAManager newRollupDAManager = new RollupDAManager();
        newRollupDAManager.updateDAPair(calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256, true);

        Diamond.DiamondCutData memory cutData = _adminFacetReplacement(newRollupDAManager);
        cutData.initAddress = address(new DAValidatorPairOverwrite());
        cutData.initCalldata = abi.encodeCall(
            DAValidatorPairOverwrite.overwriteDAValidatorPair,
            (calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256)
        );

        vm.prank(chainTypeManager);
        adminFacet.executeUpgrade(cutData);

        assertEq(adminFacet.getRollupDAManager(), address(newRollupDAManager));
        (address validator, L2DACommitmentScheme scheme) = getters.getDAValidatorPair();
        assertEq(validator, calldataValidator);
        assertEq(uint8(scheme), uint8(L2DACommitmentScheme.PUBDATA_KECCAK256));
    }

    /// @dev A cut routing only `setDAValidatorPair` to an AdminFacet over another RollupDAManager leaves the setter
    /// checking the manager `getRollupDAManager()` returns, which the check after the cut read.
    function test_setDAValidatorPair_withInterop_afterSetterOnlyCut_checksRoutedRollupDAManager() public {
        _enableInterop();
        address calldataValidator = makeAddr("calldataValidator");
        RollupDAManager newRollupDAManager = new RollupDAManager();
        newRollupDAManager.updateDAPair(calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256, true);
        Diamond.DiamondCutData memory cutData = _adminSelectorReplacement(
            newRollupDAManager,
            IAdmin.setDAValidatorPair.selector
        );

        vm.prank(chainTypeManager);
        adminFacet.executeUpgrade(cutData);
        assertEq(adminFacet.getRollupDAManager(), address(rollupDAManager));

        vm.prank(admin);
        vm.expectRevert(PublishingDANotAllowed.selector);
        adminFacet.setDAValidatorPair(calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256);
    }

    /// @dev The other way round: a cut routing only `getRollupDAManager()` to an AdminFacet over another
    /// RollupDAManager moves the setter to that manager too.
    function test_setDAValidatorPair_withInterop_afterGetterOnlyCut_checksRoutedRollupDAManager() public {
        _enableInterop();
        address calldataValidator = makeAddr("calldataValidator");
        RollupDAManager newRollupDAManager = new RollupDAManager();
        newRollupDAManager.updateDAPair(blobsValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS, true);
        newRollupDAManager.updateDAPair(calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256, true);
        Diamond.DiamondCutData memory cutData = _adminSelectorReplacement(
            newRollupDAManager,
            IAdmin.getRollupDAManager.selector
        );

        vm.prank(chainTypeManager);
        adminFacet.executeUpgrade(cutData);
        assertEq(adminFacet.getRollupDAManager(), address(newRollupDAManager));

        vm.prank(admin);
        adminFacet.setDAValidatorPair(calldataValidator, L2DACommitmentScheme.PUBDATA_KECCAK256);

        (address validator, L2DACommitmentScheme scheme) = getters.getDAValidatorPair();
        assertEq(validator, calldataValidator);
        assertEq(uint8(scheme), uint8(L2DACommitmentScheme.PUBDATA_KECCAK256));
    }

    /// @dev `makePermanentRollup` reads the routed RollupDAManager too, which here disallows the chain's pair.
    function test_makePermanentRollup_afterGetterOnlyCut_checksRoutedRollupDAManager() public {
        Diamond.DiamondCutData memory cutData = _adminSelectorReplacement(
            new RollupDAManager(),
            IAdmin.getRollupDAManager.selector
        );

        vm.prank(chainTypeManager);
        adminFacet.executeUpgrade(cutData);

        vm.prank(admin);
        vm.expectRevert(InvalidDAForPermanentRollup.selector);
        adminFacet.makePermanentRollup();
    }

    function test_executeUpgrade_withoutInterop_newRollupDAManagerNotChecked() public {
        RollupDAManager newRollupDAManager = new RollupDAManager();

        Diamond.DiamondCutData memory cutData = _adminFacetReplacement(newRollupDAManager);

        vm.prank(chainTypeManager);
        adminFacet.executeUpgrade(cutData);

        assertEq(adminFacet.getRollupDAManager(), address(newRollupDAManager));
    }

    // add this to be excluded from coverage report
    function test() internal virtual override {}
}
