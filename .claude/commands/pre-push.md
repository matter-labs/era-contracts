Run the pre-push checklist to ensure CI will pass.

## What this command does

Runs the "Pre-Push Checklist" in `AGENTS.md` ("Before Pushing Changes") on the finished change. `AGENTS.md` is the single source for the steps and their order, and "Order of Work" there explains the order: the full test suite first, then one lint and format pass. This file adds only where to stop and what to report.

## Steps

1. Read "Order of Work" and "Before Pushing Changes" in `AGENTS.md`.
2. From the repository root, run every step of the Pre-Push Checklist in the order given there, except the last one ("Commit and push").
3. Stop there. This command does not commit or push: the user decides when to.

## After completion

Report to the user:

- Which steps passed, failed or were skipped, and why a step was skipped
- If any auto-fixes were applied (errors lint, linting, formatting)
- Test results summary
- What `/ai-review` confirmed, if it ran
- Whether there are uncommitted changes that need to be committed
- Whether the change leaves generated artifacts stale (`zkstack-out`, `selectors`, hashes). Regenerating them comes last, after the commit: see "Regenerate artifacts LAST" in `AGENTS.md` and `/regen-artifacts`

## Notes

- If foundry tests fail, investigate the failure rather than skipping
- Redirect long test output to a file to avoid buffer blocking
- Don't force push after fixing issues: create new commits
