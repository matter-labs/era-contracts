// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ValidatorTimelock} from "contracts/state-transition/validators/ValidatorTimelock.sol";
import {EraMultisigValidator} from "contracts/state-transition/validators/EraMultisigValidator.sol";
import {IEraMultisigValidator} from "contracts/state-transition/validators/interfaces/IEraMultisigValidator.sol";
import {IValidatorTimelock} from "contracts/state-transition/validators/interfaces/IValidatorTimelock.sol";
import {IExecutor} from "contracts/state-transition/chain-interfaces/IExecutor.sol";
import {ICommitter} from "contracts/state-transition/chain-interfaces/ICommitter.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {DummyBridgehub} from "contracts/dev-contracts/test/DummyBridgehub.sol";
import {DummyChainTypeManagerForValidatorTimelock} from "contracts/dev-contracts/test/DummyChainTypeManagerForValidatorTimelock.sol";
import {AddressHasNoCode, RoleAccessDenied} from "contracts/common/L1ContractErrors.sol";
import {
    AlreadySigned,
    ExecutionDelayNotConfigurable,
    InvalidKeySignature,
    KeyAlreadyUsed,
    KeyNotInPool,
    MemberAlreadyExists,
    MemberDoesNotExist,
    NotEnoughSignatures,
    NotSigner
} from "contracts/state-transition/L1StateTransitionErrors.sol";

contract EraMultisigValidatorTest is Test {
    /// @dev A member's pool of one-time keys. The tree is laid out as OpenZeppelin's `StandardMerkleTree` does it:
    /// leaves sorted by hash, nodes in a flat array with the root first.
    struct KeyPool {
        address[] keys;
        uint256[] privateKeys;
        bytes32[] nodes;
        // Position of each key's leaf in `nodes`, in key order.
        uint256[] leafPositions;
        // Index of the next unused key, for `_approve`.
        uint256 nextKey;
    }

    // Odd, so that the tree is unbalanced and proofs have different lengths.
    uint256 internal constant POOL_SIZE = 5;
    // Order of the secp256k1 group, to build the high-s twin of a signature.
    uint256 internal constant SECP256K1_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    EraMultisigValidator eraMultisig;
    ValidatorTimelock validatorTimelock;
    DummyBridgehub dummyBridgehub;
    DummyChainTypeManagerForValidatorTimelock chainTypeManager;

    address owner;
    address chainAddress;
    address executor;
    address relayer;
    address nonMember;

    KeyPool internal pool1;
    KeyPool internal pool2;
    KeyPool internal pool3;
    bytes32 root1;
    bytes32 root2;
    bytes32 root3;

    uint256 chainId;
    uint32 executionDelay;

    bytes32 precommitterRole;
    bytes32 committerRole;
    bytes32 reverterRole;
    bytes32 proverRole;
    bytes32 executorRole;

    function setUp() public {
        owner = makeAddr("owner");
        chainAddress = makeAddr("chainAddress");
        executor = makeAddr("executor");
        relayer = makeAddr("relayer");
        nonMember = makeAddr("nonMember");

        chainId = 1;
        executionDelay = 0;

        // Deploy dummy bridgehub and register chain
        dummyBridgehub = new DummyBridgehub();
        chainTypeManager = new DummyChainTypeManagerForValidatorTimelock(owner, chainAddress);
        vm.mockCall(chainAddress, abi.encodeCall(IGetters.getAdmin, ()), abi.encode(owner));
        vm.mockCall(chainAddress, abi.encodeCall(IGetters.getChainId, ()), abi.encode(chainId));
        dummyBridgehub.setZKChain(chainId, chainAddress);

        // Deploy the downstream ValidatorTimelock (the one EraMultisig forwards to)
        validatorTimelock = ValidatorTimelock(_deployValidatorTimelock(owner, executionDelay));

        // Mock the validator timelock to accept forwarded calls
        vm.mockCall(
            address(validatorTimelock),
            abi.encodeWithSelector(ICommitter.commitBatchesSharedBridge.selector),
            ""
        );
        vm.mockCall(
            address(validatorTimelock),
            abi.encodeWithSelector(IExecutor.proveBatchesSharedBridge.selector),
            ""
        );
        vm.mockCall(
            address(validatorTimelock),
            abi.encodeWithSelector(IExecutor.executeBatchesSharedBridge.selector),
            ""
        );
        vm.mockCall(
            address(validatorTimelock),
            abi.encodeWithSelector(IExecutor.revertBatchesSharedBridge.selector),
            ""
        );
        vm.mockCall(
            address(validatorTimelock),
            abi.encodeWithSelector(IValidatorTimelock.precommitSharedBridge.selector),
            ""
        );

        // Deploy EraMultisigValidator via proxy
        eraMultisig = EraMultisigValidator(_deployEraMultisig(owner, executionDelay, address(validatorTimelock)));

        // Cache role identifiers
        precommitterRole = eraMultisig.PRECOMMITTER_ROLE();
        committerRole = eraMultisig.COMMITTER_ROLE();
        reverterRole = eraMultisig.REVERTER_ROLE();
        proverRole = eraMultisig.PROVER_ROLE();
        executorRole = eraMultisig.EXECUTOR_ROLE();

        // Grant executor all validator roles on the EraMultisigValidator
        vm.prank(owner);
        eraMultisig.addValidatorForChainId(chainId, executor);

        // Setup default multisig: 3 members, threshold 2
        root1 = _buildPool(pool1, "member1");
        root2 = _buildPool(pool2, "member2");
        root3 = _buildPool(pool3, "member3");
        _changeMembers(_roots(root1, root2, root3), new bytes32[](0));
        vm.prank(owner);
        eraMultisig.changeThreshold(2);
    }

    function _deployValidatorTimelock(address _owner, uint32 _delay) internal returns (address) {
        ProxyAdmin admin = new ProxyAdmin();
        ValidatorTimelock impl = new ValidatorTimelock(address(dummyBridgehub));
        return
            address(
                new TransparentUpgradeableProxy(
                    address(impl),
                    address(admin),
                    abi.encodeCall(ValidatorTimelock.initialize, (_owner, _delay))
                )
            );
    }

    function _deployEraMultisig(address _owner, uint32 _delay, address _validatorTimelock) internal returns (address) {
        ProxyAdmin admin = new ProxyAdmin();
        EraMultisigValidator impl = new EraMultisigValidator(address(dummyBridgehub));
        return
            address(
                new TransparentUpgradeableProxy(
                    address(impl),
                    address(admin),
                    abi.encodeCall(IEraMultisigValidator.initialize, (_owner, _delay, _validatorTimelock))
                )
            );
    }

    /// @dev Like `_deployEraMultisig`, but the proxy is placed at `_at`: its creation code runs there, as forge-std's
    /// `deployCodeTo` does, so the constructor initializes the proxy's own storage.
    function _deployEraMultisigAt(
        address _at,
        address _owner,
        uint32 _delay,
        address _validatorTimelock
    ) internal returns (address) {
        ProxyAdmin admin = new ProxyAdmin();
        EraMultisigValidator impl = new EraMultisigValidator(address(dummyBridgehub));
        bytes memory initData = abi.encodeCall(IEraMultisigValidator.initialize, (_owner, _delay, _validatorTimelock));
        vm.etch(
            _at,
            abi.encodePacked(
                type(TransparentUpgradeableProxy).creationCode,
                abi.encode(address(impl), address(admin), initData)
            )
        );
        (bool success, bytes memory runtimeCode) = _at.call("");
        require(success, "proxy deployment failed");
        vm.etch(_at, runtimeCode);
        return _at;
    }

    function _sampleBatchData() internal pure returns (uint256, uint256, bytes memory) {
        return (1, 10, hex"aabbccdd");
    }

    function _sampleHash() internal view returns (bytes32) {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();
        return eraMultisig.calculateHash(chainAddress, from, to, data);
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      ONE-TIME KEY POOLS
    // ═══════════════════════════════════════════════════════════════════

    /// @dev Fills `_pool` with `POOL_SIZE` fresh keys and returns its root.
    function _buildPool(KeyPool storage _pool, string memory _label) internal returns (bytes32) {
        address[] memory keys = new address[](POOL_SIZE);
        uint256[] memory privateKeys = new uint256[](POOL_SIZE);
        for (uint256 i = 0; i < POOL_SIZE; ++i) {
            (keys[i], privateKeys[i]) = makeAddrAndKey(string.concat(_label, "-key-", vm.toString(i)));
        }
        return _setPool(_pool, keys, privateKeys);
    }

    function _setPool(
        KeyPool storage _pool,
        address[] memory _keys,
        uint256[] memory _privateKeys
    ) internal returns (bytes32) {
        (bytes32[] memory nodes, uint256[] memory leafPositions) = _buildTree(_keys);
        _pool.keys = _keys;
        _pool.privateKeys = _privateKeys;
        _pool.nodes = nodes;
        _pool.leafPositions = leafPositions;
        _pool.nextKey = 0;
        return nodes[0];
    }

    function _keyLeaf(address _key) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(_key))));
    }

    function _hashPair(bytes32 _a, bytes32 _b) internal pure returns (bytes32) {
        return _a < _b ? keccak256(abi.encodePacked(_a, _b)) : keccak256(abi.encodePacked(_b, _a));
    }

    function _buildTree(
        address[] memory _keys
    ) internal pure returns (bytes32[] memory nodes, uint256[] memory leafPositions) {
        uint256 count = _keys.length;
        bytes32[] memory leaves = new bytes32[](count);
        uint256[] memory order = new uint256[](count);
        for (uint256 i = 0; i < count; ++i) {
            leaves[i] = _keyLeaf(_keys[i]);
            order[i] = i;
        }
        // Insertion sort of the key indices by leaf hash.
        for (uint256 i = 1; i < count; ++i) {
            for (uint256 j = i; j > 0 && leaves[order[j - 1]] > leaves[order[j]]; --j) {
                (order[j - 1], order[j]) = (order[j], order[j - 1]);
            }
        }
        nodes = new bytes32[](2 * count - 1);
        leafPositions = new uint256[](count);
        for (uint256 i = 0; i < count; ++i) {
            uint256 position = nodes.length - 1 - i;
            nodes[position] = leaves[order[i]];
            leafPositions[order[i]] = position;
        }
        for (uint256 i = nodes.length - count; i > 0; --i) {
            nodes[i - 1] = _hashPair(nodes[2 * i - 1], nodes[2 * i]);
        }
    }

    function _proof(KeyPool storage _pool, uint256 _keyIndex) internal view returns (bytes32[] memory proof) {
        uint256 position = _pool.leafPositions[_keyIndex];
        uint256 length = 0;
        for (uint256 i = position; i > 0; i = (i - 1) / 2) {
            ++length;
        }
        proof = new bytes32[](length);
        for (uint256 k = 0; position > 0; ++k) {
            proof[k] = _pool.nodes[position % 2 == 1 ? position + 1 : position - 1];
            position = (position - 1) / 2;
        }
    }

    /// @dev The signature of key `_keyIndex` approving `_hash` for the member owning `_pool`.
    function _signature(KeyPool storage _pool, uint256 _keyIndex, bytes32 _hash) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            _pool.privateKeys[_keyIndex],
            eraMultisig.approvalDigest(_pool.nodes[0], _hash)
        );
        return abi.encodePacked(r, s, v);
    }

    /// @dev Approves `_hash` for the member owning `_pool` with its next unused key, submitted by a relayer.
    function _approve(KeyPool storage _pool, bytes32 _hash) internal returns (address key) {
        uint256 keyIndex = _pool.nextKey++;
        key = _pool.keys[keyIndex];
        bytes32 root = _pool.nodes[0];
        vm.prank(relayer);
        eraMultisig.approveHash(root, _hash, _signature(_pool, keyIndex, _hash), _proof(_pool, keyIndex));
    }

    function _changeMembers(bytes32[] memory _toAdd, bytes32[] memory _toRemove) internal {
        vm.prank(owner);
        eraMultisig.changeExecutionMultisigMember(_toAdd, _toRemove);
    }

    function _roots(bytes32 _root) internal pure returns (bytes32[] memory roots) {
        roots = new bytes32[](1);
        roots[0] = _root;
    }

    function _roots(bytes32 _rootA, bytes32 _rootB, bytes32 _rootC) internal pure returns (bytes32[] memory roots) {
        roots = new bytes32[](3);
        roots[0] = _rootA;
        roots[1] = _rootB;
        roots[2] = _rootC;
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      INITIALIZATION
    // ═══════════════════════════════════════════════════════════════════

    function test_initialize_setsOwner() public view {
        assertEq(eraMultisig.owner(), owner);
    }

    function test_initialize_setsValidatorTimelock() public view {
        assertEq(eraMultisig.validatorTimelock(), address(validatorTimelock));
    }

    function test_initialize_revertsOnDoubleInit() public {
        vm.expectRevert();
        eraMultisig.initialize(owner, executionDelay, address(validatorTimelock));
    }

    function test_initialize_parentTwoParamInitializeReverts() public {
        // The 2-param initialize inherited from ValidatorTimelock is disabled
        ProxyAdmin admin = new ProxyAdmin();
        EraMultisigValidator impl = new EraMultisigValidator(address(dummyBridgehub));
        vm.expectRevert();
        new TransparentUpgradeableProxy(
            address(impl),
            address(admin),
            abi.encodeCall(ValidatorTimelock.initialize, (owner, executionDelay))
        );
    }

    function test_initialize_revertsIfTimelockHasNoCode() public {
        address eoa = makeAddr("eoa");
        ProxyAdmin admin = new ProxyAdmin();
        EraMultisigValidator impl = new EraMultisigValidator(address(dummyBridgehub));
        vm.expectRevert(abi.encodeWithSelector(AddressHasNoCode.selector, eoa));
        new TransparentUpgradeableProxy(
            address(impl),
            address(admin),
            abi.encodeCall(IEraMultisigValidator.initialize, (owner, executionDelay, eoa))
        );
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      THRESHOLD MANAGEMENT
    // ═══════════════════════════════════════════════════════════════════

    function test_changeThreshold_setsNewValue() public {
        vm.prank(owner);
        eraMultisig.changeThreshold(5);
        assertEq(eraMultisig.threshold(), 5);
    }

    function test_changeThreshold_emitsEvent() public {
        vm.prank(owner);
        vm.expectEmit(false, false, false, true, address(eraMultisig));
        emit IEraMultisigValidator.ThresholdChanged(3);
        eraMultisig.changeThreshold(3);
    }

    function test_changeThreshold_revertsIfNotOwner() public {
        vm.prank(nonMember);
        vm.expectRevert("Ownable: caller is not the owner");
        eraMultisig.changeThreshold(1);
    }

    function test_changeThreshold_canSetToZero() public {
        vm.prank(owner);
        eraMultisig.changeThreshold(0);
        assertEq(eraMultisig.threshold(), 0);
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      MEMBERSHIP MANAGEMENT
    // ═══════════════════════════════════════════════════════════════════

    function test_changeMembers_addsMembers() public view {
        assertTrue(eraMultisig.executionMultisigMember(root1));
        assertTrue(eraMultisig.executionMultisigMember(root2));
        assertTrue(eraMultisig.executionMultisigMember(root3));
    }

    function test_changeMembers_removesMembers() public {
        _changeMembers(new bytes32[](0), _roots(root3));

        assertFalse(eraMultisig.executionMultisigMember(root3));
    }

    function test_changeMembers_emitsEventsOnAdd() public {
        bytes32 newRoot = keccak256("newRoot");

        vm.prank(owner);
        vm.expectEmit(true, false, false, true, address(eraMultisig));
        emit IEraMultisigValidator.MultisigMemberChanged(newRoot, true);
        eraMultisig.changeExecutionMultisigMember(_roots(newRoot), new bytes32[](0));
    }

    function test_changeMembers_emitsEventsOnRemove() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, true, address(eraMultisig));
        emit IEraMultisigValidator.MultisigMemberChanged(root1, false);
        eraMultisig.changeExecutionMultisigMember(new bytes32[](0), _roots(root1));
    }

    function test_changeMembers_revertsIfNotOwner() public {
        vm.prank(nonMember);
        vm.expectRevert("Ownable: caller is not the owner");
        eraMultisig.changeExecutionMultisigMember(new bytes32[](0), new bytes32[](0));
    }

    function test_changeMembers_revertsIfAddingExistingMember() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(MemberAlreadyExists.selector, root1));
        eraMultisig.changeExecutionMultisigMember(_roots(root1), new bytes32[](0));
    }

    function test_changeMembers_revertsIfRemovingNonMember() public {
        bytes32 unknownRoot = keccak256("unknownRoot");

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(MemberDoesNotExist.selector, unknownRoot));
        eraMultisig.changeExecutionMultisigMember(new bytes32[](0), _roots(unknownRoot));
    }

    function test_changeMembers_addAndRemoveInSameCall() public {
        // A member rotating to a new pool: the old root goes out and the new one comes in atomically.
        bytes32 newRoot = keccak256("newRoot");

        _changeMembers(_roots(newRoot), _roots(root1));

        assertTrue(eraMultisig.executionMultisigMember(newRoot));
        assertFalse(eraMultisig.executionMultisigMember(root1));
    }

    function test_changeMembers_removeAndAddSameRoot() public {
        // Remove and then add the same root in one call — add wins (executed second)
        _changeMembers(_roots(root1), _roots(root1));

        assertTrue(eraMultisig.executionMultisigMember(root1));
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      HASH APPROVAL
    // ═══════════════════════════════════════════════════════════════════

    function test_approveHash_recordsApproval() public {
        bytes32 hash = _sampleHash();

        address key = _approve(pool1, hash);

        assertTrue(eraMultisig.individualApprovals(root1, hash));
        assertTrue(eraMultisig.usedKeys(key));
        assertFalse(eraMultisig.usedKeys(pool1.keys[1]));
        assertEq(eraMultisig.getApprovals(hash), 1);
    }

    function test_approveHash_emitsEvent() public {
        bytes32 hash = _sampleHash();

        vm.expectEmit(true, true, true, true, address(eraMultisig));
        emit IEraMultisigValidator.HashApproved(root1, pool1.keys[0], hash);
        _approve(pool1, hash);
    }

    function test_approveHash_anyoneCanSubmit() public {
        // The submitter is irrelevant: the signature decides which member approves.
        bytes32 hash = _sampleHash();
        bytes memory signature = _signature(pool1, 0, hash);
        bytes32[] memory proof = _proof(pool1, 0);

        vm.prank(nonMember);
        eraMultisig.approveHash(root1, hash, signature, proof);

        assertTrue(eraMultisig.individualApprovals(root1, hash));
    }

    function test_approveHash_revertsIfRootNotMember() public {
        KeyPool storage outsiderPool = pool3;
        _changeMembers(new bytes32[](0), _roots(root3));
        bytes32 hash = _sampleHash();
        bytes memory signature = _signature(outsiderPool, 0, hash);
        bytes32[] memory proof = _proof(outsiderPool, 0);

        vm.expectRevert(NotSigner.selector);
        eraMultisig.approveHash(root3, hash, signature, proof);
    }

    function test_approveHash_revertsIfMemberAlreadyApprovedWithAnotherKey() public {
        // One member counts once per hash, whatever key of its pool signs.
        bytes32 hash = _sampleHash();
        _approve(pool1, hash);
        bytes memory signature = _signature(pool1, 1, hash);
        bytes32[] memory proof = _proof(pool1, 1);

        vm.expectRevert(AlreadySigned.selector);
        eraMultisig.approveHash(root1, hash, signature, proof);
    }

    function test_approveHash_revertsIfKeyAlreadyUsed() public {
        bytes32 hash1 = eraMultisig.calculateHash(chainAddress, 1, 10, hex"aa");
        bytes32 hash2 = eraMultisig.calculateHash(chainAddress, 1, 10, hex"bb");
        address key = _approve(pool1, hash1);
        bytes memory signature = _signature(pool1, 0, hash2);
        bytes32[] memory proof = _proof(pool1, 0);

        vm.expectRevert(abi.encodeWithSelector(KeyAlreadyUsed.selector, key));
        eraMultisig.approveHash(root1, hash2, signature, proof);
    }

    function test_approveHash_keyInTwoPoolsCanSignOnlyOnce() public {
        // A misconfigured pool shares a key with member1's pool. The key is single-use across all pools.
        KeyPool storage overlappingPool = pool3;
        address[] memory keys = new address[](2);
        uint256[] memory privateKeys = new uint256[](2);
        (keys[0], privateKeys[0]) = (pool1.keys[0], pool1.privateKeys[0]);
        (keys[1], privateKeys[1]) = makeAddrAndKey("overlapping-key-1");
        _changeMembers(new bytes32[](0), _roots(root3));
        bytes32 overlappingRoot = _setPool(overlappingPool, keys, privateKeys);
        _changeMembers(_roots(overlappingRoot), new bytes32[](0));

        bytes32 hash = _sampleHash();
        address key = _approve(pool1, hash);
        bytes memory signature = _signature(overlappingPool, 0, hash);
        bytes32[] memory proof = _proof(overlappingPool, 0);

        vm.expectRevert(abi.encodeWithSelector(KeyAlreadyUsed.selector, key));
        eraMultisig.approveHash(overlappingRoot, hash, signature, proof);
    }

    function test_approveHash_revertsIfKeyNotInPool() public {
        // member2's key, with a valid proof against member2's root, can't approve for member1.
        bytes32 hash = _sampleHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pool2.privateKeys[0], eraMultisig.approvalDigest(root1, hash));
        bytes memory signature = abi.encodePacked(r, s, v);
        bytes32[] memory proof = _proof(pool2, 0);

        vm.expectRevert(abi.encodeWithSelector(KeyNotInPool.selector, root1, pool2.keys[0]));
        eraMultisig.approveHash(root1, hash, signature, proof);
    }

    function test_approveHash_revertsOnProofOfAnotherKey() public {
        bytes32 hash = _sampleHash();
        bytes memory signature = _signature(pool1, 0, hash);
        bytes32[] memory proof = _proof(pool1, 1);

        vm.expectRevert(abi.encodeWithSelector(KeyNotInPool.selector, root1, pool1.keys[0]));
        eraMultisig.approveHash(root1, hash, signature, proof);
    }

    function test_approveHash_revertsOnSignatureOfAnotherHash() public {
        // A signature of another hash recovers some unrelated address, which is not in the pool.
        bytes32 hash = _sampleHash();
        bytes32 otherHash = keccak256("otherHash");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pool1.privateKeys[0], eraMultisig.approvalDigest(root1, otherHash));
        address recovered = ecrecover(eraMultisig.approvalDigest(root1, hash), v, r, s);
        bytes32[] memory proof = _proof(pool1, 0);

        vm.expectRevert(abi.encodeWithSelector(KeyNotInPool.selector, root1, recovered));
        eraMultisig.approveHash(root1, hash, abi.encodePacked(r, s, v), proof);
    }

    function test_approveHash_revertsOnHighSSignature() public {
        // The high-s twin of a valid signature recovers the same key, but is rejected as malleable.
        bytes32 hash = _sampleHash();
        bytes32 digest = eraMultisig.approvalDigest(root1, hash);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pool1.privateKeys[0], digest);
        bytes32 highS = bytes32(SECP256K1_N - uint256(s));
        uint8 flippedV = v == 27 ? 28 : 27;
        assertEq(ecrecover(digest, flippedV, r, highS), pool1.keys[0]);
        bytes32[] memory proof = _proof(pool1, 0);

        vm.expectRevert(InvalidKeySignature.selector);
        eraMultisig.approveHash(root1, hash, abi.encodePacked(r, highS, flippedV), proof);
    }

    function test_approveHash_revertsOnShortSignature() public {
        // 64-byte (EIP-2098) signatures are not accepted.
        bytes32 hash = _sampleHash();
        (, bytes32 r, bytes32 s) = vm.sign(pool1.privateKeys[0], eraMultisig.approvalDigest(root1, hash));
        bytes32[] memory proof = _proof(pool1, 0);

        vm.expectRevert(InvalidKeySignature.selector);
        eraMultisig.approveHash(root1, hash, abi.encodePacked(r, s), proof);
    }

    function test_approvalDigest_isEip712HashOfApproval() public view {
        bytes32 hash = _sampleHash();
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("EraMultisigValidator"),
                keccak256("1"),
                block.chainid,
                address(eraMultisig)
            )
        );
        bytes32 structHash = keccak256(abi.encode(keccak256("Approval(bytes32 keysRoot,bytes32 hash)"), root1, hash));

        assertEq(
            eraMultisig.approvalDigest(root1, hash),
            keccak256(abi.encodePacked(hex"1901", domainSeparator, structHash))
        );
    }

    function test_approveHash_revertsOnSignatureOfRawHash() public {
        // The key must sign the approval digest: a signature of the hash itself recovers an unrelated address.
        bytes32 hash = _sampleHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pool1.privateKeys[0], hash);
        address recovered = ecrecover(eraMultisig.approvalDigest(root1, hash), v, r, s);
        bytes32[] memory proof = _proof(pool1, 0);

        vm.expectRevert(abi.encodeWithSelector(KeyNotInPool.selector, root1, recovered));
        eraMultisig.approveHash(root1, hash, abi.encodePacked(r, s, v), proof);
        assertFalse(eraMultisig.usedKeys(pool1.keys[0]));
    }

    function test_approveHash_revertsOnSignatureForAnotherRoot() public {
        // A key in two pools: its signature approving for member1 can't be submitted for the other member.
        address[] memory keys = new address[](2);
        uint256[] memory privateKeys = new uint256[](2);
        (keys[0], privateKeys[0]) = (pool1.keys[0], pool1.privateKeys[0]);
        (keys[1], privateKeys[1]) = makeAddrAndKey("overlapping-key-1");
        _changeMembers(new bytes32[](0), _roots(root3));
        bytes32 overlappingRoot = _setPool(pool3, keys, privateKeys);
        _changeMembers(_roots(overlappingRoot), new bytes32[](0));

        bytes32 hash = _sampleHash();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pool1.privateKeys[0], eraMultisig.approvalDigest(root1, hash));
        address recovered = ecrecover(eraMultisig.approvalDigest(overlappingRoot, hash), v, r, s);
        bytes32[] memory proof = _proof(pool3, 0);

        vm.expectRevert(abi.encodeWithSelector(KeyNotInPool.selector, overlappingRoot, recovered));
        eraMultisig.approveHash(overlappingRoot, hash, abi.encodePacked(r, s, v), proof);
        assertFalse(eraMultisig.usedKeys(pool1.keys[0]));
    }

    function test_approveHash_multipleMembers() public {
        bytes32 hash = _sampleHash();

        _approve(pool1, hash);
        _approve(pool2, hash);
        _approve(pool3, hash);

        assertEq(eraMultisig.getApprovals(hash), 3);
    }

    function test_approveHash_differentHashesUseDifferentKeys() public {
        bytes32 hash1 = eraMultisig.calculateHash(chainAddress, 1, 10, hex"aa");
        bytes32 hash2 = eraMultisig.calculateHash(chainAddress, 1, 10, hex"bb");

        address key1 = _approve(pool1, hash1);
        address key2 = _approve(pool1, hash2);

        assertTrue(key1 != key2);
        assertTrue(eraMultisig.usedKeys(key1));
        assertTrue(eraMultisig.usedKeys(key2));
        assertEq(eraMultisig.getApprovals(hash1), 1);
        assertEq(eraMultisig.getApprovals(hash2), 1);
    }

    function test_approveHash_wholePoolCanBeUsed() public {
        // Every key in the pool, including the ones with the longest and shortest proofs, signs exactly once.
        for (uint256 i = 0; i < POOL_SIZE; ++i) {
            bytes32 hash = keccak256(abi.encode("batch", i));
            address key = _approve(pool1, hash);
            assertEq(key, pool1.keys[i]);
            assertTrue(eraMultisig.individualApprovals(root1, hash));
        }
    }

    function testFuzz_approveHash_keyIsSingleUse(bytes32 _hash, bytes32 _otherHash, uint256 _keyIndex) public {
        vm.assume(_hash != _otherHash);
        _keyIndex = bound(_keyIndex, 0, POOL_SIZE - 1);
        bytes32[] memory proof = _proof(pool1, _keyIndex);

        eraMultisig.approveHash(root1, _hash, _signature(pool1, _keyIndex, _hash), proof);

        bytes memory signature = _signature(pool1, _keyIndex, _otherHash);
        vm.expectRevert(abi.encodeWithSelector(KeyAlreadyUsed.selector, pool1.keys[_keyIndex]));
        eraMultisig.approveHash(root1, _otherHash, signature, proof);
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      EN-2FA SERVER COMPATIBILITY
    // ═══════════════════════════════════════════════════════════════════

    // Foundry's public test mnemonic, with the first 5 keys at the paths the en-2fa server derives:
    // `m/44'/60'/<i>'/0/0`. The server's tests pin the same root, proof, approval digest and signature,
    // and match the root against OpenZeppelin's `StandardMerkleTree` JS implementation.
    string internal constant EN2FA_TEST_MNEMONIC = "test test test test test test test test test test test junk";
    bytes32 internal constant EN2FA_TEST_ROOT = 0xfef0cf5a93f4da64d140ce2c8a71770564d2b58847e693f4a2e5b3606dc075df;
    // The validator address and chain the server's approval vector is signed for: the approval digest depends on both.
    // The address is `makeAddr("en2faTestValidator")`, an account address, so no deployment in these tests can take it.
    address internal constant EN2FA_TEST_VALIDATOR = 0x424264EE7243df612d20D90D1f93105E151e3cC9;
    uint256 internal constant EN2FA_TEST_CHAIN_ID = 31337;

    function test_keyTree_matchesEn2faServerRoot() public {
        address[] memory keys = new address[](POOL_SIZE);
        for (uint256 i = 0; i < POOL_SIZE; ++i) {
            string memory path = string.concat("m/44'/60'/", vm.toString(i), "'/0/");
            keys[i] = vm.addr(vm.deriveKey(EN2FA_TEST_MNEMONIC, path, 0));
        }

        (bytes32[] memory nodes, ) = _buildTree(keys);

        assertEq(nodes[0], EN2FA_TEST_ROOT);
    }

    /// @dev The proof of key 1 (m/44'/60'/1'/0/0) in the server's test pool.
    function _en2faKey1Proof() internal pure returns (bytes32[] memory proof) {
        proof = new bytes32[](3);
        proof[0] = 0x9867e386a1b56200fd13ad1dfa586e2cf724aff5278b218daba3a4f1fd0a419b;
        proof[1] = 0xd791b4384f11048b2330e9ec924a5c80226526b5e9d7f65537637981af4d404f;
        proof[2] = 0x005f59c2268e3481a8407b7c7248fc03e603df7ba0475fefa8597579b945ae35;
    }

    function test_approveHash_rejectsSignatureForgedFromPublicKey() public {
        // From key 1's public key alone, which any of its approvals exposes, anyone can make valid signatures of random
        // hashes: pick a and b, let R = aG + bQ, then r = R.x and s = r / b sign e = a * s. This one was made that way.
        address key = 0x8C8d35429F74ec245F8Ef2f4Fd1e551cFF97d650;
        bytes32 forgedHash = 0xe525f543992107f492d07dc63ccf34785911a61314ff58a229847aba2ee7c8f7;
        uint8 v = 27;
        bytes32 r = 0x95210b8587f71ca60d1f7ac8aa325a454e82a97ed05d73c280859808ee148ac8;
        bytes32 s = 0x6d0a5c94901c2a7582f8843810ec14fe6f24aeb8054726b3e479fcff62309316;
        assertEq(ecrecover(forgedHash, v, r, s), key);
        _changeMembers(_roots(EN2FA_TEST_ROOT), new bytes32[](0));

        // The key signs the approval digest, which the forger can't steer, so the forgery recovers an unrelated address
        // and the key stays unused.
        address recovered = ecrecover(eraMultisig.approvalDigest(EN2FA_TEST_ROOT, forgedHash), v, r, s);
        bytes32[] memory proof = _en2faKey1Proof();
        vm.expectRevert(abi.encodeWithSelector(KeyNotInPool.selector, EN2FA_TEST_ROOT, recovered));
        vm.prank(relayer);
        eraMultisig.approveHash(EN2FA_TEST_ROOT, forgedHash, abi.encodePacked(r, s, v), proof);
        assertFalse(eraMultisig.usedKeys(key));
    }

    function test_approveHash_acceptsEn2faServerApproval() public {
        // The approval the server sends for key 1 (m/44'/60'/1'/0/0). Its signature covers the approval digest for the
        // validator address and chain the server's tests pin, so the validator is deployed at that address rather than
        // wherever `setUp`'s deployment lands, which depends on the test environment.
        vm.chainId(EN2FA_TEST_CHAIN_ID);
        eraMultisig = EraMultisigValidator(
            _deployEraMultisigAt(EN2FA_TEST_VALIDATOR, owner, executionDelay, address(validatorTimelock))
        );
        address key = 0x8C8d35429F74ec245F8Ef2f4Fd1e551cFF97d650;
        bytes32 hash = keccak256("en-2fa one-time key vector");
        assertEq(
            eraMultisig.approvalDigest(EN2FA_TEST_ROOT, hash),
            0xa62ae9d396c46b74caf78f2c208d2946d6ba910d80617d5f362392142fc5e2a4
        );
        bytes
            memory signature = hex"5ac6e4f05a82d8062d71350cc26a934c46cb38ae71b438eb4943be5fa2bb5a0f7e2ccf99a98cb21045686b5f4d8e04a25f25a0358d616801f9422645b470b94e1b";
        _changeMembers(_roots(EN2FA_TEST_ROOT), new bytes32[](0));

        vm.expectEmit(true, true, true, true, address(eraMultisig));
        emit IEraMultisigValidator.HashApproved(EN2FA_TEST_ROOT, key, hash);
        vm.prank(relayer);
        eraMultisig.approveHash(EN2FA_TEST_ROOT, hash, signature, _en2faKey1Proof());

        assertTrue(eraMultisig.usedKeys(key));
        assertTrue(eraMultisig.individualApprovals(EN2FA_TEST_ROOT, hash));
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      GET APPROVALS
    // ═══════════════════════════════════════════════════════════════════

    function test_getApprovals_returnsZeroForUnapprovedHash() public view {
        bytes32 hash = _sampleHash();
        assertEq(eraMultisig.getApprovals(hash), 0);
    }

    function test_getApprovals_countsOnlyCurrentMembers() public {
        bytes32 hash = _sampleHash();

        _approve(pool1, hash);
        _approve(pool2, hash);

        assertEq(eraMultisig.getApprovals(hash), 2);

        _changeMembers(new bytes32[](0), _roots(root1));

        // Only member2's approval counts now
        assertEq(eraMultisig.getApprovals(hash), 1);
    }

    function test_getApprovals_readdedMemberCountsAgain() public {
        bytes32 hash = _sampleHash();

        _approve(pool1, hash);

        assertEq(eraMultisig.getApprovals(hash), 1);

        _changeMembers(new bytes32[](0), _roots(root1));

        assertEq(eraMultisig.getApprovals(hash), 0);

        // Re-add root1 — its old approval should count again
        _changeMembers(_roots(root1), new bytes32[](0));

        assertEq(eraMultisig.getApprovals(hash), 1);
    }

    function test_getApprovals_removingAllMembersZeroesCount() public {
        bytes32 hash = _sampleHash();

        _approve(pool1, hash);
        _approve(pool2, hash);
        _approve(pool3, hash);

        assertEq(eraMultisig.getApprovals(hash), 3);

        _changeMembers(new bytes32[](0), _roots(root1, root2, root3));

        assertEq(eraMultisig.getApprovals(hash), 0);
    }

    function test_getApprovals_rotatedMemberCountsOnce() public {
        // member1 approves, then rotates to a new pool. Its old approval stops counting and its new pool approves
        // again, so member1 still counts once.
        bytes32 hash = _sampleHash();
        _approve(pool1, hash);
        KeyPool storage newPool1 = pool3;
        _changeMembers(new bytes32[](0), _roots(root3));
        bytes32 newRoot1 = _buildPool(newPool1, "member1-rotated");

        _changeMembers(_roots(newRoot1), _roots(root1));
        assertEq(eraMultisig.getApprovals(hash), 0);

        _approve(newPool1, hash);
        assertEq(eraMultisig.getApprovals(hash), 1);
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      EXECUTE BATCHES
    // ═══════════════════════════════════════════════════════════════════

    function test_executeBatches_succeedsWhenThresholdMet() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();
        bytes32 hash = eraMultisig.calculateHash(chainAddress, from, to, data);

        _approve(pool1, hash);
        _approve(pool2, hash);

        vm.expectCall(
            address(validatorTimelock),
            abi.encodeCall(IExecutor.executeBatchesSharedBridge, (chainAddress, from, to, data))
        );
        vm.prank(executor);
        eraMultisig.executeBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_executeBatches_revertsWhenBelowThreshold() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();
        bytes32 hash = eraMultisig.calculateHash(chainAddress, from, to, data);

        // Only 1 approval, threshold is 2
        _approve(pool1, hash);

        vm.prank(executor);
        vm.expectRevert(NotEnoughSignatures.selector);
        eraMultisig.executeBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_executeBatches_revertsWithZeroApprovalsAndNonZeroThreshold() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();

        vm.prank(executor);
        vm.expectRevert(NotEnoughSignatures.selector);
        eraMultisig.executeBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_executeBatches_succeedsWithThresholdZero() public {
        // Threshold 0 means no approvals needed
        vm.prank(owner);
        eraMultisig.changeThreshold(0);

        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();

        vm.prank(executor);
        eraMultisig.executeBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_executeBatches_failsAfterMemberRemovalDropsBelowThreshold() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();
        bytes32 hash = eraMultisig.calculateHash(chainAddress, from, to, data);

        // Both member1 and member2 approve (meets threshold of 2)
        _approve(pool1, hash);
        _approve(pool2, hash);

        // Remove member1 — drops valid approvals to 1
        _changeMembers(new bytes32[](0), _roots(root1));

        vm.prank(executor);
        vm.expectRevert(NotEnoughSignatures.selector);
        eraMultisig.executeBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_executeBatches_succeedsAfterReaddingMember() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();
        bytes32 hash = eraMultisig.calculateHash(chainAddress, from, to, data);

        _approve(pool1, hash);
        _approve(pool2, hash);

        // Remove member1, then re-add it — restores to 2 valid approvals
        _changeMembers(new bytes32[](0), _roots(root1));
        _changeMembers(_roots(root1), new bytes32[](0));

        vm.prank(executor);
        eraMultisig.executeBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_executeBatches_revertsIfNotExecutorRole() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();

        vm.prank(nonMember);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chainAddress, executorRole, nonMember));
        eraMultisig.executeBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_executeBatches_thresholdHigherThanMemberCount() public {
        // Set threshold to 5 but only 3 members exist — impossible to execute
        vm.prank(owner);
        eraMultisig.changeThreshold(5);

        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();
        bytes32 hash = eraMultisig.calculateHash(chainAddress, from, to, data);

        _approve(pool1, hash);
        _approve(pool2, hash);
        _approve(pool3, hash);

        vm.prank(executor);
        vm.expectRevert(NotEnoughSignatures.selector);
        eraMultisig.executeBatchesSharedBridge(chainAddress, from, to, data);
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      PRECOMMIT / COMMIT / PROVE / REVERT FORWARDING
    // ═══════════════════════════════════════════════════════════════════

    function test_precommit_forwardsWithoutApprovalCheck() public {
        vm.prank(executor);
        eraMultisig.precommitSharedBridge(chainAddress, 1, hex"aa");
    }

    function test_precommit_revertsIfNotPrecommitterRole() public {
        vm.prank(nonMember);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chainAddress, precommitterRole, nonMember));
        eraMultisig.precommitSharedBridge(chainAddress, 1, hex"aa");
    }

    function test_commitBatches_forwardsWithoutApprovalCheck() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();

        vm.prank(executor);
        eraMultisig.commitBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_commitBatches_revertsIfNotCommitterRole() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();

        vm.prank(nonMember);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chainAddress, committerRole, nonMember));
        eraMultisig.commitBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_proveBatches_forwardsWithoutApprovalCheck() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();

        vm.prank(executor);
        eraMultisig.proveBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_proveBatches_revertsIfNotProverRole() public {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();

        vm.prank(nonMember);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chainAddress, proverRole, nonMember));
        eraMultisig.proveBatchesSharedBridge(chainAddress, from, to, data);
    }

    function test_revertBatches_forwardsWithoutApprovalCheck() public {
        vm.prank(executor);
        eraMultisig.revertBatchesSharedBridge(chainAddress, 5);
    }

    function test_revertBatches_revertsIfNotReverterRole() public {
        vm.prank(nonMember);
        vm.expectRevert(abi.encodeWithSelector(RoleAccessDenied.selector, chainAddress, reverterRole, nonMember));
        eraMultisig.revertBatchesSharedBridge(chainAddress, 5);
    }

    // ═══════════════════════════════════════════════════════════════════
    //                      CALCULATE HASH (EIP-712)
    // ═══════════════════════════════════════════════════════════════════

    function test_calculateHash_deterministic() public view {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();
        bytes32 hash1 = eraMultisig.calculateHash(chainAddress, from, to, data);
        bytes32 hash2 = eraMultisig.calculateHash(chainAddress, from, to, data);
        assertEq(hash1, hash2);
    }

    function test_calculateHash_differentParamsProduceDifferentHashes() public {
        address otherChain = makeAddr("otherChain");
        bytes32 hash1 = eraMultisig.calculateHash(chainAddress, 1, 10, hex"aa");
        bytes32 hash2 = eraMultisig.calculateHash(chainAddress, 1, 11, hex"aa");
        bytes32 hash3 = eraMultisig.calculateHash(chainAddress, 2, 10, hex"aa");
        bytes32 hash4 = eraMultisig.calculateHash(chainAddress, 1, 10, hex"bb");
        bytes32 hash5 = eraMultisig.calculateHash(otherChain, 1, 10, hex"aa");

        assertTrue(hash1 != hash2);
        assertTrue(hash1 != hash3);
        assertTrue(hash1 != hash4);
        assertTrue(hash1 != hash5);
    }

    function test_calculateHash_nonZero() public view {
        (uint256 from, uint256 to, bytes memory data) = _sampleBatchData();
        bytes32 hash = eraMultisig.calculateHash(chainAddress, from, to, data);
        assertTrue(hash != bytes32(0));
    }

    /*//////////////////////////////////////////////////////////////
                    EXECUTION DELAY READ-THROUGH
    //////////////////////////////////////////////////////////////*/

    /// @dev The downstream timelock is a real contract here, so the read-through path is really exercised.

    function test_executionDelay_readsThroughToValidatorTimelock() public {
        vm.prank(owner);
        validatorTimelock.setExecutionDelay(1 hours);

        assertEq(validatorTimelock.executionDelay(), 1 hours);
        assertEq(eraMultisig.executionDelay(), 1 hours);
    }

    function test_chainExecutionDelay_readsThroughToValidatorTimelock() public {
        vm.prank(owner);
        validatorTimelock.setChainExecutionDelay(chainAddress, 2 days);

        assertEq(validatorTimelock.chainExecutionDelay(chainAddress), 2 days);
        assertEq(eraMultisig.chainExecutionDelay(chainAddress), 2 days);
        // A chain that never set its own delay reads through as zero as well.
        assertEq(eraMultisig.chainExecutionDelay(makeAddr("otherChain")), 0);
    }

    /// @dev The read-through must preserve the downstream `max(ecosystem, chain)` semantics.
    function test_getExecutionDelay_readsThroughToValidatorTimelock() public {
        vm.startPrank(owner);
        validatorTimelock.setExecutionDelay(1 hours);
        validatorTimelock.setChainExecutionDelay(chainAddress, 3 hours);
        vm.stopPrank();

        assertEq(eraMultisig.getExecutionDelay(chainAddress), 3 hours);

        // Raising the ecosystem-wide floor above the chain's own value must be reflected too.
        vm.prank(owner);
        validatorTimelock.setExecutionDelay(5 hours);
        assertEq(eraMultisig.getExecutionDelay(chainAddress), 5 hours);
    }

    /// @dev The setters are disabled so a caller cannot get a successful tx that changes nothing.
    function test_RevertWhen_setExecutionDelay() public {
        vm.expectRevert(ExecutionDelayNotConfigurable.selector);
        vm.prank(owner);
        eraMultisig.setExecutionDelay(1 hours);
    }

    function test_RevertWhen_increaseChainExecutionDelay() public {
        // `owner` is the chain admin, i.e. the party that would otherwise be authorised.
        vm.expectRevert(ExecutionDelayNotConfigurable.selector);
        vm.prank(owner);
        eraMultisig.increaseChainExecutionDelay(chainAddress, 1 hours);
    }

    function test_RevertWhen_setChainExecutionDelay() public {
        vm.expectRevert(ExecutionDelayNotConfigurable.selector);
        vm.prank(owner);
        eraMultisig.setChainExecutionDelay(chainAddress, 1 hours);
    }

    /// @dev The revert is caller-independent: no access-control error, the function is just unavailable.
    function test_RevertWhen_setExecutionDelayNonOwner() public {
        vm.expectRevert(ExecutionDelayNotConfigurable.selector);
        vm.prank(nonMember);
        eraMultisig.setExecutionDelay(1 hours);
    }

    /// @dev Configuring the downstream timelock still works and is reflected here.
    function test_setExecutionDelayOnDownstreamTimelockIsReflected() public {
        vm.prank(owner);
        validatorTimelock.setExecutionDelay(90 minutes);

        assertEq(eraMultisig.executionDelay(), 90 minutes);
        assertEq(eraMultisig.getExecutionDelay(chainAddress), 90 minutes);
    }
}
