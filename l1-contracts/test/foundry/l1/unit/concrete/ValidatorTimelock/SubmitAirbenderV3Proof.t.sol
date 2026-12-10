// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {ValidatorTimelock} from "contracts/state-transition/validators/ValidatorTimelock.sol";
import {EraMultisigValidator} from "contracts/state-transition/validators/EraMultisigValidator.sol";
import {EraAirbenderV3Verifier} from "contracts/state-transition/verifiers/EraAirbenderV3Verifier.sol";
import {EraMultiProofVerifier} from "contracts/state-transition/verifiers/EraMultiProofVerifier.sol";
import {EraVerifierFflonk} from "contracts/state-transition/verifiers/EraVerifierFflonk.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {DummyBridgehub} from "contracts/dev-contracts/test/DummyBridgehub.sol";
import {AirbenderV3VerifierNotSet, RoleAccessDenied, UnacceptedChainHash} from "contracts/common/L1ContractErrors.sol";
import {EraAirbenderV3VerifierHarness} from "../state-transition/verifiers/EraAirbenderV3Verifier.t.sol";

/// @notice `submitAirbenderV3Proof` with upstream's rc.1 fixture through a real `GkrWhirVerifier`, adapter (with the
/// timelock as its submitter) and `EraMultiProofVerifier`. The chain diamond is mocked: the timelock only reads its admin, chain id and verifier.
contract SubmitAirbenderV3ProofTest is Test {
    string internal constant VERIFIER_ARTIFACT = "contracts/vendor/airbender-v3/verifier.json";
    string internal constant SETUP_MANIFEST = "contracts/vendor/airbender-v3/setup.json";
    string internal constant PROOF_FIXTURE =
        "test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex";
    bytes32 internal constant FIXTURE_PUBLIC_INPUT = 0x9000000000000000000000000000000000000000000000000000000000000000;
    bytes32 internal constant FIXTURE_CHAIN_HASH = 0x612e1b71d97566bba4acdf70c0f59894960cc92b1c96d0e370d241f91928524b;
    uint256 internal constant CHAIN_ID = 1;

    DummyBridgehub internal bridgehub;
    ValidatorTimelock internal timelock;
    address internal owner = makeAddr("owner");
    address internal prover = makeAddr("prover");
    address internal chain = makeAddr("chain");
    address internal setupData;
    bytes32 internal setupRuntimeHash;
    uint32 internal finalPc;
    bytes internal proofBytes;

    function setUp() public {
        string memory manifest = vm.readFile(SETUP_MANIFEST);
        bytes memory setupInitCode = vm.parseJsonBytes(manifest, ".contract.initcode");
        address deployed;
        assembly {
            deployed := create(0, add(setupInitCode, 0x20), mload(setupInitCode))
        }
        setupData = deployed;
        setupRuntimeHash = vm.parseJsonBytes32(manifest, ".contract.runtime_hash");
        finalPc = uint32(vm.parseJsonUint(manifest, ".final_pc"));
        proofBytes = vm.parseBytes(string.concat("0x", vm.readFile(PROOF_FIXTURE)));

        bridgehub = new DummyBridgehub();
        vm.mockCall(chain, abi.encodeCall(IGetters.getAdmin, ()), abi.encode(owner));
        vm.mockCall(chain, abi.encodeCall(IGetters.getChainId, ()), abi.encode(CHAIN_ID));
        bridgehub.setZKChain(CHAIN_ID, chain);

        timelock = ValidatorTimelock(_deployTimelock());
        vm.prank(owner);
        timelock.addValidatorForChainId(CHAIN_ID, prover);
    }

    function test_proverRecordsTheProofInTheChainsAdapter() public {
        EraAirbenderV3Verifier adapter = _setChainAdapter(FIXTURE_CHAIN_HASH);

        vm.expectEmit(address(adapter));
        emit EraAirbenderV3Verifier.MarkedVerified(FIXTURE_PUBLIC_INPUT, FIXTURE_CHAIN_HASH);
        vm.prank(prover);
        timelock.submitAirbenderV3Proof(chain, proofBytes);

        assertTrue(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function test_revertsForANonProver() public {
        EraAirbenderV3Verifier adapter = _setChainAdapter(FIXTURE_CHAIN_HASH);
        address stranger = makeAddr("stranger");
        bytes32 proverRole = timelock.PROVER_ROLE();

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chain, proverRole, stranger));
        timelock.submitAirbenderV3Proof(chain, proofBytes);
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function test_bubblesTheAdaptersRevert() public {
        EraAirbenderV3Verifier adapter = _setChainAdapter(keccak256("another program"));

        vm.prank(prover);
        vm.expectRevert(abi.encodeWithSelector(UnacceptedChainHash.selector, FIXTURE_CHAIN_HASH));
        timelock.submitAirbenderV3Proof(chain, proofBytes);
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function test_revertsOnATamperedProof() public {
        EraAirbenderV3Verifier adapter = _setChainAdapter(FIXTURE_CHAIN_HASH);
        bytes memory tampered = bytes.concat(proofBytes);
        tampered[tampered.length / 2] ^= 0x01;

        vm.prank(prover);
        vm.expectRevert();
        timelock.submitAirbenderV3Proof(chain, tampered);
        assertFalse(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function test_revertsWithoutAnAirbenderVerifier() public {
        _setChainVerifier(
            new EraMultiProofVerifier(IVerifier(address(new EraVerifierFflonk())), IVerifier(address(0)))
        );

        vm.prank(prover);
        vm.expectRevert(abi.encodeWithSelector(AirbenderV3VerifierNotSet.selector, chain));
        timelock.submitAirbenderV3Proof(chain, proofBytes);
    }

    /// The operator calls `EraMultisigValidator`, which forwards to the downstream timelock.
    function test_multisigValidatorForwardsToTheTimelock() public {
        EraAirbenderV3Verifier adapter = _setChainAdapter(FIXTURE_CHAIN_HASH);
        EraMultisigValidator multisig = EraMultisigValidator(_deployMultisig(address(timelock)));
        vm.startPrank(owner);
        multisig.addValidatorForChainId(CHAIN_ID, prover);
        timelock.grantRole(chain, timelock.PROVER_ROLE(), address(multisig));
        vm.stopPrank();

        vm.prank(prover);
        multisig.submitAirbenderV3Proof(chain, proofBytes);
        assertTrue(adapter.isVerified(FIXTURE_PUBLIC_INPUT));
    }

    function test_multisigValidatorRevertsForANonProver() public {
        EraMultisigValidator multisig = EraMultisigValidator(_deployMultisig(address(timelock)));
        address stranger = makeAddr("stranger");
        bytes32 proverRole = multisig.PROVER_ROLE();

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chain, proverRole, stranger));
        multisig.submitAirbenderV3Proof(chain, proofBytes);
    }

    function _setChainAdapter(bytes32 _acceptedChainHash) internal returns (EraAirbenderV3Verifier adapter) {
        bytes32[3] memory accepted;
        accepted[0] = _acceptedChainHash;
        adapter = new EraAirbenderV3VerifierHarness(
            vm.parseJsonBytes(vm.readFile(VERIFIER_ARTIFACT), ".creation_code"),
            setupData,
            setupRuntimeHash,
            finalPc,
            address(timelock),
            makeAddr("permissionlessValidator"),
            accepted
        );
        _setChainVerifier(new EraMultiProofVerifier(IVerifier(address(new EraVerifierFflonk())), adapter));
    }

    function _setChainVerifier(EraMultiProofVerifier _verifier) internal {
        vm.mockCall(chain, abi.encodeCall(IGetters.getVerifier, ()), abi.encode(address(_verifier)));
    }

    function _deployTimelock() internal returns (address) {
        return
            address(
                new TransparentUpgradeableProxy(
                    address(new ValidatorTimelock(address(bridgehub))),
                    address(new ProxyAdmin()),
                    abi.encodeCall(ValidatorTimelock.initialize, (owner, 0))
                )
            );
    }

    function _deployMultisig(address _downstream) internal returns (address) {
        return
            address(
                new TransparentUpgradeableProxy(
                    address(new EraMultisigValidator(address(bridgehub))),
                    address(new ProxyAdmin()),
                    abi.encodeWithSignature("initialize(address,uint32,address)", owner, uint32(0), _downstream)
                )
            );
    }
}
