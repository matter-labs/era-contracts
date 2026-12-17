// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";

library BytecodeUtils {
    // Cheatcodes address, 0x7109709ECfa91a80626fF3989D68f67F5b1DD12D.
    address internal constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));
    // solhint-disable-next-line const-name-snakecase
    Vm internal constant vm = Vm(VM_ADDRESS);

    /**
     * @dev Returns the bytecode of a given DA contract.
     */
    function readDAContractBytecode(string memory contractIdentifier) internal view returns (bytes memory) {
        return
            readFoundryBytecode(
                // solhint-disable-next-line func-named-parameters
                string.concat("/../da-contracts/out/", contractIdentifier, ".sol/", contractIdentifier, ".json")
            );
    }

    /**
     * @dev Read foundry bytecodes
     */
    function readFoundryBytecode(string memory artifactPath) internal view returns (bytes memory) {
        string memory root = vm.projectRoot();
        string memory path = string.concat(root, artifactPath);
        string memory json = vm.readFile(path);
        bytes memory bytecode = vm.parseJsonBytes(json, ".bytecode.object");
        return bytecode;
    }

    /// @notice Read L1 creation bytecode from `out/`.
    function readBytecodeL1(string memory _fileName, string memory _contractName) internal view returns (bytes memory) {
        return readFoundryBytecodeL1(_fileName, _contractName);
    }

    /// @notice The directory of the Airbender v3 L1 verifier artifacts zksync-airbender publishes, imported unmodified
    /// at the pinned commit: `verifier.json` (`GkrWhirVerifier`'s creation code from upstream's pinned build) and
    /// `setup.json` (its setup data contract and program values).
    string internal constant AIRBENDER_V3_ARTIFACTS_DIR = "/../l1-contracts/contracts/vendor/airbender-v3/";

    /// @notice Creation code of the Airbender v3 `GkrWhirVerifier`, without constructor arguments: `creation_code` of
    /// the imported `verifier.json`. This repository does not compile the verifier.
    function readAirbenderV3VerifierBytecodeL1() internal view returns (bytes memory) {
        return vm.parseJsonBytes(readAirbenderV3Artifact("verifier.json"), ".creation_code");
    }

    /// @notice Creation code of the setup data contract the Airbender v3 `GkrWhirVerifier` reads its setup from: the
    /// `contract.initcode` of the imported `setup.json`, which takes no constructor arguments.
    function readAirbenderV3SetupDataBytecodeL1() internal view returns (bytes memory) {
        return vm.parseJsonBytes(readAirbenderV3Artifact("setup.json"), ".contract.initcode");
    }

    /// @notice The `GkrWhirVerifier`'s program values from the imported `setup.json`: the setup data
    /// contract's runtime hash and the wrap program's final PC.
    function readAirbenderV3ProgramValues() internal view returns (bytes32 setupRuntimeHash, uint32 finalPc) {
        string memory manifest = readAirbenderV3Artifact("setup.json");
        setupRuntimeHash = vm.parseJsonBytes32(manifest, ".contract.runtime_hash");
        uint256 pc = vm.parseJsonUint(manifest, ".final_pc");
        require(pc <= type(uint32).max, "setup.json final_pc exceeds uint32");
        finalPc = uint32(pc);
    }

    /// @notice One of the imported Airbender v3 L1 verifier artifacts.
    function readAirbenderV3Artifact(string memory _fileName) private view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), AIRBENDER_V3_ARTIFACTS_DIR, _fileName));
    }

    function readFoundryBytecodeL1(
        string memory fileName,
        string memory contractName
    ) private view returns (bytes memory) {
        // solhint-disable-next-line func-named-parameters
        string memory path = string.concat("/../l1-contracts/out/", fileName, "/", contractName, ".json");
        return readFoundryBytecode(path);
    }

    // ======================== Deployed bytecode reading ========================

    function readFoundryDeployedBytecode(string memory _artifactPath) internal view returns (bytes memory) {
        string memory root = vm.projectRoot();
        string memory path = string.concat(root, _artifactPath);
        string memory json = vm.readFile(path);
        return vm.parseJsonBytes(json, ".deployedBytecode.object");
    }

    /// @notice Read L1 deployed bytecode from `out/`.
    function readDeployedBytecodeL1(
        string memory _fileName,
        string memory _contractName
    ) internal view returns (bytes memory) {
        // solhint-disable-next-line func-named-parameters
        string memory path = string.concat("/../l1-contracts/out/", _fileName, "/", _contractName, ".json");
        return readFoundryDeployedBytecode(path);
    }

    // ======================== Bytecode hashing ========================

    /// @notice Hash bytecode (keccak256).
    function hashBytecode(bytes memory _bytecode) internal pure returns (bytes32) {
        return keccak256(_bytecode);
    }

    /// @notice Read and hash deployed bytecode (keccak256) in one call.
    function getDeployedBytecodeHash(
        string memory _fileName,
        string memory _contractName
    ) internal view returns (bytes32) {
        return hashBytecode(readDeployedBytecodeL1(_fileName, _contractName));
    }

    function compareStrings(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(abi.encodePacked(a)) == keccak256(abi.encodePacked(b));
    }
}
