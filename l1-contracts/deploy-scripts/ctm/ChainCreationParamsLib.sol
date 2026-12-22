// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {stdJson} from "forge-std/StdJson.sol";
import {Vm} from "forge-std/Vm.sol";
import {SemVer} from "contracts/common/libraries/SemVer.sol";
import {ChainCreationParamsConfig} from "contracts/script-interfaces/Types.sol";

library ChainCreationParamsLib {
    using stdJson for string;
    address internal constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));
    // solhint-disable-next-line const-name-snakecase
    Vm internal constant vm = Vm(VM_ADDRESS);

    function getChainCreationParams(
        string memory _config
    ) internal view returns (ChainCreationParamsConfig memory chainCreationParams) {
        string memory json = vm.readFile(_config);
        uint32 major = uint32(json.readUint("$.protocol_semantic_version.major"));
        uint32 minor = uint32(json.readUint("$.protocol_semantic_version.minor"));
        uint32 patch = uint32(json.readUint("$.protocol_semantic_version.patch"));
        chainCreationParams.latestProtocolVersion = SemVer.packSemVer(major, minor, patch);
        chainCreationParams.genesisRoot = json.readBytes32("$.genesis_root");
        chainCreationParams.genesisBatchCommitment = bytes32(uint256(1));
    }
}
