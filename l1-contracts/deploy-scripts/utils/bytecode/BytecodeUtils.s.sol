// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {L2ContractHelper} from "contracts/common/l2-helpers/L2ContractHelper.sol";

library BytecodeUtils {
    // Cheatcodes address, 0x7109709ECfa91a80626fF3989D68f67F5b1DD12D.
    address internal constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));
    Vm internal constant vm = Vm(VM_ADDRESS);

    /**
     * @dev Returns the bytecode of a given system contract.
     */
    function readSystemContractsBytecode(string memory filename) internal view returns (bytes memory) {
        return readZKFoundryBytecodeSystemContracts(string.concat(filename, ".sol"), filename);
    }

    /**
     * @dev Returns the bytecode of a given system contract in yul.
     */
    function readSystemContractsYulBytecode(string memory filename) internal view returns (bytes memory) {
        string memory path = string.concat("/../system-contracts/zkout/", filename, ".yul/", filename, ".json");

        return readFoundryBytecode(path);
    }

    /**
     * @dev Returns the bytecode of a given precompile system contract.
     */
    function readPrecompileBytecode(string memory filename) internal view returns (bytes memory) {
        string memory path = string.concat("/../system-contracts/zkout/", filename, ".yul/", filename, ".json");

        return readFoundryBytecode(path);
    }
    /**
     * @dev Returns the bytecode of a given DA contract.
     */
    function readDAContractBytecode(string memory contractIdentifier) internal view returns (bytes memory) {
        return
            readFoundryBytecode(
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

    string internal constant AIRBENDER_V3_ARTIFACTS_DIR = "/../l1-contracts/contracts/vendor/airbender-v3/";

    /// @notice `GkrWhirVerifier`'s creation code without constructor arguments, from the vendored `verifier.json`.
    function readAirbenderV3VerifierBytecode() internal view returns (bytes memory) {
        return vm.parseJsonBytes(readAirbenderV3Artifact("verifier.json"), ".creation_code");
    }

    /// @notice The setup data contract's init code, from the vendored `setup.json`.
    function readAirbenderV3SetupDataBytecode() internal view returns (bytes memory) {
        return vm.parseJsonBytes(readAirbenderV3Artifact("setup.json"), ".contract.initcode");
    }

    /// @notice The setup data contract's runtime hash and the wrap program's final PC, from the vendored `setup.json`.
    function readAirbenderV3ProgramValues() internal view returns (bytes32 setupRuntimeHash, uint32 finalPc) {
        string memory manifest = readAirbenderV3Artifact("setup.json");
        setupRuntimeHash = vm.parseJsonBytes32(manifest, ".contract.runtime_hash");
        uint256 pc = vm.parseJsonUint(manifest, ".final_pc");
        require(pc <= type(uint32).max, "setup.json final_pc exceeds uint32");
        finalPc = uint32(pc);
    }

    function readAirbenderV3Artifact(string memory _fileName) private view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), AIRBENDER_V3_ARTIFACTS_DIR, _fileName));
    }

    /// @notice Read L1 creation bytecode from the correct artifact directory.
    ///         EVM bytecodes → out/, ZK bytecodes → zkout/.
    function readBytecodeL1(
        bool _isEVMBytecode,
        string memory _fileName,
        string memory _contractName
    ) internal view returns (bytes memory) {
        return
            _isEVMBytecode
                ? readFoundryBytecodeL1(_fileName, _contractName)
                : readZKFoundryBytecodeL1(_fileName, _contractName);
    }

    function readFoundryBytecodeL1(
        string memory fileName,
        string memory contractName
    ) private view returns (bytes memory) {
        string memory path = string.concat("/../l1-contracts/out/", fileName, "/", contractName, ".json");
        return readFoundryBytecode(path);
    }

    function readZKFoundryBytecodeL1(
        string memory fileName,
        string memory contractName
    ) private view returns (bytes memory) {
        string memory path = string.concat("/../l1-contracts/zkout/", fileName, "/", contractName, ".json");
        bytes memory bytecode = readFoundryBytecode(path);
        return bytecode;
    }

    function readZKFoundryBytecodeL2(
        string memory fileName,
        string memory contractName
    ) internal view returns (bytes memory) {
        string memory path = string.concat("/../l2-contracts/zkout/", fileName, "/", contractName, ".json");
        bytes memory bytecode = readFoundryBytecode(path);
        return bytecode;
    }

    function readZKFoundryBytecodeSystemContracts(
        string memory fileName,
        string memory contractName
    ) internal view returns (bytes memory) {
        string memory path = string.concat("/../system-contracts/zkout/", fileName, "/", contractName, ".json");
        bytes memory bytecode = readFoundryBytecode(path);
        return bytecode;
    }

    // ======================== Deployed bytecode reading ========================

    function readFoundryDeployedBytecode(string memory _artifactPath) internal view returns (bytes memory) {
        string memory root = vm.projectRoot();
        string memory path = string.concat(root, _artifactPath);
        string memory json = vm.readFile(path);
        return vm.parseJsonBytes(json, ".deployedBytecode.object");
    }

    /// @notice Read L1 deployed bytecode from the correct artifact directory.
    ///         EVM bytecodes → out/ (EVM deployed bytecode), ZK bytecodes → zkout/ (ZK creation bytecode).
    function readDeployedBytecodeL1(
        bool _isEVMBytecode,
        string memory _fileName,
        string memory _contractName
    ) internal view returns (bytes memory) {
        if (_isEVMBytecode) {
            string memory path = string.concat("/../l1-contracts/out/", _fileName, "/", _contractName, ".json");
            return readFoundryDeployedBytecode(path);
        }
        return readZKFoundryBytecodeL1(_fileName, _contractName);
    }

    // ======================== Bytecode hashing ========================

    /// @notice Hash bytecode using the VM-appropriate algorithm.
    ///         ZK bytecodes: L2ContractHelper.hashL2Bytecode (ZK bytecode hash).
    ///         EVM bytecodes: keccak256 of the bytecode.
    function hashBytecode(bool _isEVMBytecode, bytes memory _bytecode) internal pure returns (bytes32) {
        if (_isEVMBytecode) {
            return keccak256(_bytecode);
        }
        return L2ContractHelper.hashL2Bytecode(_bytecode);
    }

    /// @notice Read and hash deployed bytecode in one call.
    ///         ZK bytecodes: L2ContractHelper.hashL2Bytecode of ZK creation bytecode.
    ///         EVM bytecodes: keccak256 of EVM deployed bytecode.
    function getDeployedBytecodeHash(
        bool _isEVMBytecode,
        string memory _fileName,
        string memory _contractName
    ) internal view returns (bytes32) {
        return hashBytecode(_isEVMBytecode, readDeployedBytecodeL1(_isEVMBytecode, _fileName, _contractName));
    }

    function compareStrings(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(abi.encodePacked(a)) == keccak256(abi.encodePacked(b));
    }
}
