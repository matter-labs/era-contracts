// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {CTMDeployedAddresses} from "deploy-scripts/utils/Types.sol";
import {DeployCTMScript} from "deploy-scripts/ctm/DeployCTM.s.sol";
import {DeployCTML1OrGateway} from "deploy-scripts/ctm/DeployCTML1OrGateway.sol";
import {IMultiProofVerifier} from "contracts/state-transition/chain-interfaces/IMultiProofVerifier.sol";
import {Ownable2Step} from "@openzeppelin/contracts-v4/access/Ownable2Step.sol";
import {MultiProofTestnetVerifier} from "contracts/state-transition/verifiers/MultiProofTestnetVerifier.sol";
import {ZiskTestnetVerifier} from "contracts/state-transition/verifiers/ZiskTestnetVerifier.sol";
import {ZiskVerifier} from "contracts/state-transition/verifiers/ZiskVerifier.sol";
import {ZKsyncOSAirbenderV3Verifier} from "contracts/state-transition/verifiers/ZKsyncOSAirbenderV3Verifier.sol";
import {ZKsyncOSVerifier} from "contracts/state-transition/verifiers/ZKsyncOSVerifier.sol";
import {ZKsyncOSTestnetVerifier} from "contracts/state-transition/verifiers/ZKsyncOSTestnetVerifier.sol";

/// @dev Drives the verifier stage of `DeployCTM` on its own. The stage needs
///      only the verifier fields of the config, so this reaches them directly
///      instead of standing up a Bridgehub for the whole CTM deployment.
contract MultiProofVerifierDeployer is DeployCTMScript {
    /// @dev The CTM governance the deploy makes the multi-proof verifier's owner.
    address public constant GOVERNANCE = address(uint160(uint256(keccak256("ctmGovernance"))));

    function deployMultiProofLane(address _owner, bool _testnet) public {
        deployMultiProofLane(_owner, _testnet, address(0));
    }

    function deployMultiProofLane(address _owner, bool _testnet, address _ziskRange) public {
        config.multiProof.ziskRangeVerifierAddr = _ziskRange;
        config.testnetVerifier = _testnet;
        config.ownerAddress = _owner;
        ctmAddresses.admin.governance = GOVERNANCE;
        deployVerifiers();
    }

    function setAirbenderV2Optional(bool _airbenderV2Optional) public {
        config.multiProof.airbenderV2Optional = _airbenderV2Optional;
    }

    function writeOutput(string memory _path) public {
        saveOutput(_path);
    }
}

/// @notice Deployment tests for the ZiSK multi-proof verifier lane: the
///         composition the deploy builds, the sub-verifier it wires, and the
///         introspection the deployment and upgrade tooling runs against the
///         chain's verifier.
contract MultiProofVerifierDeploymentTest is Test {
    MultiProofVerifierDeployer internal deployer;
    address internal owner;

    function setUp() public {
        deployer = new MultiProofVerifierDeployer();
        owner = makeAddr("verifierOwner");
    }

    /// @dev The deploy deploys ZiSK's vendored pilfflonk verifier itself and
    ///      wires it into the ZiskVerifier it deploys, so no operator-supplied
    ///      SNARK verifier is involved.
    function testFuzz_defaultRangeVerifier_wiresVendoredSnarkVerifier(bool _testnet) public {
        deployer.deployMultiProofLane(owner, _testnet);
        CTMDeployedAddresses memory addresses = deployer.getAddresses();

        address snarkVerifier = addresses.multiProof.ziskSnarkVerifier;
        // Compare against the artifact the deploy reads: under coverage, a
        // `new PilfflonkVerifier()` here would be the instrumented build.
        string memory artifact = vm.readFile(
            string.concat(vm.projectRoot(), "/out/PilfflonkVerifier.sol/PilfflonkVerifier.json")
        );
        assertEq(
            snarkVerifier.code,
            vm.parseJsonBytes(artifact, ".deployedBytecode.object"),
            "vendored pilfflonk verifier"
        );
        assertEq(
            address(ZiskVerifier(addresses.multiProof.ziskVerifier).SNARK_VERIFIER()),
            snarkVerifier,
            "ZiskVerifier wraps it"
        );
    }

    /// @dev CTM governance owns the multi-proof verifier, whose Airbender
    ///      opt-out gate starts as the config sets it: off by default.
    function testFuzz_multiProofVerifier_ownedByGovernanceWithTheConfiguredGate(
        bool _testnet,
        bool _airbenderV2Optional
    ) public {
        deployer.deployMultiProofLane(owner, _testnet);
        IMultiProofVerifier byDefault = IMultiProofVerifier(deployer.getAddresses().multiProof.multiProofVerifier);
        assertEq(Ownable2Step(address(byDefault)).owner(), deployer.GOVERNANCE(), "owned by CTM governance");
        assertFalse(byDefault.airbenderV2Optional(), "off by default");

        deployer.setAirbenderV2Optional(_airbenderV2Optional);
        deployer.deployMultiProofLane(owner, _testnet);
        IMultiProofVerifier configured = IMultiProofVerifier(deployer.getAddresses().multiProof.multiProofVerifier);
        assertEq(Ownable2Step(address(configured)).owner(), deployer.GOVERNANCE(), "owned by CTM governance");
        assertEq(configured.airbenderV2Optional(), _airbenderV2Optional, "configured gate");
    }

    /// @dev Airbender v3 sits behind a second ZKsync OS verifier of the same
    ///      lane as the Airbender one, with the adapter in its PLONK slot.
    function testFuzz_airbenderV3_wiring(bool _testnet) public {
        deployer.deployMultiProofLane(owner, _testnet);
        CTMDeployedAddresses memory addresses = deployer.getAddresses();

        ZKsyncOSVerifier airbenderV3Verifier = ZKsyncOSVerifier(addresses.multiProof.airbenderV3Verifier);
        assertEq(
            address(IMultiProofVerifier(addresses.multiProof.multiProofVerifier).AIRBENDER_V3_VERIFIER()),
            address(airbenderV3Verifier),
            "Airbender v3 inner verifier"
        );
        assertTrue(address(airbenderV3Verifier) != addresses.multiProof.airbenderVerifier, "separate from Airbender");
        assertEq(airbenderV3Verifier.isTestnetVerifier(), _testnet, "same lane as Airbender");
        assertEq(
            address(airbenderV3Verifier.PLONK_VERIFIER()),
            addresses.multiProof.airbenderV3Adapter,
            "adapter in the PLONK slot"
        );
        assertEq(
            ZKsyncOSAirbenderV3Verifier(addresses.multiProof.airbenderV3Adapter).GKR_WHIR_VERIFIER(),
            addresses.multiProof.gkrWhirVerifier,
            "adapter wraps the imported verifier"
        );
    }

    /// @dev The adapter deploys `GkrWhirVerifier` over itself, as the registry, and the setup data contract of
    ///      the imported `setup.json`; the verifier's constructor rejects a setup data contract whose code hash is not the
    ///      manifest's.
    function testFuzz_airbenderV3_verifierAndSetupData(bool _testnet) public {
        deployer.deployMultiProofLane(owner, _testnet);
        CTMDeployedAddresses memory addresses = deployer.getAddresses();

        string memory manifest = vm.readFile(
            string.concat(vm.projectRoot(), "/contracts/vendor/airbender-v3/setup.json")
        );
        assertEq(
            addresses.multiProof.gkrWhirVerifierSetupData.codehash,
            vm.parseJsonBytes32(manifest, ".contract.runtime_hash"),
            "setup data contract of the imported manifest"
        );
        address adapter = addresses.multiProof.airbenderV3Adapter;
        bytes memory initCode = bytes.concat(
            vm.parseJsonBytes(
                vm.readFile(string.concat(vm.projectRoot(), "/contracts/vendor/airbender-v3/verifier.json")),
                ".creation_code"
            ),
            abi.encode(
                adapter,
                addresses.multiProof.gkrWhirVerifierSetupData,
                vm.parseJsonBytes32(manifest, ".contract.runtime_hash"),
                uint32(vm.parseJsonUint(manifest, ".final_pc"))
            )
        );
        assertEq(
            addresses.multiProof.gkrWhirVerifier,
            vm.computeCreate2Address(bytes32(0), keccak256(initCode), adapter),
            "verifier deployed by the adapter, with the adapter as its registry"
        );
        assertGt(addresses.multiProof.gkrWhirVerifier.code.length, 0, "verifier deployed");
    }

    /// @dev The testnet lane puts `MultiProofTestnetVerifier` in the CTM, over
    ///      `MultiProofVerifier`, over the ZKsync OS verifier.
    function test_testnetLane_composition() public {
        deployer.deployMultiProofLane(owner, true);
        CTMDeployedAddresses memory addresses = deployer.getAddresses();

        address chainVerifier = addresses.stateTransition.verifiers.verifier;
        address multiProof = addresses.multiProof.multiProofVerifier;

        assertGt(chainVerifier.code.length, 0, "chain verifier code");
        assertEq(
            address(MultiProofTestnetVerifier(chainVerifier).INNER_VERIFIER()),
            multiProof,
            "testnet wrapper wraps MultiProofVerifier"
        );
        assertEq(
            address(IMultiProofVerifier(multiProof).AIRBENDER_VERIFIER()),
            addresses.multiProof.airbenderVerifier,
            "Airbender inner verifier"
        );
        assertTrue(
            ZKsyncOSTestnetVerifier(addresses.multiProof.airbenderVerifier).isTestnetVerifier(),
            "Airbender inner accepts canonical fake components"
        );
        assertEq(
            address(IMultiProofVerifier(multiProof).ZISK_RANGE_VERIFIER()),
            addresses.multiProof.ziskTestnetVerifier,
            "ZiSK testnet range verifier"
        );
        assertEq(
            address(ZiskTestnetVerifier(addresses.multiProof.ziskTestnetVerifier).INNER_VERIFIER()),
            addresses.multiProof.ziskVerifier,
            "ZiSK testnet verifier wraps the real range verifier"
        );
    }

    /// @dev The production lane puts `MultiProofVerifier` in the CTM directly.
    function test_prodLane_composition() public {
        deployer.deployMultiProofLane(owner, false);
        CTMDeployedAddresses memory addresses = deployer.getAddresses();

        assertEq(
            addresses.stateTransition.verifiers.verifier,
            addresses.multiProof.multiProofVerifier,
            "chain verifier is MultiProofVerifier"
        );
        assertEq(
            address(IMultiProofVerifier(addresses.multiProof.multiProofVerifier).ZISK_RANGE_VERIFIER()),
            addresses.multiProof.ziskVerifier,
            "production lane uses the real ZiSK verifier"
        );
    }

    function test_repeatedDeployment_clearsUnusedComponents() public {
        deployer.deployMultiProofLane(owner, true);
        assertGt(deployer.getAddresses().multiProof.ziskTestnetVerifier.code.length, 0);
        deployer.deployMultiProofLane(owner, false);
        assertEq(deployer.getAddresses().multiProof.ziskTestnetVerifier, address(0));
    }

    function test_rangeVerifierWithoutCode_revertsDeployment() public {
        vm.expectRevert("zisk_range_verifier_addr holds no code: deploy the range verifier first");
        deployer.deployMultiProofLane(owner, false, makeAddr("missingRangeVerifier"));
    }

    function testFuzz_rangeVerifierOverride_wiringAndOutput(bool _testnet) public {
        // Only address selection is under test; proof verification has separate suites.
        address rangeVerifier = makeAddr("externalRangeVerifier");
        vm.etch(rangeVerifier, hex"fe");
        deployer.deployMultiProofLane(owner, _testnet, rangeVerifier);
        CTMDeployedAddresses memory addresses = deployer.getAddresses();

        address selected = address(IMultiProofVerifier(addresses.multiProof.multiProofVerifier).ZISK_RANGE_VERIFIER());
        if (_testnet) {
            assertEq(selected, addresses.multiProof.ziskTestnetVerifier);
            selected = address(ZiskTestnetVerifier(selected).INNER_VERIFIER());
        }
        assertEq(selected, rangeVerifier);
        assertEq(addresses.multiProof.ziskVerifier, rangeVerifier);
        // An operator's range verifier brings its own SNARK verifier.
        assertEq(addresses.multiProof.ziskSnarkVerifier, address(0), "no SNARK verifier deployed");
        _assertOutputRangeVerifier(rangeVerifier);
    }

    function test_defaultRangeVerifier_output() public {
        deployer.deployMultiProofLane(owner, false);
        _assertOutputRangeVerifier(deployer.getAddresses().multiProof.ziskVerifier);
    }

    function _assertOutputRangeVerifier(address _expected) internal {
        string memory outputPath = string.concat(
            "test/foundry/l1/integration/deploy-scripts/script-out/multiproof-",
            vm.toString(_expected),
            ".toml"
        );
        deployer.writeOutput(outputPath);
        string memory output = vm.readFile(outputPath);
        CTMDeployedAddresses memory addresses = deployer.getAddresses();
        assertEq(addresses.multiProof.ziskVerifier, _expected);
        assertEq(vm.parseTomlAddress(output, ".deployed_addresses.state_transition.zisk_verifier_addr"), _expected);
        assertEq(
            vm.parseTomlAddress(output, ".deployed_addresses.state_transition.airbender_verifier_addr"),
            addresses.multiProof.airbenderVerifier
        );
        assertEq(
            vm.parseTomlAddress(output, ".deployed_addresses.state_transition.gkr_whir_verifier_setup_data_addr"),
            addresses.multiProof.gkrWhirVerifierSetupData
        );
        assertEq(
            vm.parseTomlAddress(output, ".deployed_addresses.state_transition.gkr_whir_verifier_addr"),
            addresses.multiProof.gkrWhirVerifier
        );
        assertEq(
            vm.parseTomlAddress(output, ".deployed_addresses.state_transition.airbender_v3_adapter_addr"),
            addresses.multiProof.airbenderV3Adapter
        );
        assertEq(
            vm.parseTomlAddress(output, ".deployed_addresses.state_transition.airbender_v3_verifier_addr"),
            addresses.multiProof.airbenderV3Verifier
        );
        assertEq(
            vm.parseTomlAddress(output, ".deployed_addresses.state_transition.multi_proof_verifier_addr"),
            addresses.multiProof.multiProofVerifier
        );
        assertEq(
            vm.parseTomlAddress(output, ".deployed_addresses.state_transition.verifier_addr"),
            addresses.stateTransition.verifiers.verifier
        );
        string memory snarkVerifierKey = ".deployed_addresses.state_transition.zisk_snark_verifier_addr";
        if (addresses.multiProof.ziskSnarkVerifier != address(0)) {
            assertEq(vm.parseTomlAddress(output, snarkVerifierKey), addresses.multiProof.ziskSnarkVerifier);
        } else {
            assertFalse(vm.keyExistsToml(output, snarkVerifierKey), "no SNARK verifier in the output");
        }
        if (addresses.multiProof.ziskTestnetVerifier != address(0)) {
            assertEq(
                vm.parseTomlAddress(output, ".deployed_addresses.state_transition.zisk_testnet_verifier_addr"),
                addresses.multiProof.ziskTestnetVerifier
            );
        }
        vm.removeFile(outputPath);
    }

    /// @dev The ZKsync OS verifier holds the PLONK sub-verifier, which the
    ///      deploy wires at construction.
    function test_airbenderVerifier_wiresPlonkSubVerifier() public {
        deployer.deployMultiProofLane(owner, true);
        CTMDeployedAddresses memory addresses = deployer.getAddresses();

        ZKsyncOSVerifier airbenderVerifier = ZKsyncOSVerifier(addresses.multiProof.airbenderVerifier);

        assertEq(
            address(airbenderVerifier.PLONK_VERIFIER()),
            addresses.stateTransition.verifiers.verifierPlonk,
            "PLONK sub-verifier"
        );
    }

    /// @dev The tooling introspects the sub-verifier through whichever contract
    ///      the CTM holds, so both compositions must answer.
    function test_tooling_introspectsChainVerifier() public {
        deployer.deployMultiProofLane(owner, true);
        (, address plonk) = DeployCTML1OrGateway.getSubVerifiers(
            deployer.getAddresses().stateTransition.verifiers.verifier
        );
        assertEq(plonk, deployer.getAddresses().stateTransition.verifiers.verifierPlonk, "testnet lane PLONK");
        assertTrue(
            MultiProofTestnetVerifier(deployer.getAddresses().stateTransition.verifiers.verifier).isTestnetVerifier()
        );

        deployer.deployMultiProofLane(owner, false);
        (, plonk) = DeployCTML1OrGateway.getSubVerifiers(deployer.getAddresses().stateTransition.verifiers.verifier);
        assertEq(plonk, deployer.getAddresses().stateTransition.verifiers.verifierPlonk, "prod lane PLONK");
        assertFalse(
            IMultiProofVerifier(deployer.getAddresses().stateTransition.verifiers.verifier).isTestnetVerifier()
        );
    }
}
