// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.10;

import {Vm} from "forge-std/Vm.sol";
import {ChainTypeManager} from "contracts/state-transition/ChainTypeManager.sol";
import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";

library GetDiamondCutData {
    address internal constant VM_ADDRESS = address(uint160(uint256(keccak256("hevm cheat code"))));
    // solhint-disable-next-line const-name-snakecase
    Vm internal constant vm = Vm(VM_ADDRESS);

    error NoLogsFound(bytes32 selector);
    error NoMatchingLogEntry();

    /// @dev The fields of the `IChainTypeManager.NewChainCreationParams` event, in order. Its log data is decoded
    /// into this struct because decoding it as an eight-field tuple runs out of stack once the compiler inlines the
    /// cut's decoder.
    struct NewChainCreationParamsData {
        address genesisUpgrade;
        bytes32 genesisBatchHash;
        uint64 genesisIndexRepeatedStorageChanges;
        bytes32 genesisBatchCommitment;
        Diamond.DiamondCutData newInitialCut;
        bytes32 newInitialCutHash;
        bytes forceDeploymentsData;
        bytes32 forceDeploymentHash;
    }

    /// @notice Fetches logs from a specific block with a given topic selector.
    function _fetchLogsFromBlock(
        uint256 blockNumber,
        address contractAddress,
        bytes32 topicSelector
    ) internal returns (Vm.EthGetLogs[] memory logs) {
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = topicSelector;
        logs = vm.eth_getLogs(blockNumber, blockNumber, contractAddress, topics);
    }

    /// @notice Finds a log entry matching the given criteria from recorded logs.
    function _findLogEntry(
        Vm.Log[] memory logs,
        address contractAddress,
        bytes32 topicSelector
    ) internal pure returns (Vm.Log memory logEntry) {
        uint256 logsLength = logs.length;
        for (uint256 i = 0; i < logsLength; ++i) {
            Vm.Log memory entry = logs[i];
            if (entry.emitter == contractAddress && entry.topics.length > 0 && entry.topics[0] == topicSelector) {
                return entry;
            }
        }
        revert NoMatchingLogEntry();
    }

    /// @notice Fetches the diamond cut data by reading the on-chain log for the given protocol version.
    /// @dev This keeps the existing behavior for live scripts where `eth_getLogs` is available.
    function getDiamondCutData(
        address ctm,
        uint256 protocolVersion
    ) external returns (Diamond.DiamondCutData memory diamondCutData) {
        ChainTypeManager chainTypeManager = ChainTypeManager(ctm);
        uint256 blockWithData = chainTypeManager.upgradeCutDataBlock(protocolVersion);
        Vm.EthGetLogs[] memory logs = _fetchLogsFromBlock(
            blockWithData,
            ctm,
            IChainTypeManager.NewUpgradeCutData.selector
        );
        if (logs.length == 0) {
            revert NoLogsFound(IChainTypeManager.NewUpgradeCutData.selector);
        }
        diamondCutData = abi.decode(logs[0].data, (Diamond.DiamondCutData));
    }

    /// @notice Parse diamond cut data from already-recorded logs (e.g. in tests).
    function getDiamondCutDataFromRecordedLogs(
        Vm.Log[] memory logs,
        address ctm
    ) internal pure returns (Diamond.DiamondCutData memory diamondCutData) {
        Vm.Log memory logEntry = _findLogEntry(logs, ctm, IChainTypeManager.NewUpgradeCutData.selector);
        diamondCutData = abi.decode(logEntry.data, (Diamond.DiamondCutData));
    }

    /// @notice Read chain creation params from the CTM via `eth_getLogs`.
    /// @param  ctm        Target CTM proxy.
    /// @param  skipLogs   When true, returns `("", "")` without touching
    ///                    `eth_getLogs`. Use from `forge test` contexts where
    ///                    no fork URL is active and the caller already has the
    ///                    diamond-cut data cached (e.g. preloaded from TOML).
    function getDiamondCutAndForceDeployment(
        address ctm,
        bool skipLogs
    ) external returns (bytes memory diamondCutData, bytes memory forceDeploymentsData) {
        if (skipLogs) {
            return ("", "");
        }
        return _getDiamondCutAndForceDeployment(ctm);
    }

    function _getDiamondCutAndForceDeployment(
        address ctm
    ) internal returns (bytes memory diamondCutData, bytes memory forceDeploymentsData) {
        ChainTypeManager chainTypeManager = ChainTypeManager(ctm);
        uint256 protocolVersion = chainTypeManager.protocolVersion();
        return
            _getDiamondCutAndForceDeploymentAtBlock(ctm, chainTypeManager.newChainCreationParamsBlock(protocolVersion));
    }

    /// @notice Read the chain creation params from the CTM's `NewChainCreationParams` event at `blockWithData`.
    /// @dev For a CTM whose `newChainCreationParamsBlock` for its current version is unset: it is stamped with the
    /// version current when `setChainCreationParams` runs, so params set before `setNewVersionUpgrade` land under the
    /// previous version.
    function _getDiamondCutAndForceDeploymentAtBlock(
        address ctm,
        uint256 blockWithData
    ) internal returns (bytes memory diamondCutData, bytes memory forceDeploymentsData) {
        Vm.EthGetLogs[] memory logs = _fetchLogsFromBlock(
            blockWithData,
            ctm,
            IChainTypeManager.NewChainCreationParams.selector
        );
        if (logs.length == 0) {
            revert NoLogsFound(IChainTypeManager.NewChainCreationParams.selector);
        }
        return _decodeNewChainCreationParams(logs[0].data);
    }

    /// @notice Read the initial cut (ABI-encoded) and the force deployments from a `NewChainCreationParams` log's data.
    function _decodeNewChainCreationParams(
        bytes memory _logData
    ) internal pure returns (bytes memory diamondCutData, bytes memory forceDeploymentsData) {
        // The log data is the struct's encoding without the leading offset `abi.decode` expects for a dynamic struct.
        NewChainCreationParamsData memory params = abi.decode(
            bytes.concat(abi.encode(uint256(32)), _logData),
            (NewChainCreationParamsData)
        );

        diamondCutData = abi.encode(params.newInitialCut);
        forceDeploymentsData = params.forceDeploymentsData;
    }
}
