//! The `GovernanceUpgradeTimer` one governance stage starts (`startTimer()`) and a later stage
//! checks (`checkDeadline()`, which reverts until `INITIAL_DELAY()` seconds after the start).

use alloy::primitives::Address;
use alloy::sol;
use alloy::sol_types::SolCall;
use anyhow::Context;

use super::RunbookTx;
use crate::common::calldata::{wrapped, WrapperKind};
use crate::common::ethereum::get_provider;

sol! {
    #[sol(rpc)]
    interface IGovernanceUpgradeTimer {
        function startTimer() external;
        function checkDeadline() external view;
        function INITIAL_DELAY() external view returns (uint256);
    }
}

/// The timers whose deadline `tx` checks.
pub(super) fn deadline_checks(tx: &RunbookTx) -> Vec<Address> {
    timers_called(tx, IGovernanceUpgradeTimer::checkDeadlineCall::SELECTOR)
}

/// The timers `tx` starts.
pub(super) fn timer_starts(tx: &RunbookTx) -> Vec<Address> {
    timers_called(tx, IGovernanceUpgradeTimer::startTimerCall::SELECTOR)
}

/// The targets `tx` calls `selector` on when it runs: itself, or the calls of a wrapper that runs
/// them (a Governance `scheduleTransparent` only schedules its calls).
fn timers_called(tx: &RunbookTx, selector: [u8; 4]) -> Vec<Address> {
    let calls = match wrapped(&tx.data) {
        Some(wrapper) if wrapper.kind == WrapperKind::Schedule => Vec::new(),
        Some(wrapper) => wrapper
            .calls
            .into_iter()
            .map(|call| (call.target, call.data))
            .collect(),
        None => vec![(tx.to, tx.data.to_vec())],
    };
    let mut timers = Vec::new();
    for (target, data) in calls {
        if data.starts_with(&selector) && !timers.contains(&target) {
            timers.push(target);
        }
    }
    timers
}

/// The longest `INITIAL_DELAY()` of `timers`, read at `rpc_url`.
pub(super) async fn longest_delay(rpc_url: &str, timers: &[Address]) -> anyhow::Result<u64> {
    let provider = get_provider(rpc_url)?;
    let mut longest = 0;
    for timer in timers {
        let delay = IGovernanceUpgradeTimer::new(*timer, &provider)
            .INITIAL_DELAY()
            .call()
            .await
            .with_context(|| format!("INITIAL_DELAY() of the upgrade timer {timer:#x}"))?;
        let delay = u64::try_from(delay)
            .with_context(|| format!("INITIAL_DELAY() of the upgrade timer {timer:#x}"))?;
        longest = longest.max(delay);
    }
    Ok(longest)
}
