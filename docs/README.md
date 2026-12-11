# Documentation

- The protocol itself — flows, motivations, security arguments — is documented once in
  [`protocol-docs/`](../protocol-docs/README.md); code comments reference those pages instead of restating them.
  Start with [the system architecture](../protocol-docs/system/README.md); the operational guides for
  [deploying an ecosystem](../protocol-docs/ecosystem-deployment.md) and
  [upgrading an ecosystem](../protocol-docs/ecosystem-upgrade.md) sit next to it. How governance executes an
  upgrade across the domain executors is one of those pages:
  [ecosystem-upgrade-coordination.md](../protocol-docs/ecosystem-upgrade-coordination.md).
- This folder holds design documents for the repository's own machinery:
  - [registry-driven-upgrades.md](./registry-driven-upgrades.md) — the canonical upgrade architecture: write-once
    release / transition / proxy upgrade transition objects, the domain executors, provenance and validation.
  - [upgrade-operations.md](./upgrade-operations.md) — operational policies around upgrade execution: the
    ServerNotifier's place in the CTM domain, executor succession, monitoring, recovery, the incident-only migration
    pauses, and how stage and testnet upgrades are executed.
  - [out-of-order-protocol-versions.md](./out-of-order-protocol-versions.md) — the server-side procedure when an
    environment needs a protocol version that server `dev` already uses for something else (EraVM line).
  - [upgrade-script-retirement.md](./upgrade-script-retirement.md) — the temporary plan for moving what the prepare
    scripts still decide on-chain.
  - [governance-self-migration.md](./governance-self-migration.md) — how the governance layer upgrades itself.
  - [ai-review/docs/](./ai-review/docs) — review guides: general patterns, genesis and upgrades, protocol-ops.
- The runbook for preparing, verifying and executing an upgrade is
  [`l1-contracts/deploy-scripts/upgrade/README.md`](../l1-contracts/deploy-scripts/upgrade/README.md).
- Historical ZKsync Era contract documentation is maintained in the
  [zksync-era repository](https://github.com/matter-labs/zksync-era/blob/main/docs/src/specs/contracts).
