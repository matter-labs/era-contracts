// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";

library BytecodeUtils {
    // Cheatcodes address, 0x7109709ECfa91a80626fF3989D68f67F5b1DD12D.
    address internal constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));
    // solhint-disable-next-line const-name-snakecase
    Vm internal constant vm = Vm(VM_ADDRESS);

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

    /// @notice Creation code of the vendored Airbender v3 `GkrWhirVerifier`, built by the `airbender-v3-verifier`
    /// Foundry profile into `l1-contracts/out-airbender-v3/`.
    function readAirbenderV3VerifierBytecodeL1() internal view returns (bytes memory) {
        return readFoundryBytecode("/../l1-contracts/out-airbender-v3/GkrWhirVerifier.sol/GkrWhirVerifier.json");
    }

    /// @notice Creation code of the setup data contract the vendored Airbender v3 `GkrWhirVerifier` reads its setup
    /// from: the `contract.initcode` of the vendored `setup.json`, which takes no constructor arguments.
    function readAirbenderV3SetupDataBytecodeL1() internal view returns (bytes memory) {
        return vm.parseJsonBytes(readAirbenderV3SetupManifest(), ".contract.initcode");
    }

    /// @notice The vendored `GkrWhirVerifier`'s program values from the vendored `setup.json`: the setup data
    /// contract's runtime hash and the wrap program's final PC.
    function readAirbenderV3ProgramValues() internal view returns (bytes32 setupRuntimeHash, uint32 finalPc) {
        string memory manifest = readAirbenderV3SetupManifest();
        setupRuntimeHash = vm.parseJsonBytes32(manifest, ".contract.runtime_hash");
        uint256 pc = vm.parseJsonUint(manifest, ".final_pc");
        require(pc <= type(uint32).max, "setup.json final_pc exceeds uint32");
        finalPc = uint32(pc);
    }

    /// @notice The vendored Airbender v3 setup manifest, zksync-airbender's `setup.json` for `GkrWhirVerifier`.
    function readAirbenderV3SetupManifest() private view returns (string memory) {
        return
            vm.readFile(string.concat(vm.projectRoot(), "/../l1-contracts/contracts-vendored/airbender-v3/setup.json"));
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
    /// @dev Deploy registry objects from {readBytecodeL1} on the SAME artifact this reads. A hash
    ///      taken here while the object is deployed from a script's own compiled copy diverges
    ///      whenever the two compilations do, and a review that cannot reproduce an object's
    ///      creation code cannot re-derive its address.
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
