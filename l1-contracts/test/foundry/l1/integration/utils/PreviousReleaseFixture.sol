// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {stdJson} from "forge-std/StdJson.sol";

import {
    EMPTY_STRING_KECCAK,
    GENESIS_BATCH_COMMITMENT,
    L2DACommitmentScheme,
    PUBLIC_INPUT_SHIFT,
    TESTNET_COMMIT_TIMESTAMP_NOT_OLDER,
    ZKSYNC_OS_MOCK_PROOF_MAGIC,
    ZKSYNC_OS_MOCK_VERIFICATION_TYPE
} from "contracts/common/Config.sol";
import {IExecutor} from "contracts/state-transition/chain-interfaces/IExecutor.sol";
import {CommitBatchInfoZKsyncOS, ICommitter} from "contracts/state-transition/chain-interfaces/ICommitter.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {IValidatorTimelock} from "contracts/state-transition/validators/interfaces/IValidatorTimelock.sol";
import {ValidiumL1DAValidator} from "contracts/state-transition/data-availability/ValidiumL1DAValidator.sol";
import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {PriorityOpsBatchInfo} from "contracts/state-transition/libraries/PriorityTree.sol";
import {IOwnable} from "contracts/common/interfaces/IOwnable.sol";
import {ChainAdminOwnable} from "contracts/governance/ChainAdminOwnable.sol";
import {IChainAdminOwnable} from "contracts/governance/IChainAdminOwnable.sol";
import {Utils} from "deploy-scripts/utils/Utils.sol";
import {Utils as TestUtils} from "../../unit/concrete/Utils/Utils.sol";

import {
    ANVIL_FIXTURE_DEPLOYER,
    ANVIL_FIXTURE_L1_CHAIN_ID,
    BATCH_COMMIT_ENCODING_V5,
    BATCH_COMMIT_ENCODING_V6_FIRST_MINOR
} from "../../../TestConstants.sol";

/// @notice A contract's code hashes as `AllContractsHashes.json` records them.
struct ContractHash {
    string contractName;
    bytes32 evmBytecodeHash;
    bytes32 evmDeployedBytecodeHash;
}

/// @notice `CommitBatchInfoZKsyncOS` as commit encoding 5 (releases before v0.35) has it: without the trailing
///         `interopFeeUnits`.
struct CommitBatchInfoZKsyncOSV5 {
    uint64 batchNumber;
    bytes32 newStateCommitment;
    uint256 numberOfLayer1Txs;
    uint256 numberOfLayer2Txs;
    bytes32 priorityOperationsHash;
    bytes32 dependencyRootsRollingHash;
    bytes32 l2LogsTreeRoot;
    L2DACommitmentScheme daCommitmentScheme;
    bytes32 daCommitment;
    uint64 firstBlockTimestamp;
    uint64 firstBlockNumber;
    uint64 lastBlockTimestamp;
    uint64 lastBlockNumber;
    uint256 chainId;
    bytes operatorDAInput;
    uint256 slChainId;
    bytes32 chainConfigHash;
}

/// @notice The previous release's ecosystem, loaded from the frozen anvil-interop chain states the release
///         rotation keeps (`upgradeSourceStateVersion` in `test/anvil-interop/config/anvil-config.json`), so an
///         upgrade test departs from what that release really deployed rather than from the current sources.
/// @dev Only the L1 state is loaded: the L2 leg stays with the anvil upgrade test.
abstract contract PreviousReleaseFixture is Test {
    using stdJson for string;

    struct PreviousRelease {
        string stateVersion;
        /// @dev `upgradeSourceGenesisRoot`, the genesis root the release's chains were created from.
        bytes32 genesisRoot;
        address bridgehub;
        address sharedBridge;
        address nativeTokenVault;
        address nullifier;
        address governance;
        address chainTypeManager;
        /// @dev The asset id the release's fixed force deployments carry.
        bytes32 zkTokenAssetId;
        /// @dev The CTM's EIP-7702 checker, which `addresses.json` does not record. A prepare must carry it forward,
        ///      as the Mailbox pins it as an immutable.
        address eip7702Checker;
    }

    struct FixtureChain {
        uint256 chainId;
        address diamondProxy;
        IExecutor.StoredBatchInfo lastBatch;
    }

    string internal constant ANVIL_INTEROP_DIR = "/test/anvil-interop";

    /// @notice Loads the previous release's L1 state into this test's EVM.
    function _loadPreviousRelease() internal returns (PreviousRelease memory release) {
        string memory root = vm.projectRoot();
        string memory anvilConfig = vm.readFile(string.concat(root, ANVIL_INTEROP_DIR, "/config/anvil-config.json"));
        release.stateVersion = anvilConfig.readString(".upgradeSourceStateVersion");
        release.genesisRoot = anvilConfig.readBytes32(".upgradeSourceGenesisRoot");

        string[] memory convert = new string[](4);
        convert[0] = "node";
        convert[1] = "scripts/chain-state-allocs.js";
        convert[2] = release.stateVersion;
        convert[3] = vm.toString(ANVIL_FIXTURE_L1_CHAIN_ID);
        (uint256 blockNumber, uint256 blockTimestamp) = abi.decode(vm.ffi(convert), (uint256, uint256));
        string memory allocsName = string.concat(convert[2], "-", convert[3], ".json");
        vm.loadAllocs(string.concat(root, ANVIL_INTEROP_DIR, "/outputs/allocs/", allocsName));
        vm.chainId(ANVIL_FIXTURE_L1_CHAIN_ID);
        vm.roll(blockNumber);
        // The dump's clock sits minutes after 1970, and commit rejects batches older than this window
        // (`block.timestamp - TESTNET_COMMIT_TIMESTAMP_NOT_OLDER` underflows below it).
        vm.warp(blockTimestamp + TESTNET_COMMIT_TIMESTAMP_NOT_OLDER);

        string memory addresses = vm.readFile(
            string.concat(root, ANVIL_INTEROP_DIR, "/chain-states/", release.stateVersion, "/addresses.json")
        );
        release.bridgehub = addresses.readAddress(".l1Addresses.bridgehub");
        release.sharedBridge = addresses.readAddress(".l1Addresses.l1SharedBridge");
        release.nativeTokenVault = addresses.readAddress(".l1Addresses.l1NativeTokenVault");
        release.nullifier = addresses.readAddress(".l1Addresses.l1NullifierProxy");
        release.governance = addresses.readAddress(".l1Addresses.governance");
        release.chainTypeManager = addresses.readAddress(".ctmAddresses.chainTypeManager");
        release.zkTokenAssetId = addresses.readBytes32(".zkToken.assetId");

        release.eip7702Checker = _fixtureCreate2Contract(release, "EIP7702Checker");
    }

    /// @notice An argument-less contract the release's deployment placed with CREATE2, from the deployment's salt and
    ///         the release's creation code alone. That code is the release's build, not this one: a later release may
    ///         change the contract, and coverage builds unoptimized.
    function _fixtureCreate2Contract(
        PreviousRelease memory _release,
        string memory _name
    ) internal view returns (address deployed) {
        string memory root = vm.projectRoot();
        string memory permanentValues = vm.readFile(
            string.concat(root, ANVIL_INTEROP_DIR, "/config/permanent-values.toml")
        );
        string memory hashesPath = string.concat(
            root,
            ANVIL_INTEROP_DIR,
            "/chain-states/",
            _release.stateVersion,
            "/AllContractsHashes.json"
        );
        (bool built, ContractHash memory hash) = _findContractHash(_readContractHashes(hashesPath), _name);
        require(built, string.concat(_name, " is not in ", hashesPath));
        deployed = vm.computeCreate2Address(
            vm.parseTomlBytes32(permanentValues, "$.permanent_contracts.create2_factory_salt"),
            hash.evmBytecodeHash,
            Utils.DETERMINISTIC_CREATE2_ADDRESS
        );
        require(deployed.code.length != 0, string.concat("no ", _name, " where the fixture deployed it"));
    }

    /// @notice Reads an `AllContractsHashes.json`: this build's, or a previous release's, frozen next to its chain
    ///         states by `yarn new-release`.
    function _readContractHashes(string memory _path) internal view returns (ContractHash[] memory) {
        return
            abi.decode(
                vm.parseJsonTypeArray(
                    vm.readFile(_path),
                    "$",
                    "ContractHash(string contractName,bytes32 evmBytecodeHash,bytes32 evmDeployedBytecodeHash)"
                ),
                (ContractHash[])
            );
    }

    /// @param _name An `l1-contracts` contract's name.
    /// @return built Whether the build has `_name`.
    function _findContractHash(
        ContractHash[] memory _hashes,
        string memory _name
    ) internal pure returns (bool built, ContractHash memory hash) {
        bytes32 contractName = keccak256(bytes(string.concat("l1-contracts/", _name)));
        for (uint256 i = 0; i < _hashes.length; ++i) {
            if (keccak256(bytes(_hashes[i].contractName)) == contractName) {
                return (true, _hashes[i]);
            }
        }
    }

    /// @notice Gives the loaded ecosystem a production ecosystem's authority, which the anvil fixtures partly leave
    ///         with their deployer: governance owns the core contracts and both upgrade executors, the owner of the
    ///         ecosystem ProxyAdmin and the owner of the CTM.
    function _handAuthorityToGovernance(PreviousRelease memory _release) internal {
        _transferTwoStep(_release.bridgehub, _release.governance);
        _transferTwoStep(_release.sharedBridge, _release.governance);
        _transferTwoStep(_release.nativeTokenVault, _release.governance);
        _transferTwoStep(_release.nullifier, _release.governance);
        _transferTwoStep(IOwnable(Utils.getProxyAdminAddress(_release.bridgehub)).owner(), _release.governance);
        _transferTwoStep(IOwnable(_release.chainTypeManager).owner(), _release.governance);
    }

    /// @notice Hands `_chain` to a new `ChainAdminOwnable` owned by the fixture's deployer, as production chains are
    ///         administered through a ChainAdmin rather than an EOA.
    function _installChainAdmin(FixtureChain memory _chain) internal returns (address chainAdmin) {
        chainAdmin = address(new ChainAdminOwnable(ANVIL_FIXTURE_DEPLOYER, ANVIL_FIXTURE_DEPLOYER));
        vm.prank(IGetters(_chain.diamondProxy).getAdmin());
        IAdmin(_chain.diamondProxy).setPendingAdmin(chainAdmin);
        IChainAdminOwnable.Call[] memory accept = new IChainAdminOwnable.Call[](1);
        accept[0] = IChainAdminOwnable.Call({
            target: _chain.diamondProxy,
            value: 0,
            data: abi.encodeCall(IAdmin.acceptAdmin, ())
        });
        vm.prank(ANVIL_FIXTURE_DEPLOYER);
        IChainAdminOwnable(chainAdmin).multicall(accept, true);
    }

    /// @notice The fixture chain `_chainId`, positioned at batch zero for {_settleBatch}. Batch zero is rebuilt from
    ///         the release's genesis root and checked against the chain's stored hash, since the chain keeps only that
    ///         hash.
    /// @param _release The release {_loadPreviousRelease} loaded.
    function _fixtureChain(
        PreviousRelease memory _release,
        uint256 _chainId
    ) internal view returns (FixtureChain memory chain) {
        string memory addresses = vm.readFile(
            string.concat(
                vm.projectRoot(),
                ANVIL_INTEROP_DIR,
                "/chain-states/",
                _release.stateVersion,
                "/addresses.json"
            )
        );
        for (uint256 i = 0; addresses.keyExists(string.concat(".chainAddresses[", vm.toString(i), "]")); ++i) {
            string memory entry = string.concat(".chainAddresses[", vm.toString(i), "]");
            if (addresses.readUint(string.concat(entry, ".chainId")) == _chainId) {
                chain.chainId = _chainId;
                chain.diamondProxy = addresses.readAddress(string.concat(entry, ".diamondProxy"));
            }
        }
        require(chain.diamondProxy != address(0), "chain not in the fixture");
        require(IGetters(chain.diamondProxy).getTotalBatchesCommitted() == 0, "fixture chain already committed");

        chain.lastBatch = IExecutor.StoredBatchInfo({
            batchNumber: 0,
            batchHash: _release.genesisRoot,
            indexRepeatedStorageChanges: 0,
            numberOfLayer1Txs: 0,
            priorityOperationsHash: EMPTY_STRING_KECCAK,
            dependencyRootsRollingHash: bytes32(0),
            l2LogsTreeRoot: bytes32(0),
            timestamp: 0,
            commitment: GENESIS_BATCH_COMMITMENT
        });
        require(
            keccak256(abi.encode(chain.lastBatch)) == IGetters(chain.diamondProxy).storedBatchHash(0),
            "batch zero does not match the chain's stored genesis batch"
        );
    }

    /// @notice Gives `_chain` the Validium DA pair commit requires, which the fixture chains lack. Sent as the
    ///         chain's admin, so it runs before the admin is handed over.
    function _prepareSettlement(FixtureChain memory _chain) internal {
        ValidiumL1DAValidator daValidator = new ValidiumL1DAValidator();
        vm.prank(IGetters(_chain.diamondProxy).getAdmin());
        IAdmin(_chain.diamondProxy).setDAValidatorPair(address(daValidator), L2DACommitmentScheme.EMPTY_NO_DA);
    }

    /// @notice Gives `_chain` the ZKsync OS blobs DA pair the release's CTM deployment allowed, which a chain with
    ///         interop enabled needs to cross an upgrade ({docs/interop-gating.md#publishing-da-requirement}). Sent as
    ///         the chain's admin, after {_settleBatch}, which commits against the Validium pair.
    function _setPublishingDAPair(PreviousRelease memory _release, FixtureChain memory _chain) internal {
        address blobsValidator = _fixtureCreate2Contract(_release, "BlobsL1DAValidatorZKsyncOS");
        require(
            RollupDAManager(IAdmin(_chain.diamondProxy).getRollupDAManager()).isPairAllowed(
                blobsValidator,
                L2DACommitmentScheme.BLOBS_ZKSYNC_OS
            ),
            "the fixture's blobs DA pair is not allowed"
        );
        vm.prank(IGetters(_chain.diamondProxy).getAdmin());
        IAdmin(_chain.diamondProxy).setDAValidatorPair(blobsValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS);
    }

    /// @notice Commits, proves and executes one empty batch on `_chain` through its CTM's ValidatorTimelock, as the
    ///         fixture's operator, so its L1 state is what settling reaches: a pending system upgrade tx goes into
    ///         the batch, and every committed batch is executed. Proven with the mock proof the testnet verifier
    ///         accepts.
    function _settleBatch(FixtureChain memory _chain) internal {
        IGetters getters = IGetters(_chain.diamondProxy);
        IValidatorTimelock timelock = IValidatorTimelock(
            IChainTypeManager(getters.getChainTypeManager()).validatorTimelockPostV29()
        );
        IExecutor.StoredBatchInfo memory prevBatch = _chain.lastBatch;
        uint64 batchNumber = prevBatch.batchNumber + 1;
        // A batch without L2->L1 logs or interop has the genesis chain batch root; MessageRoot rejects a zero one.
        bytes32 emptyBatchRoot = getters.l2LogsRootHash(0);

        (, uint32 minor, ) = getters.getSemverProtocolVersion();
        bytes memory commitData = _encodeCommit(_chain, prevBatch, batchNumber, emptyBatchRoot, minor);

        vm.recordLogs();
        vm.prank(ANVIL_FIXTURE_DEPLOYER);
        timelock.commitBatchesSharedBridge(_chain.diamondProxy, batchNumber, batchNumber, commitData);
        IExecutor.StoredBatchInfo memory storedBatch = IExecutor.StoredBatchInfo({
            batchNumber: batchNumber,
            batchHash: prevBatch.batchHash,
            indexRepeatedStorageChanges: 0,
            numberOfLayer1Txs: 0,
            priorityOperationsHash: EMPTY_STRING_KECCAK,
            dependencyRootsRollingHash: bytes32(0),
            l2LogsTreeRoot: emptyBatchRoot,
            timestamp: 0,
            commitment: _committedCommitment(_chain.diamondProxy)
        });
        assertEq(keccak256(abi.encode(storedBatch)), getters.storedBatchHash(batchNumber), "rebuilt batch mismatch");

        IExecutor.StoredBatchInfo[] memory batches = new IExecutor.StoredBatchInfo[](1);
        batches[0] = storedBatch;
        uint256[] memory proof = new uint256[](4);
        proof[0] = ZKSYNC_OS_MOCK_VERIFICATION_TYPE;
        proof[2] = ZKSYNC_OS_MOCK_PROOF_MAGIC;
        proof[3] = uint256(storedBatch.commitment) >> PUBLIC_INPUT_SHIFT;
        (, , bytes memory proveData) = TestUtils.encodeProveBatchesData(prevBatch, batches, proof);
        vm.prank(ANVIL_FIXTURE_DEPLOYER);
        timelock.proveBatchesSharedBridge(_chain.diamondProxy, batchNumber, batchNumber, proveData);

        (, , bytes memory executeData) = TestUtils.encodeExecuteBatchesData(batches, new PriorityOpsBatchInfo[](1));
        vm.prank(ANVIL_FIXTURE_DEPLOYER);
        timelock.executeBatchesSharedBridge(_chain.diamondProxy, batchNumber, batchNumber, executeData);

        assertEq(getters.getTotalBatchesExecuted(), batchNumber, "batch not executed");
        assertEq(getters.getL2SystemContractsUpgradeTxHash(), bytes32(0), "system upgrade tx still pending");
        _chain.lastBatch = storedBatch;
    }

    function _encodeCommit(
        FixtureChain memory _chain,
        IExecutor.StoredBatchInfo memory _prevBatch,
        uint64 _batchNumber,
        bytes32 _emptyBatchRoot,
        uint32 _minor
    ) private view returns (bytes memory) {
        IGetters getters = IGetters(_chain.diamondProxy);
        CommitBatchInfoZKsyncOSV5[] memory commits = new CommitBatchInfoZKsyncOSV5[](1);
        commits[0] = CommitBatchInfoZKsyncOSV5({
            batchNumber: _batchNumber,
            newStateCommitment: _prevBatch.batchHash,
            numberOfLayer1Txs: 0,
            numberOfLayer2Txs: 0,
            priorityOperationsHash: EMPTY_STRING_KECCAK,
            dependencyRootsRollingHash: bytes32(0),
            l2LogsTreeRoot: _emptyBatchRoot,
            daCommitmentScheme: L2DACommitmentScheme.EMPTY_NO_DA,
            daCommitment: bytes32(0),
            firstBlockTimestamp: uint64(block.timestamp),
            firstBlockNumber: _batchNumber,
            lastBlockTimestamp: uint64(block.timestamp),
            lastBlockNumber: _batchNumber,
            chainId: _chain.chainId,
            // ValidiumL1DAValidator takes the batch's state diff hash, which it does not check.
            operatorDAInput: abi.encode(bytes32(0)),
            slChainId: block.chainid,
            chainConfigHash: getters.getZKsyncOSChainConfigHash()
        });
        if (_minor < BATCH_COMMIT_ENCODING_V6_FIRST_MINOR) {
            return bytes.concat(bytes1(BATCH_COMMIT_ENCODING_V5), abi.encode(_prevBatch, commits));
        }
        CommitBatchInfoZKsyncOS[] memory current = new CommitBatchInfoZKsyncOS[](1);
        CommitBatchInfoZKsyncOSV5 memory c = commits[0];
        current[0] = CommitBatchInfoZKsyncOS({
            batchNumber: c.batchNumber,
            newStateCommitment: c.newStateCommitment,
            numberOfLayer1Txs: c.numberOfLayer1Txs,
            numberOfLayer2Txs: c.numberOfLayer2Txs,
            priorityOperationsHash: c.priorityOperationsHash,
            dependencyRootsRollingHash: c.dependencyRootsRollingHash,
            l2LogsTreeRoot: c.l2LogsTreeRoot,
            daCommitmentScheme: c.daCommitmentScheme,
            daCommitment: c.daCommitment,
            firstBlockTimestamp: c.firstBlockTimestamp,
            firstBlockNumber: c.firstBlockNumber,
            lastBlockTimestamp: c.lastBlockTimestamp,
            lastBlockNumber: c.lastBlockNumber,
            chainId: c.chainId,
            operatorDAInput: c.operatorDAInput,
            slChainId: c.slChainId,
            chainConfigHash: c.chainConfigHash,
            interopFeeUnits: 0
        });
        (, , bytes memory commitData) = TestUtils.encodeCommitBatchesDataZKsyncOS(_prevBatch, current);
        return commitData;
    }

    function _committedCommitment(address _diamondProxy) private returns (bytes32 commitment) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == _diamondProxy && logs[i].topics[0] == ICommitter.BlockCommit.selector) {
                commitment = logs[i].topics[3];
                ++found;
            }
        }
        assertEq(found, 1, "expected one BlockCommit");
    }

    function _transferTwoStep(address _target, address _newOwner) private {
        address owner = IOwnable(_target).owner();
        if (owner == _newOwner) {
            return;
        }
        vm.prank(owner);
        IOwnable(_target).transferOwnership(_newOwner);
        vm.prank(_newOwner);
        IOwnable(_target).acceptOwnership();
    }
}
