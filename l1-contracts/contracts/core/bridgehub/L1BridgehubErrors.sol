// SPDX-License-Identifier: MIT

pragma solidity ^0.8.21;

// 0x587df426
error AlreadyCurrentSL(uint256 blockChainId);
// 0xd506f12c
error BaseTokenOriginChainIdNotRegistered();
// 0x178de541
error BaseTokenOriginTokenNotRegistered();
// 0xa695b1ef
error BatchZeroNotAllowed();
// 0xbe263463
error ChainBatchRootAlreadyExists(uint256 chainId, uint256 batchNumber);
// 0x655c373c
error ChainBatchRootZero();
// 0x65e8a019
error ChainExists();
// 0xc21d238a
error ChainHasNoBatchesInMessageRoot(uint256 chainId);
// 0xf8d5f418
error ChainNotReadyForMigration(uint256 chainId);
// 0x032a5061
error DAValidatorPairNotAllowed(uint256 chainId);
// 0x68d91b49
error DepthMoreThanOneForRecursiveMerkleProof();
// 0x48857c1d
error IncorrectChainAssetId(bytes32 assetId, bytes32 assetIdFromChainId);
// 0xf5e39c1f
error IncorrectSender(address prevMsgSender, address chainAdmin);
// 0xd107dab8
error InteropAlreadyEnabled(uint256 chainId);
// 0xbe1fa8e0
error InteropCannotBeDisabled(uint256 chainId);
// 0x13b3ef48
error InteropNotEnabled(uint256 chainId);
// 0x927cf466
error InteropPeerAlreadyAllowed(uint256 chainId, uint256 peerChainId);
// 0x2d958c8c
error InteropPeerNotAllowed(uint256 chainId, uint256 peerChainId);
// 0x04bd744b
error InvalidInteropPeer(uint256 chainId, uint256 peerChainId);
// 0x896555dc
error InvalidSettlementLayerForBatch(uint256 chainId, uint256 batchNumber, uint256 claimedSettlementLayer);
// 0x47d42b1b
error IteratedMigrationsNotSupported();
// 0xc3bd3c65
error LocallyNoChainsAtGenesis();
// 0x913183d8
error MessageRootNotRegistered();
// 0x81c5808d
error MigrationIntervalNotSet();
// 0x4010a88d
error MigrationNotToL1();
// 0xde1362a2
error MigrationNumberMismatch(uint256 _expected, uint256 _actual);
// 0x7f4316f3
error NoEthAllowed();
// 0x366c42f8
error NonConsecutiveBatchNumber(uint256 chainId, uint256 batchNumber);
// 0x8beee3a3
error NotChainAssetHandler(address sender, address chainAssetHandler);
// 0x88d9dae3
error NotCurrentSettlementLayer(uint256 currentSettlementLayer, uint256 newSettlementLayer);
// 0x23295f0e
error NotOwner(address sender, address owner);
// 0x693cd3dc
error NotOwnerViaRouter(address msgSender, address originalCaller);
// 0xb35a7373
error NotSystemContext(address _sender);
// 0x527b87c7
error OnlyBridgehub(address msgSender, address bridgehub);
// 0x2d396674
error OnlyBridgehubOrChainAssetHandler(address sender, address bridgehub, address chainAssetHandler);
// 0x73fe6c1b
error OnlyChain(address msgSender, address zkChainAddress);
// 0x3e088470
error OnlyChainAssetHandler(address sender, address chainAssetHandler);
// 0xec76af13
error OnlyGateway();
// 0x8d14ca84
error OnlyL1();
// 0x38defdb9
error ProtocolVersionTooLowForInterop(uint256 chainId, uint32 minorVersion);
// 0xb78dbaa7
error SecondBridgeAddressTooLow(address secondBridgeAddress, address minSecondBridgeAddress);
// 0x6ad2fba2
error SecondProofSystemNotRequired(uint256 chainId);
// 0xefb272e2
error SettlementLayerMustNotBeL1();
// 0x36917565
error SLHasDifferentCTM();
// 0x90c7cbf1
error SLNotWhitelisted();
// 0x5b4c775b
error UnknownChainFeature(bytes32 feature);
// 0x92626457
error WrongCounterPart(address addressOnCounterPart, address l2BridgehubAddress);
// 0x7b968d06
error ZKChainNotRegistered();
