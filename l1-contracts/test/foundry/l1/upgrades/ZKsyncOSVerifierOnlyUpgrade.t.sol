// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {ZKsyncOSVerifierOnlyUpgrade} from "deploy-scripts/upgrade/default-upgrade/ZKsyncOSVerifierOnlyUpgrade.s.sol";
import {LEGACY_GOVERNANCE_KIND, PUH_GOVERNANCE_KIND} from "deploy-scripts/utils/Utils.sol";

contract ZKsyncOSVerifierOnlyUpgradeHarness is ZKsyncOSVerifierOnlyUpgrade {
    function ownerIsGovernance(string memory _permanentValuesPath) external view returns (bool) {
        return _ownerIsGovernance(_permanentValuesPath);
    }
}

contract ZKsyncOSVerifierOnlyUpgradeTest is Test {
    ZKsyncOSVerifierOnlyUpgradeHarness script;

    function setUp() public {
        script = new ZKsyncOSVerifierOnlyUpgradeHarness();
    }

    function test_legacyKindIsAGovernanceOwner() public {
        assertTrue(script.ownerIsGovernance(_writePermanentValues("legacy", LEGACY_GOVERNANCE_KIND)));
    }

    function test_puhKindIsNotAGovernanceOwner() public {
        assertFalse(script.ownerIsGovernance(_writePermanentValues("puh", PUH_GOVERNANCE_KIND)));
    }

    function test_revertWhen_governanceKindIsUnknown() public {
        string memory path = _writePermanentValues("unknown", "Legacy");
        vm.expectRevert(bytes("vk-only: unknown governance_kind"));
        script.ownerIsGovernance(path);
    }

    /// @dev In `script-out/` (git-ignored, writable by scripts). Forge runs the tests in parallel, so each test names
    /// its own file.
    function _writePermanentValues(
        string memory _test,
        string memory _governanceKind
    ) internal returns (string memory path) {
        path = string.concat("/script-out/verifier-only-test-", _test, "-permanent-values.toml");
        vm.writeFile(
            string.concat(vm.projectRoot(), path),
            string.concat('[core_contracts]\ngovernance_kind = "', _governanceKind, '"\n')
        );
    }
}
