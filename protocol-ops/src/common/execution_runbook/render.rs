//! The Markdown page. Written in the exact layout prettier gives it (aligned tables, one blank
//! line between blocks), so `prettier --check` accepts a freshly generated file.

use std::collections::BTreeSet;

use alloy::primitives::{keccak256, Address, U256};

use super::load::network_name;
use super::{timer, Page, Runbook, RunbookTx, SourceKind};
use crate::common::calldata::{self as decode, InnerCall, WrapperKind, INLINE_CALLDATA_MAX_BYTES};
use crate::common::tx_origin;

/// Wrapped calls listed inline in a sentence; more become a numbered list.
const MAX_INLINE_CALLS: usize = 4;
/// Prettier's minimum width of a table column (the `---` of the delimiter row).
const MIN_COLUMN_WIDTH: usize = 3;

/// A run of consecutive txs from one sender: `txs[start..end]`.
struct Section {
    from: Address,
    start: usize,
    end: usize,
}

fn sections(txs: &[RunbookTx]) -> Vec<Section> {
    let mut sections: Vec<Section> = Vec::new();
    for (i, tx) in txs.iter().enumerate() {
        match sections.last_mut() {
            Some(section) if section.from == tx.from => section.end = i + 1,
            _ => sections.push(Section {
                from: tx.from,
                start: i,
                end: i + 1,
            }),
        }
    }
    sections
}

fn code(text: impl AsRef<str>) -> String {
    format!("`{}`", text.as_ref())
}

fn address(address: Address) -> String {
    code(address.to_checksum(None))
}

/// `1,234`.
fn thousands(n: usize) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, digit) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(digit);
    }
    out
}

fn is_long(tx: &RunbookTx) -> bool {
    tx.data.len() > INLINE_CALLDATA_MAX_BYTES
}

impl Runbook {
    /// `tx 3` or `txs 1 to 12`, from 0-based `start..end` into `txs`.
    fn tx_range(&self, start: usize, end: usize) -> String {
        if end - start == 1 {
            format!("tx {}", self.number(start))
        } else {
            format!("txs {} to {}", self.number(start), self.number(end - 1))
        }
    }

    fn emergency(&self) -> Option<(Address, Address, Address)> {
        match self.source {
            SourceKind::EmergencyBoard {
                board,
                handler,
                owner,
            } => Some((board, handler, owner)),
            _ => None,
        }
    }

    fn is_owner(&self, sender: Address) -> bool {
        self.emergency()
            .is_some_and(|(_, _, owner)| owner == sender)
    }

    fn is_eoa(&self, sender: Address) -> bool {
        self.facts
            .as_ref()
            .is_some_and(|facts| facts.eoa_senders.contains(&sender))
    }

    /// `` `0x…` `` plus the input's name for it, if any.
    fn named(&self, target: Address) -> String {
        match self.names.get(&target) {
            Some(name) => format!("{} ({name})", address(target)),
            None => address(target),
        }
    }

    /// A sender as the Senders bullet and section headings show it.
    fn sender(&self, sender: Address) -> String {
        let role = if self.is_owner(sender) {
            let env = self
                .env
                .as_deref()
                .map(|env| format!("{env} "))
                .unwrap_or_default();
            let eoa = if self.is_eoa(sender) { " EOA" } else { "" };
            format!("the {env}owner{eoa} ")
        } else if self.is_eoa(sender) {
            "the EOA ".to_string()
        } else {
            String::new()
        };
        match self.names.get(&sender) {
            Some(name) => format!("{role}{} ({name})", address(sender)),
            None => format!("{role}{}", address(sender)),
        }
    }

    /// Where a wrapped call goes: `Era CTM `0x…`` or `` `0x…` ``.
    fn call_target(&self, target: Address) -> String {
        match self.names.get(&target) {
            Some(name) => format!("{name} {}", address(target)),
            None => address(target),
        }
    }

    fn inner_call(&self, call: &InnerCall) -> String {
        let mut text = decode::call_display(&call.data);
        if let Some(note) = decode::annotation(&call.data) {
            text.push_str(&format!(" ({note})"));
        }
        text.push_str(&format!(" on {}", self.call_target(call.target)));
        if !call.value.is_zero() {
            text.push_str(&format!(" with value {} wei", call.value));
        }
        text
    }
}

/// `**<lead>:** a, b.` or `**<lead>** (N calls):` plus a numbered list.
fn calls_bullet(runbook: &Runbook, lead: &str, calls: &[InnerCall]) -> String {
    if calls.is_empty() {
        return format!("- **{lead}:** no calls.");
    }
    if calls.len() <= MAX_INLINE_CALLS {
        let list: Vec<String> = calls.iter().map(|call| runbook.inner_call(call)).collect();
        return format!("- **{lead}:** {}.", list.join(", "));
    }
    let mut bullet = format!("- **{lead}** ({} calls):", calls.len());
    for (i, call) in calls.iter().enumerate() {
        bullet.push_str(&format!("\n  {}. {}", i + 1, runbook.inner_call(call)));
    }
    bullet
}

fn sender_bullet(runbook: &Runbook, sections: &[Section]) -> String {
    let count = runbook.txs.len();
    if let [only] = sections {
        let lead = if count == 1 {
            "Sender".to_string()
        } else {
            format!("Sender for all {count} txs")
        };
        let mut bullet = format!("- **{lead}:** {}.", runbook.sender(only.from));
        if let Some((board, _, _)) = runbook.emergency().filter(|_| runbook.is_owner(only.from)) {
            let safes: BTreeSet<Address> = runbook
                .txs
                .iter()
                .map(|tx| tx.to)
                .filter(|to| *to != board)
                .collect();
            bullet.push_str(&format!(
                " It owns the {} member Safes of the Emergency Upgrade Board.",
                safes.len()
            ));
        }
        return bullet;
    }
    let senders: BTreeSet<Address> = sections.iter().map(|section| section.from).collect();
    let runs: Vec<String> = sections
        .iter()
        .map(|section| {
            format!(
                "{} from {}",
                runbook.tx_range(section.start, section.end),
                runbook.sender(section.from)
            )
        })
        .collect();
    format!(
        "- **Senders ({} accounts; switch accounts between sections):** {}.",
        senders.len(),
        runs.join("; ")
    )
}

fn order_bullet(runbook: &Runbook) -> String {
    let count = runbook.txs.len();
    // The indices of the executeEmergencyUpgrade txs, one per proposal.
    let executes: Vec<usize> = runbook
        .txs
        .iter()
        .enumerate()
        .filter(|(_, tx)| {
            runbook
                .emergency()
                .is_some_and(|(board, _, _)| tx.to == board)
        })
        .map(|(i, _)| i)
        .collect();
    match runbook.emergency() {
        Some(_) if count > 1 && executes.len() > 1 => {
            let mut start = 0;
            let proposals: Vec<String> = executes
                .iter()
                .map(|&execute| {
                    let text = format!(
                        "{} approve, tx {} executes",
                        runbook.tx_range(start, execute),
                        runbook.number(execute)
                    );
                    start = execute + 1;
                    text
                })
                .collect();
            format!(
                "- **Order:** {} emergency proposals, one after the other: {}. Within each, the \
                 approvals put the proposal hash on each member Safe and the last tx executes it on \
                 the Emergency Upgrade Board; it reverts if any approval is missing. Wait for each tx \
                 to be mined before sending the next.",
                executes.len(),
                proposals.join("; ")
            )
        }
        Some(_) if count > 1 => format!(
            "- **Order:** {} approve the proposal hash on each member Safe; tx {execute} executes \
             the upgrade on the Emergency Upgrade Board. Wait for each tx to be mined before \
             sending the next; tx {execute} reverts if any approval is missing.",
            runbook.tx_range(0, count - 1),
            execute = runbook.number(count - 1)
        ),
        _ => "- **Order:** send the txs in the order listed. Wait for each tx to be mined before \
              sending the next."
            .to_string(),
    }
}

/// Whether the page lists Safe bundles holding `assertTxOrigin()`. Each bundle must then run as one
/// Safe transaction: the assertion guards only the calls executed in the same transaction.
fn atomic_bundles(runbook: &Runbook) -> bool {
    runbook.source == SourceKind::SafeBundles
        && runbook
            .txs
            .iter()
            .any(|tx| tx_origin::is_assertion(&tx.data))
}

fn bundle_order_bullet(runbook: &Runbook) -> String {
    // (start, end, file link) of each run of consecutive txs from one Safe Transaction Builder file.
    let mut runs: Vec<(usize, usize, &str)> = Vec::new();
    for (i, tx) in runbook.txs.iter().enumerate() {
        let file = tx.safe_file.as_deref().unwrap_or_default();
        match runs.last_mut() {
            Some((_, end, last)) if *last == file => *end = i + 1,
            _ => runs.push((i, i + 1, file)),
        }
    }
    let steps: Vec<String> = runs
        .iter()
        .map(|(start, end, link)| {
            let name = link.rsplit('/').next().unwrap_or(link);
            format!("{} ({})", runbook.tx_range(*start, *end), code(name))
        })
        .collect();
    format!(
        "- **Order:** each Safe Transaction Builder file is one Safe transaction. Import it in the \
         Safe app and execute its txs together as one batch, never one by one: `assertTxOrigin()` \
         guards only the calls executed with it. Execute {}, waiting for each to be mined before \
         the next.",
        steps.join(", then ")
    )
}

/// One bullet per wrapper tx: what it runs, and how it depends on an earlier schedule.
fn what_bullets(runbook: &Runbook) -> Vec<String> {
    let mut bullets = Vec::new();
    // (tx number, target, operation, delay annotation) of each scheduleTransparent so far.
    let mut scheduled: Vec<(usize, Address, alloy::dyn_abi::DynSolValue, Option<String>)> =
        Vec::new();
    for (i, tx) in runbook.txs.iter().enumerate() {
        let number = runbook.number(i);
        let Some(wrapped) = decode::wrapped(&tx.data) else {
            continue;
        };
        match wrapped.kind {
            WrapperKind::Schedule => {
                bullets.push(calls_bullet(
                    runbook,
                    &format!("What tx {number} schedules"),
                    &wrapped.calls,
                ));
                if let Some(operation) = wrapped.operation {
                    scheduled.push((number, tx.to, operation, decode::annotation(&tx.data)));
                }
            }
            WrapperKind::Atomic | WrapperKind::NonAtomic => {
                let schedule = wrapped.operation.as_ref().and_then(|operation| {
                    scheduled.iter().rev().find(|(_, target, scheduled_op, _)| {
                        *target == tx.to && scheduled_op == operation
                    })
                });
                if let Some((scheduled_at, _, _, delay)) = schedule {
                    let wait = match delay.as_deref() {
                        Some(delay) if delay != "delay 0 s" => {
                            format!(" and its {delay} has passed")
                        }
                        _ => String::new(),
                    };
                    bullets.push(format!(
                        "- **What tx {number} does:** executes, atomically, the operation tx \
                         {scheduled_at} schedules; it reverts unless tx {scheduled_at} is mined \
                         first{wait}."
                    ));
                } else if wrapped.kind == WrapperKind::Atomic {
                    bullets.push(calls_bullet(
                        runbook,
                        &format!("What tx {number} does, atomically"),
                        &wrapped.calls,
                    ));
                } else {
                    bullets.push(calls_bullet(
                        runbook,
                        &format!("What tx {number} does (a failing call does not revert it)"),
                        &wrapped.calls,
                    ));
                }
            }
        }
    }
    bullets
}

/// What to wait for before `txs[i]` when it checks an upgrade timer's deadline: the timer's delay,
/// counted from the tx before it that started the timer.
fn timer_bullet(runbook: &Runbook, i: usize) -> Option<String> {
    let timers = timer::deadline_checks(&runbook.txs[i]);
    if timers.is_empty() {
        return None;
    }
    let facts = runbook.facts.as_ref();
    let delay = facts.and_then(|facts| facts.timer_delays.get(&i).copied());
    if delay == Some(0) {
        return None;
    }
    let started = runbook.txs[..i]
        .iter()
        .rposition(|tx| {
            timer::timer_starts(tx)
                .iter()
                .any(|started| timers.contains(started))
        })
        .map(|j| format!("tx {} started the upgrade timer", runbook.number(j)))
        .unwrap_or_else(|| "the upgrade timer was started".to_string());
    let number = runbook.number(i);
    let warp = facts
        .and_then(|facts| facts.warps.get(&i))
        .map(|warp| format!(" The fork check advances time by {warp} s here."))
        .unwrap_or_default();
    Some(match delay {
        Some(seconds) => format!(
            "- **Before tx {number}:** wait until {seconds} s after {started}; its \
             `checkDeadline()` reverts before then.{warp}"
        ),
        None => format!(
            "- **Before tx {number}:** wait until the timer's `INITIAL_DELAY()` has passed since \
             {started}; its `checkDeadline()` reverts before then."
        ),
    })
}

/// Who may send the `assertTxOrigin()` txs, if there are any: the call checks `tx.origin`, not
/// the sender the page names.
fn tx_origin_bullet(runbook: &Runbook) -> Option<String> {
    let numbers: Vec<String> = runbook
        .txs
        .iter()
        .enumerate()
        .filter(|(_, tx)| tx_origin::is_assertion(&tx.data))
        .map(|(i, _)| runbook.number(i).to_string())
        .collect();
    let (last, rest) = numbers.split_last()?;
    let txs = if rest.is_empty() {
        format!("tx {last}")
    } else {
        format!("txs {} and {last}", rest.join(", "))
    };
    let origin = if atomic_bundles(runbook) {
        "the account that executes the Safe transaction holding it"
    } else {
        "the account that sends the tx or executes the Safe transaction holding it"
    };
    Some(format!(
        "- **`assertTxOrigin()` ({txs}):** reverts unless `tx.origin`, {origin}, is the \
         TxOriginAsserter's authority or, when that is a Safe, one of its owners."
    ))
}

fn facts_bullet(runbook: &Runbook) -> Option<String> {
    let facts = runbook.facts.as_ref()?;
    let first_tx = |sender: Address| {
        runbook
            .txs
            .iter()
            .position(|tx| tx.from == sender)
            .map(|i| runbook.number(i))
            .unwrap_or_default()
    };
    let nonces = match facts.nonces.as_slice() {
        [(sender, nonce)] => {
            let role = if runbook.is_owner(*sender) {
                "owner"
            } else {
                "sender"
            };
            format!("{role} nonce {nonce} before tx {}", first_tx(*sender))
        }
        many => {
            let list: Vec<String> = many
                .iter()
                .map(|(sender, nonce)| {
                    format!("{} {nonce} (tx {})", address(*sender), first_tx(*sender))
                })
                .collect();
            format!("sender nonces before their first tx: {}", list.join(", "))
        }
    };
    let after = facts
        .replayed_after
        .as_deref()
        .map(|what| format!(", after {what}"))
        .unwrap_or_default();
    let outcome = match runbook.txs.len() {
        1 => "the tx succeeds".to_string(),
        count => format!("all {count} txs succeed"),
    };
    Some(format!(
        "- **Checked on {}:** {nonces}; {outcome} on a {} fork at block {}{after}.",
        facts.date,
        network_name(runbook.chain_id),
        facts.fork_block
    ))
}

fn has_value(runbook: &Runbook) -> bool {
    runbook.txs.iter().any(|tx| !tx.value.is_zero())
}

fn metamask_bullet(runbook: &Runbook) -> String {
    let amount = if has_value(runbook) {
        "amount = the Value column (0 where it says 0)"
    } else {
        "amount 0"
    };
    format!(
        "- **Sending by hand in MetaMask:** Send, recipient = the `to` address, {amount}, and \
         paste the data into the hex data field (enable it under Settings > Advanced > Show hex \
         data)."
    )
}

fn value_cell(value: U256) -> String {
    if value.is_zero() {
        "0".to_string()
    } else {
        format!("{value} wei")
    }
}

fn cell(text: &str) -> String {
    text.replace(['\n', '\r'], " ").replace('|', "\\|")
}

fn table_rows(runbook: &Runbook, section: &Section) -> Vec<Vec<String>> {
    let with_value = has_value(runbook);
    let emergency = runbook.emergency().is_some();
    runbook.txs[section.start..section.end]
        .iter()
        .enumerate()
        .map(|(offset, tx)| {
            let index = section.start + offset;
            let number = runbook.number(index);
            let mut to = runbook.named(tx.to);
            if emergency && !runbook.names.contains_key(&tx.to) && index + 1 < runbook.txs.len() {
                to.push_str(" (member Safe)");
            }
            let mut call = decode::call_display(&tx.data);
            if let Some(note) = decode::annotation(&tx.data) {
                call.push_str(&format!(" ({note})"));
            }
            let data = if is_long(tx) {
                format!(
                    "{} bytes, keccak {}; full hex below",
                    thousands(tx.data.len()),
                    code(format!("{:#x}", keccak256(&tx.data)))
                )
            } else {
                code(format!("{:#x}", tx.data))
            };
            let mut row = vec![number.to_string(), cell(&tx.label), to, call];
            if with_value {
                row.push(value_cell(tx.value));
            }
            row.push(data);
            row
        })
        .collect()
}

/// A table exactly as prettier aligns it.
fn table(header: &[&str], rows: &[Vec<String>]) -> String {
    let width = |text: &str| text.chars().count();
    let widths: Vec<usize> = header
        .iter()
        .enumerate()
        .map(|(column, title)| {
            rows.iter()
                .map(|row| width(&row[column]))
                .chain([width(title), MIN_COLUMN_WIDTH])
                .max()
                .unwrap_or(MIN_COLUMN_WIDTH)
        })
        .collect();
    let line = |cells: Vec<String>| {
        let padded: Vec<String> = cells
            .iter()
            .zip(&widths)
            .map(|(text, w)| format!("{text}{}", " ".repeat(w - width(text))))
            .collect();
        format!("| {} |", padded.join(" | "))
    };
    let mut lines = vec![
        line(header.iter().map(|title| title.to_string()).collect()),
        line(widths.iter().map(|w| "-".repeat(*w)).collect()),
    ];
    lines.extend(rows.iter().map(|row| line(row.clone())));
    lines.join("\n")
}

fn safe_files_line(runbook: &Runbook, section: &Section) -> Option<String> {
    let mut files: Vec<&str> = Vec::new();
    for tx in &runbook.txs[section.start..section.end] {
        if let Some(file) = tx.safe_file.as_deref() {
            if !files.contains(&file) {
                files.push(file);
            }
        }
    }
    if files.is_empty() {
        return None;
    }
    let links: Vec<String> = files
        .iter()
        .map(|link| {
            let name = link.rsplit('/').next().unwrap_or(link);
            format!("[{}]({link})", code(name))
        })
        .collect();
    let noun = if links.len() == 1 { "file" } else { "files" };
    Some(format!(
        "Safe Transaction Builder {noun} for these txs: {}.",
        links.join(", ")
    ))
}

/// Named addresses the txs reference (targets and wrapped-call targets), in order of appearance;
/// the board and handler first for an emergency list.
fn addresses_line(runbook: &Runbook) -> Option<String> {
    let mut ordered: Vec<Address> = Vec::new();
    if let Some((board, handler, _)) = runbook.emergency() {
        ordered.extend([board, handler]);
    }
    for tx in &runbook.txs {
        let inner = decode::wrapped(&tx.data)
            .map(|wrapped| wrapped.calls)
            .unwrap_or_default();
        for target in std::iter::once(tx.to).chain(inner.iter().map(|call| call.target)) {
            if runbook.names.contains_key(&target) && !ordered.contains(&target) {
                ordered.push(target);
            }
        }
    }
    let listed: Vec<String> = ordered
        .iter()
        .filter_map(|target| {
            runbook
                .names
                .get(target)
                .map(|name| format!("{name} {}", address(*target)))
        })
        .collect();
    (!listed.is_empty()).then(|| format!("Addresses: {}.", listed.join(", ")))
}

fn details_block(number: usize, tx: &RunbookTx) -> String {
    format!(
        "<details>\n<summary>Tx {number} calldata ({} bytes)</summary>\n\n```text\n{:#x}\n```\n\n</details>",
        thousands(tx.data.len()),
        tx.data
    )
}

/// `[`source`](./source) <whose>`, ending in "which is" or "which are".
fn source_reference(runbook: &Runbook) -> String {
    let link_text = runbook.source_link.trim_start_matches("./");
    let whose = match runbook.source {
        SourceKind::SafeBundles => " and the Safe Transaction Builder files it lists, which are",
        _ if runbook.source_in_same_dir => " in this directory, which is",
        _ => ", which is",
    };
    format!("[{}]({}){whose}", code(link_text), runbook.source_link)
}

fn network(chain_id: u64) -> String {
    format!("{} (chain id {chain_id})", network_name(chain_id))
}

/// The whole page.
pub fn render(runbook: &Runbook) -> String {
    let mut blocks: Vec<String> = vec![format!("# {}", runbook.title)];
    blocks.push(format!(
        "Generated by `protocol_ops dev execution-runbook` from {} the source of truth. \
         Network: {}.",
        source_reference(runbook),
        network(runbook.chain_id)
    ));
    blocks.extend(body(runbook, "##"));
    blocks.join("\n\n") + "\n"
}

/// The whole page of `page`'s parts, one section per part; a single part renders as [`render`]
/// renders it, under the page's title.
pub fn render_page(page: &Page) -> String {
    let parts = page.parts();
    if let [only] = parts {
        return render(&Runbook {
            title: page.title.clone(),
            ..only.clone()
        });
    }
    let mut blocks: Vec<String> = vec![format!("# {}", page.title)];
    blocks.push(format!(
        "Generated by `protocol_ops dev execution-runbook` from the sources each part links. \
         Network: {}.",
        network(parts[0].chain_id)
    ));
    let order: Vec<String> = parts
        .iter()
        .enumerate()
        .map(|(k, part)| {
            format!(
                "part {}, {} ({})",
                k + 1,
                part.title,
                part.tx_range(0, part.txs.len())
            )
        })
        .collect();
    blocks.push(format!(
        "- **Order:** {}. Start a part only once every tx of the part before is mined.",
        order.join(", then ")
    ));
    for (k, part) in parts.iter().enumerate() {
        blocks.push(format!("## Part {}: {}", k + 1, part.title));
        blocks.push(format!(
            "Txs from {} the source of truth for this part.",
            source_reference(part)
        ));
        blocks.extend(body(part, "###"));
    }
    blocks.join("\n\n") + "\n"
}

/// Everything below a runbook's intro: the bullets, the tables (one per section, each under a
/// `heading`-level heading when there are several), the named addresses and the long calldata.
fn body(runbook: &Runbook, heading: &str) -> Vec<String> {
    let sections = sections(&runbook.txs);
    let mut blocks: Vec<String> = Vec::new();

    let atomic = atomic_bundles(runbook);
    let mut bullets = vec![sender_bullet(runbook, &sections)];
    if atomic {
        bullets.push(bundle_order_bullet(runbook));
    } else if runbook.txs.len() > 1 {
        bullets.push(order_bullet(runbook));
    }
    bullets.extend(what_bullets(runbook));
    bullets.extend(tx_origin_bullet(runbook));
    for (i, tx) in runbook.txs.iter().enumerate() {
        if let Some(seconds) = tx.time_increase {
            bullets.push(format!(
                "- **Before tx {}:** the simulator advances time by {seconds} s here; on a real \
                 chain, send it only once the deadline it checks has passed.",
                runbook.number(i)
            ));
        } else {
            bullets.extend(timer_bullet(runbook, i));
        }
    }
    bullets.extend(
        runbook
            .notes
            .iter()
            .map(|note| format!("- **Note:** {note}")),
    );
    bullets.extend(facts_bullet(runbook));
    if !atomic {
        bullets.push(metamask_bullet(runbook));
        if runbook.source == SourceKind::SafeBundles {
            bullets.push(
                "- **Sending from a Safe instead:** load the Safe Transaction Builder file named \
                 above the txs in the Safe app; it holds the same txs."
                    .to_string(),
            );
        }
    }
    blocks.push(bullets.join("\n"));

    let mut header = vec!["#", "Label", "To", "Call"];
    if has_value(runbook) {
        header.push("Value");
    }
    header.push("Data");
    let multiple = sections.len() > 1;
    for section in &sections {
        if multiple {
            blocks.push(format!(
                "{heading} {}: send from {}",
                capitalized(&runbook.tx_range(section.start, section.end)),
                runbook.sender(section.from)
            ));
        }
        blocks.extend(safe_files_line(runbook, section));
        blocks.push(table(&header, &table_rows(runbook, section)));
    }

    blocks.extend(addresses_line(runbook));
    for (i, tx) in runbook.txs.iter().enumerate() {
        if is_long(tx) {
            blocks.push(details_block(runbook.number(i), tx));
        }
    }
    blocks
}

fn capitalized(text: &str) -> String {
    let mut chars = text.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}
