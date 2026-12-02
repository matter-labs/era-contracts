// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

// 0xd4867f0d
error ChainFeatureGateMisconfigured(address chainFeatureGate);
// 0xc0a76f8e
error ChainFeatureIsOneWay(bytes32 feature);
// 0x99be92a3
error ChainFeatureNotEnabled(bytes32 feature);
// 0x5b4c775b
error UnknownChainFeature(bytes32 feature);
