// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import {AdminFunctions} from "../AdminFunctions.s.sol";
import {IChainAdminOwnable} from "contracts/governance/IChainAdminOwnable.sol";
import {IFinalizeChainInit} from "contracts/script-interfaces/IFinalizeChainInit.sol";

contract FinalizeChainInit is AdminFunctions, IFinalizeChainInit {
    function finalizeChainInit(FinalizeChainInitParams calldata _params) external {
        IChainAdminOwnable chainAdmin = IChainAdminOwnable(_params.chainAdmin);

        chainAdminAcceptAdmin(chainAdmin, _params.diamondProxy);

        if (_params.shouldUnpauseDeposits) {
            unpauseDeposits(_params.bridgehub, _params.chainId, true);
        }

        if (_params.tokenMultiplierSetter != address(0)) {
            chainSetTokenMultiplierSetter(_params.chainAdmin, _params.tokenMultiplierSetter);
        }

        if (_params.shouldSetDaValidatorPair) {
            setDAValidatorPair({
                _bridgehub: _params.bridgehub,
                _chainId: _params.chainId,
                _l1DaValidator: _params.l1DaValidator,
                _l2DaCommitmentScheme: _params.l2DaCommitmentScheme,
                _shouldSend: true
            });
        }

        // Before the permanent-rollup step below: that one requires `FULL_PUBDATA` and, once taken, locks
        // the pubdata content for good.
        if (_params.shouldSetPubdataContent) {
            setPubdataContent({
                _bridgehub: _params.bridgehub,
                _chainId: _params.chainId,
                _pubdataContent: _params.pubdataContent,
                _shouldSend: true
            });
        }

        if (_params.shouldMakePermanentRollup) {
            makePermanentRollup(chainAdmin, _params.diamondProxy);
        }
    }
}
