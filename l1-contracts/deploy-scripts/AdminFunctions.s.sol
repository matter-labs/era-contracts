// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import {Script, console2 as console} from "forge-std/Script.sol";

import {
    IAdminFunctions,
    OwnerWrap,
    OWNER_KIND_NONE,
    OWNER_KIND_LEGACY_GOVERNANCE,
    OWNER_KIND_OZ_CHAIN_ADMIN
} from "contracts/script-interfaces/IAdminFunctions.sol";
import {Ownable2Step} from "@openzeppelin/contracts-v4/access/Ownable2Step.sol";
import {IZKChain} from "contracts/state-transition/chain-interfaces/IZKChain.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IMigrator} from "contracts/state-transition/chain-interfaces/IMigrator.sol";
import {ChainAdmin} from "contracts/governance/ChainAdmin.sol";
import {AccessControlRestriction} from "contracts/governance/AccessControlRestriction.sol";
import {IChainAdminOwnable} from "contracts/governance/IChainAdminOwnable.sol";
import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {Call} from "contracts/governance/Common.sol";
import {ChainInfoFromBridgehub, Utils} from "./utils/Utils.sol";

import {stdToml} from "forge-std/StdToml.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";
import {GetDiamondCutData} from "./utils/GetDiamondCutData.sol";
import {ValidatorTimelock} from "contracts/state-transition/validators/ValidatorTimelock.sol";
import {L2WrappedBaseTokenStore} from "contracts/bridge/L2WrappedBaseTokenStore.sol";
import {PubdataPricingMode} from "contracts/state-transition/chain-deps/ZKChainStorage.sol";

import {GatewayTransactionFilterer} from "contracts/transactionFilterer/GatewayTransactionFilterer.sol";
import {ServerNotifier} from "contracts/governance/ServerNotifier.sol";
import {L1Bridgehub} from "contracts/core/bridgehub/L1Bridgehub.sol";
import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";
import {BridgehubBurnCTMAssetData} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {AddressAliasHelper} from "contracts/vendor/AddressAliasHelper.sol";
import {NEW_ENCODING_VERSION} from "contracts/bridge/asset-router/IAssetRouterBase.sol";
import {L2DACommitmentScheme, ProofSystem, PubdataContent} from "contracts/common/Config.sol";
import {IL1AssetRouter} from "contracts/bridge/asset-router/IL1AssetRouter.sol";
import {UpgradeChainCall} from "./utils/UpgradeChainCall.sol";
import {CTMUpgradeExecutor} from "contracts/upgrades/registry/executors/CTMUpgradeExecutor.sol";
import {CoreUpgradeExecutor} from "contracts/upgrades/registry/executors/CoreUpgradeExecutor.sol";
import {IL1Nullifier} from "contracts/bridge/interfaces/IL1Nullifier.sol";

bytes32 constant SET_TOKEN_MULTIPLIER_SETTER_ROLE = keccak256("SET_TOKEN_MULTIPLIER_SETTER_ROLE");

/// @notice Minimal interface for OZ single-step Ownable contracts (e.g. ProxyAdmin).
///         Avoids calling `pendingOwner()` (Ownable2Step-only) on plain Ownable.
interface IOwnableSingleStep {
    function owner() external view returns (address);
    function transferOwnership(address _newOwner) external;
}

/// Subset of the legacy ZKsync `Governance.sol` (TimelockController-style)
/// surface we need for wrapping. `executeInstant` is `onlySecurityCouncil`,
/// `scheduleTransparent` is `onlyOwner`. The `Operation` struct is
/// `(Call[], bytes32 predecessor, bytes32 salt)`.
interface ILegacyGovernance {
    struct LegacyOperation {
        Call[] calls;
        bytes32 predecessor;
        bytes32 salt;
    }
    function scheduleTransparent(LegacyOperation calldata op, uint256 delay) external;
    function executeInstant(LegacyOperation calldata op) external payable;
    /// `execute` is `onlyOwnerOrSecurityCouncil` and only requires the op to be
    /// ready (scheduled + delay elapsed). With `delay = 0` it is ready in the
    /// same block, so the EOA owner can `scheduleTransparent(op, 0)` then
    /// `execute(op)` without needing the security council (whose address is 0x0
    /// on the mainnet Atlas Governance).
    function execute(LegacyOperation calldata op) external payable;
    function securityCouncil() external view returns (address);
}

/// Subset of the legacy OZ `ChainAdmin` (Ownable variant) surface we need.
interface IChainAdminMulticall {
    function multicall(Call[] calldata calls, bool requireSuccess) external payable;
}

contract AdminFunctions is Script, IAdminFunctions {
    using stdToml for string;

    function governanceAcceptOwner(address _governor, address _target) public {
        Ownable2Step adminContract = Ownable2Step(_target);
        Utils.executeUpgrade({
            _governor: _governor,
            _salt: Utils.currentLegacyGovSalt(),
            _target: _target,
            _data: abi.encodeCall(adminContract.acceptOwnership, ()),
            _value: 0,
            _delay: 0
        });
    }

    /// Walk every Bridgehub-discoverable ecosystem ownable (bridgehub itself,
    /// asset router, l1 nullifier, ctm deployer, chain asset handler, and the
    /// ecosystem's upgrade executor — the core executor holding the ecosystem
    /// ProxyAdmin) and accept the pending ownership transfer
    /// where one is targeted at `_governor`. Idempotent — running against an
    /// already-correct ecosystem is a no-op.
    function governanceAcceptOwnerAggregated(address _governor, address _bridgehub) public {
        address assetRouter = address(IL1Bridgehub(_bridgehub).assetRouter());
        address chainAssetHandler = address(IL1Bridgehub(_bridgehub).chainAssetHandler());
        address ctmDeploymentTracker = address(IL1Bridgehub(_bridgehub).l1CtmDeployer());
        address chainRegistrationSender = IL1Bridgehub(_bridgehub).chainRegistrationSender();

        IL1AssetRouter assetRouterContract = IL1AssetRouter(assetRouter);
        address l1Nullifier = address(assetRouterContract.L1_NULLIFIER());
        address l1NativeTokenVault = address(assetRouterContract.nativeTokenVault());
        address l1InteropHandler = IL1Nullifier(l1Nullifier).l1InteropHandler();

        if (Ownable2Step(_bridgehub).pendingOwner() == _governor) {
            governanceAcceptOwner(_governor, _bridgehub);
        }
        if (Ownable2Step(assetRouter).pendingOwner() == _governor) {
            governanceAcceptOwner(_governor, assetRouter);
        }
        if (Ownable2Step(l1Nullifier).pendingOwner() == _governor) {
            governanceAcceptOwner(_governor, l1Nullifier);
        }
        if (Ownable2Step(l1NativeTokenVault).pendingOwner() == _governor) {
            governanceAcceptOwner(_governor, l1NativeTokenVault);
        }
        if (Ownable2Step(l1InteropHandler).pendingOwner() == _governor) {
            governanceAcceptOwner(_governor, l1InteropHandler);
        }
        if (Ownable2Step(ctmDeploymentTracker).pendingOwner() == _governor) {
            governanceAcceptOwner(_governor, ctmDeploymentTracker);
        }
        if (Ownable2Step(chainAssetHandler).pendingOwner() == _governor) {
            governanceAcceptOwner(_governor, chainAssetHandler);
        }
        if (Ownable2Step(chainRegistrationSender).pendingOwner() == _governor) {
            governanceAcceptOwner(_governor, chainRegistrationSender);
        }
        // A fresh ecosystem's ProxyAdmin is held by its core executor; a pre-registry one's by governance.
        address proxyAdmin = address(uint160(uint256(vm.load(_bridgehub, Utils.ADMIN_SLOT))));
        address paOwner = IOwnableSingleStep(proxyAdmin).owner();
        if (paOwner != _governor && paOwner.code.length != 0) {
            CoreUpgradeExecutor coreExecutor = CoreUpgradeExecutor(payable(paOwner));
            require(
                address(coreExecutor.PROXY_ADMIN()) == proxyAdmin,
                "ecosystem ProxyAdmin owner is not the executor bound to it"
            );
            if (coreExecutor.pendingOwner() == _governor) {
                governanceAcceptOwner(_governor, address(coreExecutor));
            }
        }
    }

    /// Unlike `governanceAcceptOwner`, this does NOT route through a Governance
    /// scheduleTransparent/execute wrapper, so it works against governance
    /// addresses that are not Ownable Governance.sol contracts (e.g.
    /// ProtocolUpgradeHandler on stage/mainnet). Caller is expected to
    /// broadcast as `_governor` (forge `--sender` + `--unlocked` / anvil
    /// impersonation, or governor as a real signer).
    function governanceAcceptOwnerConditional(address _governor, address _target) public {
        if (Ownable2Step(_target).pendingOwner() != _governor) {
            return;
        }
        vm.startBroadcast();
        Ownable2Step(_target).acceptOwnership();
        vm.stopBroadcast();
    }

    /// Broadcasts as the script's `--sender` (which must be the current
    /// owner). No-op when ownership is already at or pending to `_newOwner`.
    function transferOwnerConditional(address _target, address _newOwner) public {
        Ownable2Step ownable = Ownable2Step(_target);
        if (ownable.owner() == _newOwner || ownable.pendingOwner() == _newOwner) {
            return;
        }
        vm.startBroadcast();
        ownable.transferOwnership(_newOwner);
        vm.stopBroadcast();
    }

    /// Single-step Ownable transfer (e.g. OZ ProxyAdmin) — `transferOwnership`
    /// immediately changes the owner with no acceptOwnership step. No-op when
    /// ownership is already at `_newOwner`. Broadcasts as `--sender`, which
    /// must be the current owner.
    function transferOwnerSingleConditional(address _target, address _newOwner) public {
        IOwnableSingleStep ownable = IOwnableSingleStep(_target);
        if (ownable.owner() == _newOwner) {
            return;
        }
        vm.startBroadcast();
        ownable.transferOwnership(_newOwner);
        vm.stopBroadcast();
    }

    /// Fund `_addr` with 100 ETH on the current anvil fork via `anvil_setBalance`.
    /// `vm.deal` only affects forge's in-memory simulation context, so under
    /// `forge script --broadcast` the impersonated sender would still have 0 ETH
    /// on chain and gas estimation would fail. `vm.rpc` propagates to the fork.
    function _anvilFund(address _addr) private {
        // solhint-disable-next-line quotes
        string memory params = string.concat('["', vm.toString(_addr), '","0x56BC75E2D63100000"]');
        vm.rpc("anvil_setBalance", params);
    }

    /// Walk every registered chain's CTM (deduplicated) and ensure both the
    /// CTM (Ownable2Step) and its EIP-1967 ProxyAdmin (single-step Ownable) are
    /// owned by `_governance`. Each individual transfer is conditional, so
    /// re-running this against an already-correct ecosystem is a no-op. Intended
    /// for upgrade preparation where governance must own these contracts before
    /// the governance bundle (e.g. ProxyAdmin.upgradeAndCall) executes.
    ///
    /// Requires anvil `--auto-impersonate` (or a runner that has unlocked the
    /// resolved owner addresses) — broadcasts switch sender per-step.
    ///
    /// 2-arg variant kept for callers that don't need contract-owner wrapping
    /// (i.e. every current owner is already an EOA). Delegates to the 3-arg
    /// form with an empty registry; if any current owner is a contract that
    /// isn't a no-key EOA, the helper reverts so the caller is forced to
    /// supply a registry entry.
    function ensureCtmsAndProxyAdminsOwnedByGovernance(address _bridgehub, address _governance) public {
        OwnerWrap[] memory empty = new OwnerWrap[](0);
        ensureCtmsAndProxyAdminsOwnedByGovernanceWithWraps(_bridgehub, _governance, empty);
    }

    /// `_wraps` is a registry of contract owners that must be wrapped (since
    /// they have no private key); see [`OwnerWrap`]. EOAs (current owner has
    /// no code) are broadcast directly; contract owners not present in the
    /// registry cause a hard revert so missing config surfaces immediately
    /// instead of being papered over.
    function ensureCtmsAndProxyAdminsOwnedByGovernanceWithWraps(
        address _bridgehub,
        address _governance,
        OwnerWrap[] memory _wraps
    ) public {
        uint256[] memory chainIds = IL1Bridgehub(_bridgehub).getAllZKChainChainIDs();
        address[] memory seenCtms = new address[](chainIds.length);
        uint256 seenCtmCount = 0;

        // `acceptOwnership()` on each Ownable2Step CTM whose pendingOwner is
        // `_governance` must execute as PUH on real chain — which means going
        // through PUH's governance flow, not impersonation. We collect these
        // calls here and persist them so protocol-ops folds them into the front
        // of governance_calls in the merged ecosystem.toml. Sized to
        // chainIds.length (max possible), trimmed before serialization.
        // Sized for up to two deferred accepts per CTM (the CTM proxy + its
        // ValidatorTimelock), each Ownable2Step transfer deferring its accept.
        Call[] memory acceptCalls = new Call[](chainIds.length * 2);
        uint256 acceptCount = 0;
        // From the bootstrap edge on, the CTM domain and the ecosystem ProxyAdmin are owned by the
        // bound upgrade executors, which governance owns — the governed shape, not a drift.
        bool registryDriven = false;

        for (uint256 i = 0; i < chainIds.length; i++) {
            address ctm = IL1Bridgehub(_bridgehub).chainTypeManager(chainIds[i]);
            bool already = false;
            for (uint256 j = 0; j < seenCtmCount; j++) {
                if (seenCtms[j] == ctm) {
                    already = true;
                    break;
                }
            }
            if (already) continue;
            seenCtms[seenCtmCount++] = ctm;

            Ownable2Step ctmOwnable = Ownable2Step(ctm);
            address ctmOwner = ctmOwnable.owner();
            if (_isUnderBoundCTMExecutor(ctm, ctmOwner, _governance)) {
                registryDriven = true;
                continue;
            }
            if (ctmOwner != _governance && ctmOwnable.pendingOwner() != _governance) {
                _issueAsOwner(ctmOwner, ctm, abi.encodeCall(Ownable2Step.transferOwnership, (_governance)), _wraps);
            }
            if (ctmOwnable.pendingOwner() == _governance) {
                acceptCalls[acceptCount++] = Call({
                    target: ctm,
                    value: 0,
                    data: abi.encodeCall(Ownable2Step.acceptOwnership, ())
                });
            }

            // Transfer the CTM's ValidatorTimelock to governance too. Extracted
            // to a helper (and scoped) to keep this function under the EVM
            // stack-depth limit. The helper returns the VT address when a
            // stage-0 acceptOwnership() is pending, else address(0).
            {
                address vtToAccept = _ensureValidatorTimelockOwnedByGovernance(ctm, _governance, _wraps);
                if (vtToAccept != address(0)) {
                    acceptCalls[acceptCount++] = Call({
                        target: vtToAccept,
                        value: 0,
                        data: abi.encodeCall(Ownable2Step.acceptOwnership, ())
                    });
                }
            }

            _ensureProxyAdminOwnedByGovernance(ctm, _governance, _wraps);
        }

        _savePreGovernanceAcceptOwnershipCalls(acceptCalls, acceptCount);

        // Bridgehub-discoverable ecosystem proxies. Mirrors the contracts visited
        // by `governanceAcceptOwnerAggregated`, since the same ProxyAdmins gate
        // their `upgradeAndCall` invocations during the governance bundle.
        address assetRouter = address(IL1Bridgehub(_bridgehub).assetRouter());
        address chainAssetHandler = address(IL1Bridgehub(_bridgehub).chainAssetHandler());
        address ctmDeploymentTracker = address(IL1Bridgehub(_bridgehub).l1CtmDeployer());
        address l1Nullifier = address(IL1AssetRouter(assetRouter).L1_NULLIFIER());

        if (registryDriven && _isUnderBoundEcosystemExecutor(_bridgehub, _governance)) {
            return;
        }
        _ensureProxyAdminOwnedByGovernance(_bridgehub, _governance, _wraps);
        _ensureProxyAdminOwnedByGovernance(assetRouter, _governance, _wraps);
        _ensureProxyAdminOwnedByGovernance(chainAssetHandler, _governance, _wraps);
        _ensureProxyAdminOwnedByGovernance(ctmDeploymentTracker, _governance, _wraps);
        _ensureProxyAdminOwnedByGovernance(l1Nullifier, _governance, _wraps);
    }

    /// @dev Whether `_ctm` (a registry-era CTM, v35+) is owned by a `CTMUpgradeExecutor` bound to
    ///      it and owned by `_governance`: the CTM domain — the CTM and its ProxyAdmin — then lives
    ///      where the bootstrap edge put it. A registry-era CTM owned by any other contract is a
    ///      misconfiguration this fails on (the executor getters revert on a stranger).
    function _isUnderBoundCTMExecutor(
        address _ctm,
        address _ctmOwner,
        address _governance
    ) private view returns (bool) {
        if (_ctmOwner == _governance || _ctmOwner.code.length == 0) {
            return false;
        }
        if (IChainTypeManager(_ctm).protocolVersion() < UpgradeChainCall.V35_THRESHOLD) {
            return false;
        }
        CTMUpgradeExecutor executor = CTMUpgradeExecutor(payable(_ctmOwner));
        require(
            address(executor.CHAIN_TYPE_MANAGER()) == _ctm,
            "CTM owner is a contract but not the executor bound to it"
        );
        require(executor.owner() == _governance, "the CTM executor is not owned by governance");
        return true;
    }

    /// @dev Whether the ecosystem `ProxyAdmin` (read off the Bridgehub proxy) is owned by a
    ///      `CoreUpgradeExecutor` bound to it and owned by `_governance`.
    function _isUnderBoundEcosystemExecutor(address _bridgehub, address _governance) private view returns (bool) {
        address proxyAdmin = address(uint160(uint256(vm.load(_bridgehub, Utils.ADMIN_SLOT))));
        address paOwner = IOwnableSingleStep(proxyAdmin).owner();
        if (paOwner == _governance || paOwner.code.length == 0) {
            return false;
        }
        CoreUpgradeExecutor executor = CoreUpgradeExecutor(payable(paOwner));
        require(
            address(executor.PROXY_ADMIN()) == proxyAdmin,
            "ecosystem ProxyAdmin owner is not the executor bound to it"
        );
        require(executor.owner() == _governance, "the core executor is not owned by governance");
        return true;
    }

    /// Helper: read the EIP-1967 admin slot of `_proxy`, and if its single-step
    /// Ownable owner isn't already `_governance`, transfer ownership to it.
    function _ensureProxyAdminOwnedByGovernance(
        address _proxy,
        address _governance,
        OwnerWrap[] memory _wraps
    ) private {
        address proxyAdmin = address(uint160(uint256(vm.load(_proxy, Utils.ADMIN_SLOT))));
        if (proxyAdmin == address(0)) {
            return;
        }
        address paOwner = IOwnableSingleStep(proxyAdmin).owner();
        if (paOwner == _governance) {
            return;
        }
        _issueAsOwner(paOwner, proxyAdmin, abi.encodeCall(IOwnableSingleStep.transferOwnership, (_governance)), _wraps);
    }

    /// Helper: transfer a CTM's ValidatorTimelock (reached via
    /// `validatorTimelockPostV29()`, since `validatorTimelock()` returns
    /// address(0) pre-v31) to `_governance`. The VT is Ownable2Step, so the
    /// transfer sets pendingOwner now (issued by its current owner) and the
    /// accept is deferred to stage-0 governance. Returns the VT address when an
    /// accept is pending (so the caller appends the deferred acceptOwnership),
    /// else address(0). No-op when the VT is already governance-owned.
    function _ensureValidatorTimelockOwnedByGovernance(
        address _ctm,
        address _governance,
        OwnerWrap[] memory _wraps
    ) private returns (address) {
        address vt = IChainTypeManager(_ctm).validatorTimelockPostV29();
        if (vt == address(0)) {
            return address(0);
        }
        Ownable2Step vtOwnable = Ownable2Step(vt);
        if (vtOwnable.owner() != _governance && vtOwnable.pendingOwner() != _governance) {
            _issueAsOwner(vtOwnable.owner(), vt, abi.encodeCall(Ownable2Step.transferOwnership, (_governance)), _wraps);
        }
        if (vtOwnable.pendingOwner() == _governance) {
            return vt;
        }
        return address(0);
    }

    /// Persist the trimmed `acceptOwnership()` Call list to a TOML so
    /// `protocol_ops ecosystem upgrade-prepare-all` can fold it into the front
    /// of the merged governance_calls. Always written (even when empty) so
    /// the Rust side can `vm.readFile` unconditionally.
    function _savePreGovernanceAcceptOwnershipCalls(Call[] memory _calls, uint256 _count) private {
        Call[] memory trimmed = new Call[](_count);
        for (uint256 i = 0; i < _count; i++) {
            trimmed[i] = _calls[i];
        }
        string memory toml = vm.serializeBytes("pre_governance_accept_ownerships", "calls", abi.encode(trimmed));
        string memory path = string.concat(vm.projectRoot(), "/script-out/pre-governance-accept-ownerships.toml");
        vm.writeToml(toml, path);
    }

    /// Execute zero-value calls against Ownable targets as their current
    /// owners: the CTM-admin calls of a prepare (`[ctm_admin_calls]`), today
    /// only the bootstrap's one-time ServerNotifier handover. Contract owners
    /// without an explicit registry entry are treated as ChainAdmin-style
    /// wrappers, the pre-v35 ServerNotifier ownership model.
    function executeOwnableCallsWithWraps(bytes memory _callsToExecute, OwnerWrap[] memory _wraps) public {
        Call[] memory calls = abi.decode(_callsToExecute, (Call[]));
        for (uint256 i = 0; i < calls.length; i++) {
            require(calls[i].value == 0, "ownable call value not supported");
            address currentOwner = IOwnableSingleStep(calls[i].target).owner();
            _issueAsOperationalOwner(currentOwner, calls[i].target, calls[i].data, _wraps);
        }
    }

    /// Execute a set of calls as a SINGLE `ChainAdmin.multicall`, broadcast by the
    /// ChainAdmin's EOA owner. Unlike `executeOwnableCallsWithWraps` (which routes
    /// each call by its target's `owner()`), every call here runs with
    /// `msg.sender == _chainAdmin`. This is required for calls whose executor must
    /// be the ChainAdmin as the *pending* owner (e.g. `acceptOwnership()` on a
    /// ServerNotifier / verifier whose ownership was transferred to the ChainAdmin
    /// but not yet accepted) — a plain owner-routed call would run as the stale
    /// current owner and revert. It also mirrors exactly how the transaction
    /// simulator encodes a `ctm_admin_calls` entry (one `ChainAdmin.multicall`),
    /// keeping the prepare broadcast and the sim bundle byte-identical.
    function executeChainAdminMulticall(bytes memory _callsToExecute, address _chainAdmin) public {
        Call[] memory calls = abi.decode(_callsToExecute, (Call[]));
        if (calls.length == 0) {
            return;
        }
        address chainAdminOwner = IOwnableSingleStep(_chainAdmin).owner();
        _anvilFund(chainAdminOwner);
        vm.startBroadcast(chainAdminOwner);
        IChainAdminMulticall(_chainAdmin).multicall(calls, true);
        vm.stopBroadcast();
    }

    function _issueAsOperationalOwner(
        address _currentOwner,
        address _target,
        bytes memory _data,
        OwnerWrap[] memory _wraps
    ) private {
        if (_currentOwner.code.length == 0) {
            _anvilFund(_currentOwner);
            vm.startBroadcast(_currentOwner);
            (bool ok, bytes memory ret) = _target.call(_data);
            vm.stopBroadcast();
            require(ok, _wrapDecodeRevert(ret));
            return;
        }
        uint8 kind = _ownerWrapKind(_currentOwner, _wraps);
        if (kind == OWNER_KIND_LEGACY_GOVERNANCE) {
            _wrapLegacyGovernance(_currentOwner, _target, _data);
        } else {
            _wrapOzChainAdmin(_currentOwner, _target, _data);
        }
    }

    /// Issue `_data` against `_target` on behalf of `_currentOwner`. EOAs are
    /// broadcast directly via `vm.startBroadcast`. Contract owners are looked
    /// up in `_wraps` and routed through their wrapping shape (legacy
    /// Governance.sol => `scheduleTransparent` + `executeInstant` from EOA;
    /// OZ ChainAdmin (Ownable2Step) => `multicall` from EOA). Reverts on
    /// contract owners that have no registry entry.
    function _issueAsOwner(
        address _currentOwner,
        address _target,
        bytes memory _data,
        OwnerWrap[] memory _wraps
    ) private {
        if (_currentOwner.code.length == 0) {
            _anvilFund(_currentOwner);
            vm.startBroadcast(_currentOwner);
            (bool ok, bytes memory ret) = _target.call(_data);
            vm.stopBroadcast();
            require(ok, _wrapDecodeRevert(ret));
            return;
        }
        uint8 kind = _ownerWrapKind(_currentOwner, _wraps);
        if (kind == OWNER_KIND_LEGACY_GOVERNANCE) {
            _wrapLegacyGovernance(_currentOwner, _target, _data);
        } else if (kind == OWNER_KIND_OZ_CHAIN_ADMIN) {
            _wrapOzChainAdmin(_currentOwner, _target, _data);
        } else {
            revert(
                string.concat(
                    "ownable contract owner without registry entry: ",
                    vm.toString(_currentOwner),
                    " - add it to permanent-values/<env>.toml [[ownable_proxies]]"
                )
            );
        }
    }

    function _ownerWrapKind(address _currentOwner, OwnerWrap[] memory _wraps) private pure returns (uint8 kind) {
        kind = OWNER_KIND_NONE;
        for (uint256 i = 0; i < _wraps.length; i++) {
            if (_wraps[i].ownableContract == _currentOwner) {
                return _wraps[i].kind;
            }
        }
    }

    /// Storage-backed salt counter so consecutive `scheduleTransparent` ops
    /// produced by a single script invocation get distinct hashes (the legacy
    /// Governance contract rejects duplicate operation IDs). Foundry script
    /// storage is per-invocation so this resets cleanly each run.
    uint256 private _legacyGovSaltCounter;

    function _wrapLegacyGovernance(address _gov, address _target, bytes memory _data) private {
        Call[] memory calls = new Call[](1);
        calls[0] = Call({target: _target, value: 0, data: _data});
        // Mix the per-regen `legacy_gov_salt` (Utils.currentLegacyGovSalt()) into
        // the op salt so the op id rotates with it — without this the op id is a
        // fixed counter and collides with a previously-broadcast (and possibly
        // stranded) op of the same content. The counter keeps multiple wraps in a
        // single regen distinct.
        ILegacyGovernance.LegacyOperation memory op = ILegacyGovernance.LegacyOperation({
            calls: calls,
            predecessor: bytes32(0),
            salt: keccak256(abi.encodePacked(Utils.currentLegacyGovSalt(), _legacyGovSaltCounter++))
        });
        // Normal `scheduleTransparent(op, 0)` + `execute(op)` path, both from the
        // EOA owner. `delay = 0` makes the op ready in the same block, and
        // `execute` is `onlyOwnerOrSecurityCouncil`, so we don't route through
        // `executeInstant` (which is `onlySecurityCouncil`, and the mainnet Atlas
        // Governance's `securityCouncil()` is 0x0 — that produced a `from = 0x0`
        // execute tx that only works under simulator impersonation).
        address eoaOwner = IOwnableSingleStep(_gov).owner();
        _anvilFund(eoaOwner);
        vm.startBroadcast(eoaOwner);
        ILegacyGovernance(_gov).scheduleTransparent(op, 0);
        vm.stopBroadcast();
        vm.startBroadcast(eoaOwner);
        ILegacyGovernance(_gov).execute(op);
        vm.stopBroadcast();
    }

    function _wrapOzChainAdmin(address _admin, address _target, bytes memory _data) private {
        Call[] memory calls = new Call[](1);
        calls[0] = Call({target: _target, value: 0, data: _data});
        address eoaOwner = IOwnableSingleStep(_admin).owner();
        _anvilFund(eoaOwner);
        vm.startBroadcast(eoaOwner);
        IChainAdminMulticall(_admin).multicall(calls, true);
        vm.stopBroadcast();
    }

    /// Pull a string-typed revert reason out of `_returndata`. Falls back to a
    /// generic message if the returndata isn't an Error(string).
    function _wrapDecodeRevert(bytes memory _returndata) private pure returns (string memory) {
        if (_returndata.length < 68) return "wrapped call failed (no revert reason)";
        bytes4 sig;
        assembly {
            sig := mload(add(_returndata, 32))
        }
        if (sig != 0x08c379a0) return "wrapped call failed (non-string revert)";
        bytes memory stripped = new bytes(_returndata.length - 4);
        for (uint256 i = 0; i < stripped.length; i++) {
            stripped[i] = _returndata[i + 4];
        }
        return abi.decode(stripped, (string));
    }

    function governanceAcceptAdmin(address _governor, address _target) public {
        IZKChain adminContract = IZKChain(_target);
        Utils.executeUpgrade({
            _governor: _governor,
            _salt: Utils.currentLegacyGovSalt(),
            _target: _target,
            _data: abi.encodeCall(adminContract.acceptAdmin, ()),
            _value: 0,
            _delay: 0
        });
    }

    function chainAdminAcceptAdmin(ChainAdmin _chainAdmin, address _target) public {
        IZKChain adminContract = IZKChain(_target);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({target: _target, value: 0, data: abi.encodeCall(adminContract.acceptAdmin, ())});

        vm.startBroadcast();
        _chainAdmin.multicall(calls, true);
        vm.stopBroadcast();
    }

    /// @notice Accepts an `Ownable2Step` transfer pending to `_chainAdmin`. Broadcasts as `--sender`, which must
    /// be allowed to call `_chainAdmin.multicall` (the ChainAdmin owner).
    /// @param _chainAdmin The pending owner.
    /// @param _target The `Ownable2Step` contract.
    function chainAdminAcceptOwner(ChainAdmin _chainAdmin, address _target) public {
        Call[] memory calls = new Call[](1);
        calls[0] = Call({target: _target, value: 0, data: abi.encodeCall(Ownable2Step.acceptOwnership, ())});

        vm.startBroadcast();
        _chainAdmin.multicall(calls, true);
        vm.stopBroadcast();
    }

    function chainSetTokenMultiplierSetter(
        address _chainAdmin,
        address _accessControlRestriction,
        address _diamondProxyAddress,
        address _setter
    ) public {
        if (_accessControlRestriction == address(0)) {
            _chainSetTokenMultiplierSetterOwnable(_chainAdmin, _setter);
        } else {
            _chainSetTokenMultiplierSetterLatestChainAdmin(_accessControlRestriction, _diamondProxyAddress, _setter);
        }
    }

    function _chainSetTokenMultiplierSetterOwnable(address _chainAdmin, address _setter) internal {
        IChainAdminOwnable admin = IChainAdminOwnable(_chainAdmin);

        vm.startBroadcast();
        admin.setTokenMultiplierSetter(_setter);
        vm.stopBroadcast();
    }

    function _chainSetTokenMultiplierSetterLatestChainAdmin(
        address _accessControlRestriction,
        address _diamondProxyAddress,
        address _setter
    ) internal {
        AccessControlRestriction restriction = AccessControlRestriction(_accessControlRestriction);

        if (
            restriction.requiredRoles(_diamondProxyAddress, IAdmin.setTokenMultiplier.selector) !=
            SET_TOKEN_MULTIPLIER_SETTER_ROLE
        ) {
            vm.startBroadcast();
            restriction.setRequiredRoleForCall(
                _diamondProxyAddress,
                IAdmin.setTokenMultiplier.selector,
                SET_TOKEN_MULTIPLIER_SETTER_ROLE
            );
            vm.stopBroadcast();
        }

        if (!restriction.hasRole(SET_TOKEN_MULTIPLIER_SETTER_ROLE, _setter)) {
            vm.startBroadcast();
            restriction.grantRole(SET_TOKEN_MULTIPLIER_SETTER_ROLE, _setter);
            vm.stopBroadcast();
        }
    }

    function governanceExecuteCalls(bytes memory _callsToExecute, address _governanceAddr) public {
        Call[] memory calls = abi.decode(_callsToExecute, (Call[]));
        Utils.executeCalls(_governanceAddr, Utils.currentLegacyGovSalt(), 0, calls);
    }

    /// Fork-only governance replay: impersonate `_governanceAddr` and forward
    /// each call directly. Used when the governance contract is the
    /// `ProtocolUpgradeHandler` (no `Ownable.owner()`, no `scheduleTransparent`
    /// path that simulates without delays/signatures), so the standard
    /// `Utils.executeCalls` flow is unusable. Real-chain replay still needs
    /// the full PUH propose-execute mechanism — this helper exists strictly
    /// for `--auto-impersonate` anvil forks.
    function governanceExecuteCallsDirect(bytes memory _callsToExecute, address _governanceAddr) public {
        Call[] memory calls = abi.decode(_callsToExecute, (Call[]));
        _anvilFund(_governanceAddr);
        vm.startBroadcast(_governanceAddr);
        for (uint256 i = 0; i < calls.length; i++) {
            (bool ok, bytes memory ret) = calls[i].target.call{value: calls[i].value}(calls[i].data);
            require(ok, _wrapDecodeRevert(ret));
        }
        vm.stopBroadcast();
    }

    function ecosystemAdminExecuteCalls(bytes memory _callsToExecute, address _ecosystemAdminAddr) public {
        Call[] memory calls = abi.decode(_callsToExecute, (Call[]));
        saveAndSendAdminTx(_ecosystemAdminAddr, calls, true);
    }

    function adminEncodeMulticall(bytes memory _callsToExecute) external pure {
        Call[] memory calls = abi.decode(_callsToExecute, (Call[]));

        bytes memory result = abi.encodeCall(ChainAdmin.multicall, (calls, true));
        console.logBytes(result);
    }

    function adminExecuteUpgrade(
        bytes memory _diamondCut,
        address _adminAddr,
        address _accessControlRestriction,
        address _chainDiamondProxy
    ) public {
        uint256 oldProtocolVersion = IZKChain(_chainDiamondProxy).getProtocolVersion();

        Utils.adminExecute({
            _admin: _adminAddr,
            _accessControlRestriction: _accessControlRestriction,
            _target: _chainDiamondProxy,
            _data: UpgradeChainCall.encodeFromEncodedCut(_chainDiamondProxy, oldProtocolVersion, _diamondCut),
            _value: 0
        });
    }

    /// @notice Upgrade a chain by reading the diamond cut directly from the CTM, together with the
    ///         DA configuration the new version requires of it and, on entering v34, ZiSK disabled.
    /// @dev Reads the diamond cut from the CTM's storage to avoid TOML parsing
    ///      issues with large hex strings.
    ///
    ///      The cut and the DA calls go out as ONE `ChainAdmin.multicall`. They cannot be split:
    ///      `setPubdataContent` only exists on the facets the cut installs, and between the cut and
    ///      a later DA transaction the chain would commit the new version's batches under the old
    ///      pair — which for a no-DA validium do not prove.
    function upgradeChainFromCTM(IAdminFunctions.ChainUpgradeParams calldata _params) public {
        address _chainAddress = _params.chainAddress;
        console.log("AdminFunctions: upgrading chain", _chainAddress);

        IZKChain chain = IZKChain(_chainAddress);
        IChainTypeManager ctm = IChainTypeManager(chain.getChainTypeManager());
        console.log("AdminFunctions: using CTM", address(ctm));

        uint256 newProtocolVersion = ctm.protocolVersion();
        console.log("AdminFunctions: new protocol version", newProtocolVersion);

        uint256 currentProtocolVersion = chain.getProtocolVersion();
        console.log("AdminFunctions: current chain protocol version", currentProtocolVersion);

        require(
            newProtocolVersion > currentProtocolVersion,
            "AdminFunctions: new protocol version must be greater than current"
        );

        // Pick the call the chain's CURRENT generation exposes FIRST, and only reconstruct a cut
        // for the legacy edge that is handed one. A v35+ chain reads the cut from its own CTM, and
        // a registry-driven edge leaves nothing to reconstruct from (`upgradeCutDataBlock` is
        // deprecated and zero), so fetching one first would revert on the supported path.
        bytes memory callData;
        Diamond.DiamondCutData memory diamondCut;
        if (UpgradeChainCall.requiresCut(currentProtocolVersion)) {
            diamondCut = GetDiamondCutData.getDiamondCutData(address(ctm), currentProtocolVersion);
            callData = UpgradeChainCall.encode(_chainAddress, currentProtocolVersion, diamondCut);
        } else {
            callData = UpgradeChainCall.encodeWithoutCut(_chainAddress, currentProtocolVersion);
        }

        bool shouldDisableZisk = _shouldDisableZisk(chain, diamondCut, _params.enableZisk);

        uint256 callCount = 1;
        if (_params.shouldSetDaValidatorPair) {
            ++callCount;
        }
        if (_params.shouldSetPubdataContent) {
            ++callCount;
        }
        if (shouldDisableZisk) {
            ++callCount;
        }
        if (_params.enableL1TxFiltering) {
            require(
                _hasSelectorAfterCut(chain, diamondCut, IAdmin.setZKsyncOSL1TxFiltering.selector),
                "AdminFunctions: the upgrade does not install the L1 tx filtering setter"
            );
            ++callCount;
        }
        Call[] memory calls = new Call[](callCount);
        uint256 next;
        calls[next++] = Call({target: _chainAddress, value: 0, data: callData});
        // After the cut, so the pair the first batch of the new version commits with is already
        // the new one.
        if (_params.shouldSetDaValidatorPair) {
            console.log("AdminFunctions: setting DA validator pair", _params.l1DaValidator);
            calls[next++] = Call({
                target: _chainAddress,
                value: 0,
                data: abi.encodeCall(
                    IAdmin.setDAValidatorPair,
                    (_params.l1DaValidator, L2DACommitmentScheme(_params.l2DaCommitmentScheme))
                )
            });
        }
        if (_params.shouldSetPubdataContent) {
            console.log("AdminFunctions: setting pubdata content", _params.pubdataContent);
            calls[next++] = Call({
                target: _chainAddress,
                value: 0,
                data: abi.encodeCall(IAdmin.setPubdataContent, (PubdataContent(_params.pubdataContent)))
            });
        }
        // After the cut, which installs the setter; in the same transaction, so the chain never
        // settles a batch of the new version while it demands a ZiSK proof.
        if (shouldDisableZisk) {
            console.log("AdminFunctions: disabling ZiSK");
            calls[next++] = Call({
                target: _chainAddress,
                value: 0,
                data: abi.encodeCall(IAdmin.setProofSystemStatus, (ProofSystem.Zisk, false))
            });
        }
        // After the cut, which installs the setter; in the same transaction, so every batch of the new
        // version commits under the config the node produced its blocks with.
        if (_params.enableL1TxFiltering) {
            console.log("AdminFunctions: enabling L1 tx filtering");
            calls[next++] = Call({
                target: _chainAddress,
                value: 0,
                data: abi.encodeCall(IAdmin.setZKsyncOSL1TxFiltering, (true))
            });
        }

        Utils.adminExecuteCalls(_params.adminAddr, _params.accessControlRestriction, calls);

        console.log("AdminFunctions: upgrade completed successfully");
    }

    /// @notice Whether the chain upgrade disables ZiSK: only the cut that first installs
    ///         `setProofSystemStatus` does, so a later upgrade never undoes a chain's decision to enable it.
    /// @dev Keyed on the cut rather than on the CTM's version: a chain several versions behind gets the
    ///      cut stored for its own version, which can land below the one that installs the setter.
    /// @param _chain The chain being upgraded.
    /// @param _diamondCut The cut the upgrade applies.
    /// @param _enableZisk Whether the chain keeps ZiSK enabled.
    function _shouldDisableZisk(
        IZKChain _chain,
        Diamond.DiamondCutData memory _diamondCut,
        bool _enableZisk
    ) internal view returns (bool) {
        bytes4 setter = IAdmin.setProofSystemStatus.selector;
        if (_enableZisk || _chain.facetAddress(setter) != address(0)) {
            return false;
        }
        return _cutAddsSelector(_diamondCut, setter);
    }

    /// @notice Whether the chain exposes `_selector` once the cut is applied: the cut adds it, or the
    ///         chain already has it.
    /// @dev Keyed on the cut for the same reason as {_shouldDisableZisk}.
    /// @param _chain The chain being upgraded.
    /// @param _diamondCut The cut the upgrade applies.
    /// @param _selector The selector to look for.
    function _hasSelectorAfterCut(
        IZKChain _chain,
        Diamond.DiamondCutData memory _diamondCut,
        bytes4 _selector
    ) internal view returns (bool) {
        return _cutAddsSelector(_diamondCut, _selector) || _chain.facetAddress(_selector) != address(0);
    }

    /// @notice Whether the cut adds `_selector`.
    /// @param _diamondCut The cut the upgrade applies.
    /// @param _selector The selector to look for.
    function _cutAddsSelector(
        Diamond.DiamondCutData memory _diamondCut,
        bytes4 _selector
    ) internal pure returns (bool) {
        uint256 facetCutsLength = _diamondCut.facetCuts.length;
        for (uint256 i = 0; i < facetCutsLength; ++i) {
            Diamond.FacetCut memory facetCut = _diamondCut.facetCuts[i];
            if (facetCut.action != Diamond.Action.Add) {
                continue;
            }
            uint256 selectorsLength = facetCut.selectors.length;
            for (uint256 j = 0; j < selectorsLength; ++j) {
                if (facetCut.selectors[j] == _selector) {
                    return true;
                }
            }
        }
        return false;
    }

    function adminScheduleUpgrade(
        address _adminAddr,
        address _accessControlRestriction,
        address _bridgehub,
        uint256 _chainId,
        uint256 _timestamp
    ) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        Call[] memory calls = new Call[](1);
        // ServerNotifier.setUpgradeTimestamp validates upgrade cut data exists, eliminating
        // the race between timestamp and diamond-cut availability that exists on ChainAdmin alone.
        calls[0] = Call({
            target: chainInfo.serverNotifier,
            value: 0,
            data: abi.encodeCall(ServerNotifier.setUpgradeTimestamp, (_chainId, _timestamp))
        });

        Utils.adminExecuteCalls(_adminAddr, _accessControlRestriction, calls);
    }

    function makePermanentRollup(ChainAdmin _chainAdmin, address _target) public {
        IZKChain adminContract = IZKChain(_target);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({target: _target, value: 0, data: abi.encodeCall(adminContract.makePermanentRollup, ())});

        vm.startBroadcast();
        _chainAdmin.multicall(calls, true);
        vm.stopBroadcast();
    }

    function updateValidator(
        address _adminAddr,
        address _accessControlRestriction,
        address _validatorTimelock,
        uint256 _chainId,
        address _validatorAddress,
        bool _addValidator
    ) public {
        bytes memory data;
        // Selector is identical between the new and old ValidatorTimelock,
        // so this works against both shapes.
        if (_addValidator) {
            data = abi.encodeCall(ValidatorTimelock.addValidatorForChainId, (_chainId, _validatorAddress));
        } else {
            data = abi.encodeCall(ValidatorTimelock.removeValidatorForChainId, (_chainId, _validatorAddress));
        }

        Utils.adminExecute({
            _admin: _adminAddr,
            _accessControlRestriction: _accessControlRestriction,
            _target: _validatorTimelock,
            _data: data,
            _value: 0
        });
    }

    /// @notice Adds L2WrappedBaseToken of a chain to the store.
    function addL2WethToStore(
        address _storeAddress,
        ChainAdmin _ecosystemAdmin,
        uint256 _chainId,
        address _l2WBaseToken
    ) public {
        L2WrappedBaseTokenStore l2WrappedBaseTokenStore = L2WrappedBaseTokenStore(_storeAddress);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: _storeAddress,
            value: 0,
            data: abi.encodeCall(l2WrappedBaseTokenStore.initializeChain, (_chainId, _l2WBaseToken))
        });

        vm.startBroadcast();
        _ecosystemAdmin.multicall(calls, true);
        vm.stopBroadcast();
    }

    /// @notice Change pubdata pricing mode. Must be called by chain admin.
    function setPubdataPricingMode(ChainAdmin _chainAdmin, address _target, PubdataPricingMode _pricingMode) public {
        IZKChain zkChainContract = IZKChain(_target);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: _target,
            value: 0,
            data: abi.encodeCall(zkChainContract.setPubdataPricingMode, (_pricingMode))
        });

        vm.startBroadcast();
        _chainAdmin.multicall(calls, true);
        vm.stopBroadcast();
    }

    struct Output {
        address admin;
        bytes encodedData;
    }

    function grantGatewayWhitelist(
        address _bridgehub,
        uint256 _chainId,
        address[] calldata _grantees,
        bool _shouldSend
    ) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        GatewayTransactionFilterer transactionFilterer = GatewayTransactionFilterer(
            IGetters(chainInfo.diamondProxy).getTransactionFilterer()
        );
        require(address(transactionFilterer) != address(0), "Chain does not have a transaction filterer");

        uint256 countWhitelistedSenders = 0;
        for (uint256 i = 0; i < _grantees.length; i++) {
            if (!transactionFilterer.whitelistedSenders(_grantees[i])) {
                countWhitelistedSenders++;
            }
        }

        Call[] memory calls = new Call[](countWhitelistedSenders);

        uint256 j = 0;
        for (uint256 i = 0; i < _grantees.length; i++) {
            if (!transactionFilterer.whitelistedSenders(_grantees[i])) {
                calls[j] = Call({
                    target: address(transactionFilterer),
                    value: 0,
                    data: abi.encodeCall(GatewayTransactionFilterer.grantWhitelist, (_grantees[i]))
                });
                j++;
            }
        }

        saveAndSendAdminTx(chainInfo.admin, calls, _shouldSend);
    }

    /// We use explicit `_shouldSend` instead of the standard `--broadcast` to ensure stable output
    /// for the calldata
    function setTransactionFilterer(
        address _bridgehub,
        uint256 _chainId,
        address _transactionFiltererAddress,
        bool _shouldSend
    ) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: chainInfo.diamondProxy,
            value: 0,
            data: abi.encodeCall(IAdmin.setTransactionFilterer, (_transactionFiltererAddress))
        });

        saveAndSendAdminTx(chainInfo.admin, calls, _shouldSend);
    }

    function pauseDepositsBeforeInitiatingMigration(address _bridgehub, uint256 _chainId, bool _shouldSend) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: chainInfo.diamondProxy,
            value: 0,
            data: abi.encodeCall(IMigrator.pauseDepositsBeforeInitiatingMigration, ())
        });

        saveAndSendAdminTx(chainInfo.admin, calls, _shouldSend);
    }

    function unpauseDeposits(address _bridgehub, uint256 _chainId, bool _shouldSend) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: chainInfo.diamondProxy,
            value: 0,
            data: abi.encodeCall(IMigrator.unpauseDeposits, ())
        });

        saveAndSendAdminTx(chainInfo.admin, calls, _shouldSend);
    }

    function setDAValidatorPair(
        address _bridgehub,
        address _accessControlRestriction,
        uint256 _chainId,
        address _l1DaValidator,
        L2DACommitmentScheme _l2DaCommitmentScheme,
        bool _shouldSend
    ) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: chainInfo.diamondProxy,
            value: 0,
            data: abi.encodeCall(IAdmin.setDAValidatorPair, (_l1DaValidator, _l2DaCommitmentScheme))
        });

        saveAndSendAdminTx(chainInfo.admin, _accessControlRestriction, calls, _shouldSend);
    }

    /// @notice Sets the chain's pubdata content (ZKsync OS only): whether its batches commit the full
    ///         pubdata or only the mandatory L2->L1 log region. A new chain starts at `FULL_PUBDATA`, and a
    ///         permanent rollup is locked to it.
    /// @dev Rejected by the chain while committed-but-unverified batches exist, since the value is part of
    ///      the batch public input.
    function setPubdataContent(
        address _bridgehub,
        address _accessControlRestriction,
        uint256 _chainId,
        PubdataContent _pubdataContent,
        bool _shouldSend
    ) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: chainInfo.diamondProxy,
            value: 0,
            data: abi.encodeCall(IAdmin.setPubdataContent, (_pubdataContent))
        });

        saveAndSendAdminTx(chainInfo.admin, _accessControlRestriction, calls, _shouldSend);
    }

    /// @notice Raises the chain's ZKsync OS single-transaction gas limit (EIP-7825) above the Ethereum
    ///         default. A new chain runs on that default until this is called.
    /// @dev Same batch-public-input constraint as `setPubdataContent`.
    function setZKsyncOSMaxTxGasLimit(
        address _bridgehub,
        address _accessControlRestriction,
        uint256 _chainId,
        uint64 _newMaxTxGasLimit,
        bool _shouldSend
    ) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: chainInfo.diamondProxy,
            value: 0,
            data: abi.encodeCall(IAdmin.setZKsyncOSMaxTxGasLimit, (_newMaxTxGasLimit))
        });

        saveAndSendAdminTx(chainInfo.admin, _accessControlRestriction, calls, _shouldSend);
    }

    /// @inheritdoc IAdminFunctions
    function setZKsyncOSL1TxFiltering(
        address _bridgehub,
        address _accessControlRestriction,
        uint256 _chainId,
        bool _enabled,
        bool _shouldSend
    ) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: chainInfo.diamondProxy,
            value: 0,
            data: abi.encodeCall(IAdmin.setZKsyncOSL1TxFiltering, (_enabled))
        });

        saveAndSendAdminTx(chainInfo.admin, _accessControlRestriction, calls, _shouldSend);
    }

    /// @inheritdoc IAdminFunctions
    function setZKsyncOSLargeContractsEnabled(
        address _bridgehub,
        address _accessControlRestriction,
        uint256 _chainId,
        bool _enabled,
        bool _shouldSend
    ) public {
        ChainInfoFromBridgehub memory chainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _chainId);

        Call[] memory calls = new Call[](1);
        calls[0] = Call({
            target: chainInfo.diamondProxy,
            value: 0,
            data: abi.encodeCall(IAdmin.setZKsyncOSLargeContractsEnabled, (_enabled))
        });

        saveAndSendAdminTx(chainInfo.admin, _accessControlRestriction, calls, _shouldSend);
    }

    struct MigrateChainToGatewayParams {
        address bridgehub;
        uint256 l1GasPrice;
        uint256 l2ChainId;
        uint256 gatewayChainId;
        bytes gatewayDiamondCutData;
        address refundRecipient;
        bool _shouldSend;
    }

    // Using struct for input to avoid stack too deep errors
    // The outer function does not expect it as input rightaway for easier encoding in zkstack Rust.
    function _migrateChainToGatewayInner(MigrateChainToGatewayParams memory data) private {
        Call[] memory calls;

        ChainInfoFromBridgehub memory gatewayChainInfo = Utils.chainInfoFromBridgehubAndChainId(
            data.bridgehub,
            data.gatewayChainId
        );
        ChainInfoFromBridgehub memory l2ChainInfo = Utils.chainInfoFromBridgehubAndChainId(
            data.bridgehub,
            data.l2ChainId
        );

        bytes memory secondBridgeData;
        {
            bytes32 chainAssetId = L1Bridgehub(data.bridgehub).ctmAssetIdFromChainId(data.l2ChainId);

            uint256 currentSettlementLayer = L1Bridgehub(data.bridgehub).settlementLayer(data.l2ChainId);
            if (currentSettlementLayer == data.gatewayChainId) {
                console.log("Chain already using gateway as its settlement layer");
                saveOutput(Output({admin: l2ChainInfo.admin, encodedData: hex""}));
                return;
            }

            bytes memory bridgehubData = abi.encode(
                BridgehubBurnCTMAssetData({
                    chainId: data.l2ChainId,
                    ctmData: abi.encode(
                        AddressAliasHelper.applyL1ToL2Alias(l2ChainInfo.admin),
                        data.gatewayDiamondCutData
                    ),
                    chainData: abi.encode(
                        IZKChain(L1Bridgehub(data.bridgehub).getZKChain(data.l2ChainId)).getProtocolVersion()
                    )
                })
            );

            secondBridgeData = abi.encodePacked(NEW_ENCODING_VERSION, abi.encode(chainAssetId, bridgehubData));
        }

        calls = Utils.prepareAdminL1L2TwoBridgesTransaction({
            l1GasPrice: data.l1GasPrice,
            l2GasLimit: Utils.MAX_PRIORITY_TX_GAS,
            chainId: data.gatewayChainId,
            bridgehubAddress: data.bridgehub,
            l1SharedBridgeProxy: gatewayChainInfo.l1AssetRouterProxy,
            secondBridgeAddress: gatewayChainInfo.l1AssetRouterProxy,
            secondBridgeValue: 0,
            secondBridgeCalldata: secondBridgeData,
            refundRecipient: data.refundRecipient
        });

        saveAndSendAdminTx(l2ChainInfo.admin, calls, data._shouldSend);
    }

    /// @notice Requests the migration of `_l2ChainId` to the Gateway `_gatewayChainId`, with the Gateway
    /// CTM's diamond cut data supplied by the caller.
    function migrateChainToGatewayWithCutData(
        address _bridgehub,
        uint256 _l1GasPrice,
        uint256 _l2ChainId,
        uint256 _gatewayChainId,
        bytes calldata _gatewayDiamondCutData,
        address _refundRecipient,
        bool _shouldSend
    ) public {
        _migrateChainToGatewayInner(
            MigrateChainToGatewayParams({
                bridgehub: _bridgehub,
                l1GasPrice: _l1GasPrice,
                l2ChainId: _l2ChainId,
                gatewayChainId: _gatewayChainId,
                gatewayDiamondCutData: _gatewayDiamondCutData,
                refundRecipient: _refundRecipient,
                _shouldSend: _shouldSend
            })
        );
    }

    function enableValidator(
        address _bridgehub,
        uint256 _l2ChainId,
        address _validatorAddress,
        address _validatorTimelock,
        bool _shouldSend
    ) public {
        ChainInfoFromBridgehub memory l2ChainInfo = Utils.chainInfoFromBridgehubAndChainId(_bridgehub, _l2ChainId);

        bytes memory callData = abi.encodeCall(
            ValidatorTimelock.addValidatorForChainId,
            (_l2ChainId, _validatorAddress)
        );
        Call[] memory calls = new Call[](1);
        calls[0] = Call({target: _validatorTimelock, value: 0, data: callData});

        saveAndSendAdminTx(l2ChainInfo.admin, calls, _shouldSend);
    }

    struct AdminL1L2TxParams {
        address bridgehub;
        uint256 l1GasPrice;
        uint256 chainId;
        address to;
        uint256 value;
        bytes data;
        address refundRecipient;
        bool _shouldSend;
    }

    // Using struct for input to avoid stack too deep errors.
    // The outer function does not expect it as input rightaway for easier encoding in zkstack Rust.
    function _adminL1L2TxInner(AdminL1L2TxParams memory params) private {
        ChainInfoFromBridgehub memory l2ChainInfo = Utils.chainInfoFromBridgehubAndChainId(
            params.bridgehub,
            params.chainId
        );
        Call[] memory calls = Utils.prepareAdminL1L2DirectTransaction({
            gasPrice: params.l1GasPrice,
            l2Calldata: params.data,
            l2GasLimit: Utils.MAX_PRIORITY_TX_GAS,
            factoryDeps: new bytes[](0),
            dstAddress: params.to,
            l2Value: params.value,
            chainId: params.chainId,
            bridgehubAddress: params.bridgehub,
            l1SharedBridgeProxy: l2ChainInfo.l1AssetRouterProxy,
            refundRecipient: params.refundRecipient
        });

        saveAndSendAdminTx(l2ChainInfo.admin, calls, params._shouldSend);
    }

    function adminL1L2Tx(
        address _bridgehub,
        uint256 _l1GasPrice,
        uint256 _chainId,
        address _to,
        uint256 _value,
        bytes memory _data,
        address _refundRecipient,
        bool _shouldSend
    ) public {
        _adminL1L2TxInner(
            AdminL1L2TxParams({
                bridgehub: _bridgehub,
                l1GasPrice: _l1GasPrice,
                chainId: _chainId,
                to: _to,
                value: _value,
                data: _data,
                refundRecipient: _refundRecipient,
                _shouldSend: _shouldSend
            })
        );
    }

    function saveAndSendAdminTx(address _admin, Call[] memory _calls, bool _shouldSend) internal {
        saveAndSendAdminTx(_admin, address(0), _calls, _shouldSend);
    }

    function saveAndSendAdminTx(
        address _admin,
        address _accessControlRestriction,
        Call[] memory _calls,
        bool _shouldSend
    ) internal {
        bytes memory data = abi.encode(_calls);

        if (_shouldSend && _calls.length > 0) {
            Utils.adminExecuteCalls(_admin, _accessControlRestriction, _calls);
        }

        saveOutput(Output({admin: _admin, encodedData: data}));
    }

    function saveOutput(Output memory output) internal {
        vm.serializeAddress("root", "admin_address", output.admin);
        string memory toml = vm.serializeBytes("root", "encoded_data", output.encodedData);
        string memory path = string.concat(vm.projectRoot(), "/script-out/output-admin-functions.toml");
        vm.writeToml(toml, path);
    }
}
