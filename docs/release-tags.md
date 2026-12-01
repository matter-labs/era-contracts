# Release tags

A release tag marks the exact commit whose contracts a CTM runs. The
[Check release tags](../.github/workflows/check-release-tags.yaml) workflow checks every day that the protocol version
of each live CTM has one. When a version has none, it posts to Slack.

## Tag names

| Tag            | Marks                                                           | Example       |
| -------------- | --------------------------------------------------------------- | ------------- |
| `v<x.y.z>`     | a ZKsync OS CTM release at protocol version `x.y.z`             | `v0.33.2`     |
| `era-v<x.y.z>` | an Era CTM release at protocol version `x.y.z`                  | `era-v0.33.0` |
| `zip-<n>`      | the commit that produced governance proposal ZIP-`n`'s calldata | `zip-18`      |

The `v` prefix meant Era up to v0.29, and ZKsync OS used `zkos-v`. Those tags, `v0.33.0` and `v31-mainnet` predate this
policy. The check still accepts a `zkos-v<x.y.z>` tag for a ZKsync OS CTM.

## When to tag

Upgrades go to stage, then testnet, then mainnet. Push a version tag once the upgrade to that version has executed on
stage, or on its first environment if it skips stage, on the commit that produced the executed calldata. Do not tag when
the code is merged: an upgrade can stall before it executes. Later environments then run the tagged commit; a change
after that needs a new version.

The generated runbook (`EXECUTE.md`) ends with a tag step when its transactions set a new version on a CTM listed
in the environment's permanent values for this release branch's flavor. On `main` the step covers ZKsync OS and
names `v<x.y.z>` tags. When rendering by hand, supply `--env` to identify the CTMs. Tag other releases by hand
using the prefixes above.

The runbook checks the final version of each eligible CTM with `cast call`. For each tag, check the receipt of the
transaction that set its version for a matching `NewProtocolVersion` event from that CTM. Use that event to verify
intermediate versions before tagging them by hand. Run the commands from the transaction list's directory in the source
checkout. The preview shows the full SHA of the last commit that changed the list or one of its Safe bundle files. If
that commit brought in the list from another branch, review the producing commit on that branch. Paste the reviewed
SHA into the tag block. It checks that the inputs are tracked and unchanged, that the reviewed commit is the last to
change them in its own history (which needs a full clone), and that their SHA-256 digests match the files used to render
the runbook and the files in the reviewed commit. On a later environment, the existing tag prevents another push; the
runbook says how to tell that from a failed push.

Push the `zip-<n>` tag when governance proposal ZIP-`n` is submitted, on the commit that produced its calldata. Every tag
is pushed by hand, after the go-ahead from the release owner.

A pushed tag is never moved. If a proposal is resubmitted with new calldata, tag the new proposal's number.

## What the check enforces

The check covers the stage, testnet, testnet3, mainnet and ADI environments, each described by
[`l1-contracts/upgrade-envs/permanent-values/<env>.toml`](../l1-contracts/upgrade-envs/permanent-values). For each
environment it reads the CTMs of the chains registered in the Bridgehub, and for each CTM:

- the CTM is listed in the environment's file. Its flavour comes from the file's `is_zk_sync_os`, or else from the CTM's
  `isZKsyncOS()`;
- its `getSemverProtocolVersion()` has a tag: `era-v<x.y.z>` for Era, `v<x.y.z>` or `zkos-v<x.y.z>` for ZKsync OS.

Every failure, and every failed RPC call, fails the run and posts to Slack.

Run the check locally with the command below. It reads the local tags, so fetch them first.

```bash
cd l1-contracts
git fetch origin --tags --prune
L1_RPC_URL_MAINNET=<rpc> L1_RPC_URL_SEPOLIA=<rpc> yarn check-release-tags --require-onchain
```
