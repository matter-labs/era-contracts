#!/usr/bin/env bash
# Rehearse the v0.34.2 Era verifier patch (Airbender v3) of one environment on an L1 fork and check the L1 state it
# leaves. The environment is UPGRADE_ENV (stage or mainnet). Expected values come from $UPGRADE_ENV.toml,
# permanent-values, the genesis, AllContractsHashes.json, the vendored Airbender v3 artifacts (pinned below), the
# previous upgrade's committed output and the chain, never from the output being checked.
#   1. prepare (standalone only): CTMUpgrade_v34_2Era.prepare as a dry run from DEPLOYER, then its deployer
#      transactions sent impersonated, each checked against EIP-7825's gas cap; forge builds into FOUNDRY_OUT (default:
#      a temp dir), never out/. Writes output/$UPGRADE_ENV/ecosystem.toml
#   2. CREATE2 provenance of the four deployer transactions, and of the GkrWhirVerifier the adapter deploys
#   3. deployed code and keys, and upstream's v3 fixture proof sent to GkrWhirVerifier from anyone: verified, then
#      rejected by the adapter's markVerified for its chain hash; markVerified from anyone else is refused
#   4. the output decoded, only what step 5 can't show: the cut, the exact governance calls, the test calls'
#      arguments, the keys people read; and each chain's calls, built as protocol_ops' chain commands build them
#   5. on the fork, as the real senders (impersonated): what must revert before governance, stages 0/1/2 with an
#      unpause by anyone between 0 and 1, the CTM after them; a v3 input recorded by markVerified from GkrWhirVerifier
#      (impersonated) with an Era chain hash, after being refused with another; an aggregate recorded the same way under
#      each aggregated chain hash and opened by anyone with recordAggregatedBatches; each chain's timestamp, the old
#      verifier refusing the type-10 layout, its upgrade through the ValidatorTimelock, the multisig validator holding
#      its upgrader role if there is one, and from the same state its ChainAdmin; then on the upgraded chain the
#      recorded input accepted by the new verifier with Boojum disabled and an unrecorded one refused, and the
#      fallback of disabling Airbender; and a test chain
# With the mainnet inputs, step 5 also, with real calls only (impersonation, no storage writes):
#   - sends previous_upgrade_toml's server_notifier_upgrade first if the fork lacks it, and says so;
#   - emergency_salt: governance as one Board call from anyone, signed by the signer Safes' owners' approved hashes;
#   - a chain on the previous version: the guarded timestamp reverting before hop 1; the drain; hop 1 (the previous
#     upgrade's cut) and hop 2 through the node's multisig validator, each also through the ChainAdmin on a snapshot;
#     the guarded timestamp after hop 1; the Boojum-only fallback and its way back after each hop
#
# Usage:
#   UPGRADE_ENV=<env> DEPLOYER=<eoa> L1_FORK_URL=<rpc> [FORK_BLOCK=<n>] [PORT=<p>] ./rehearse.sh
#       Starts its own anvil fork (stopped by PID on exit) and prepares on it. Needs the Linux CI build in
#       {system,l1,l2}-contracts/zkout, l1-contracts/out and da-contracts/out (macOS zksolc hashes differ). The CTM
#       must already be on old_protocol_version (for mainnet: a fork where the previous upgrade's governance ran).
#   UPGRADE_ENV=<env> L1_RPC_URL=<fork> ECOSYSTEM_TOML=<bundle's toml> ./rehearse.sh
#       protocol_ops' verify_fork: a fork the bundle was replayed on. No anvil, no prepare, no build; the deployer
#       transactions come from prepare/ next to ECOSYSTEM_TOML.
#   UPGRADE_ENV=<env> L1_RPC_URL=<chain> [ECOSYSTEM_TOML=<toml>] ./rehearse.sh --published-only
#       Read-only, safe against the real chain: steps 2 and 3. Without prepare/ next to the output, the adapter's and
#       the verifier's provenance needs l1-contracts/out; without ECOSYSTEM_TOML it reads the committed output.
# Needs foundry (cast; anvil and forge standalone), curl and python3 >= 3.11 (tomllib). Sends only to an Anvil fork.
set -Eeuo pipefail

PUBLISHED_ONLY=0
[ "${1:-}" = "--published-only" ] && PUBLISHED_ONLY=1
export PUBLISHED_ONLY
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WT=$(cd "$HERE/../.." && pwd)
S=$(mktemp -d)
PORT=${PORT:-8641}
FAILED=0
SKIPPED=0
DONE=0
ERR_AT=
ANVIL_PID=
BROADCAST_LOG=

# The vendored zksync-airbender v0.7.0-rc.1 artifacts (contracts/vendor/airbender-v3/) as protocol-ops pins them
# (AirbenderV3Pins::VENDORED), and verifier.json's runtime keccak with the immutables zeroed.
PIN_GKR_CREATION_KECCAK=0xc5c184d1ff651cb9947f96ea465f65fa97dbea9c9a816428b98cf482db0b5d62
PIN_SETUP_INIT_KECCAK=0xafe46a6af4f5bd5cdce039cac01ae401793e8a385f9e28edc2a32fd7129a968a
PIN_SETUP_RUNTIME_HASH=0x0e6b2c3178d3cbbefec96074e4ad3a4092c58dde7baa8e3ded4cc29b04012bf6
PIN_FINAL_PC=278032
PIN_GKR_ZEROED_KECCAK=0xacc5732cd1d1798d08c5ba43c3f47d91cfd715e5f18e898fe8c90ff53bafb4b1
# Upstream's fixture (test/foundry/l1/integration/fixtures/airbender-v3/) is calldata to GkrWhirVerifier that proves
# this public input under this chain hash, which Era's adapter doesn't accept.
FIXTURE_PUBLIC_INPUT=0x9000000000000000000000000000000000000000000000000000000000000000
FIXTURE_CHAIN_HASH=0x612e1b71d97566bba4acdf70c0f59894960cc92b1c96d0e370d241f91928524b
# Mirrors of common/Config.sol: ERA_MULTI_PROOF_TYPE, the v2 layout's type this patch retires, the ProofSystem
# ordinals and their bits in disabledProofSystems.
ERA_MULTI_PROOF_TYPE=10
ERA_V2_MULTI_PROOF_TYPE=4
BOOJUM=0 AIRBENDER=1
export AIRBENDER
BOOJUM_MASK=1 AIRBENDER_MASK=2
# EIP-7825's per-transaction gas cap.
TX_GAS_CAP=16777216
export PIN_GKR_CREATION_KECCAK PIN_SETUP_INIT_KECCAK PIN_SETUP_RUNTIME_HASH PIN_FINAL_PC PIN_GKR_ZEROED_KECCAK TX_GAS_CAP

die() { echo "REHEARSAL FAILED: $*"; DONE=1; exit 1; }
on_exit() {
  local rc=$?
  [ -z "$ANVIL_PID" ] || kill "$ANVIL_PID" 2>/dev/null || true
  [ "$DONE" = "1" ] && return
  # Unfinished is a failure even when bash 3.2 reports exit 0 after an unbound variable.
  echo "REHEARSAL FAILED: stopped on an unexpected error (exit $rc) at ${ERR_AT:-unknown}"
  exit 1
}
trap on_exit EXIT
trap 'ERR_AT="line $LINENO: $BASH_COMMAND"' ERR

# cast >= 1.8 wraps --json output in {"schema_version", "success", "data", "errors"}; older casts print the value
# itself. unwrap.py [IN [OUT]] prints (or writes to OUT) the bare value and fails with cast's errors.
cat > "$S/unwrap.py" <<'PYUNWRAP'
import json, sys
v = json.load(open(sys.argv[1]) if len(sys.argv) > 1 else sys.stdin)
if isinstance(v, dict) and "schema_version" in v:
    if not v.get("success"):
        sys.exit("; ".join(e.get("message", "") for e in v.get("errors") or [])[:300] or "cast failed")
    v = v.get("data")
if len(sys.argv) > 2:
    json.dump(v, open(sys.argv[2], "w"))
else:
    print(v if isinstance(v, str) else json.dumps(v))
PYUNWRAP

fail() { echo "  FAIL $*"; FAILED=$((FAILED + 1)); }
skip() { echo "  SKIP $*"; SKIPPED=$((SKIPPED + 1)); }
lc() { tr 'A-F' 'a-f' <<< "$1"; }
# chk LABEL GOT EXPECTED — an empty EXPECTED is a failed read, never a match.
chk() {
  if [ -z "$3" ]; then fail "$1: no expected value (failed read), got ${2:-nothing}"
  elif [ "$(lc "$2")" = "$(lc "$3")" ]; then echo "  OK   $1"
  else fail "$1: expected $3, got ${2:-nothing}"; fi
}
# differs LABEL A B — both read, and different.
differs() {
  if [ -z "$2" ] || [ -z "$3" ]; then fail "$1: failed read ('$2' / '$3')"
  elif [ "$(lc "$2")" != "$(lc "$3")" ]; then echo "  OK   $1"
  else fail "$1: both are $2"; fi
}
call() { cast call "$@" --rpc-url "$RPC"; }
first() { awk '{print $1}'; }
# send FROM TO DATA LABEL — impersonated; cast waits for the receipt, kept in $S/receipt.json (empty if none).
send() {
  local status
  : > "$S/receipt.json"
  { cast send --unlocked --from "$1" "$2" "$3" --rpc-url "$RPC" --json 2> "$S/send.err" | grep '^{' | tail -1 > "$S/send.json"; } || true
  python3 "$S/unwrap.py" "$S/send.json" "$S/receipt.json" 2>> "$S/send.err" || true
  status=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1])).get("status"))' "$S/receipt.json" 2> /dev/null) || status=
  if [ "$status" = "0x1" ]; then echo "  OK   $4"; else fail "$4 (status ${status:-none}: $(head -c 300 "$S/send.err"))"; fi
}
# reverts_with LABEL FROM TO DATA PATTERN — eth_call must revert, and cast's report must match PATTERN (grep -E).
reverts_with() {
  local out
  if out=$(cast call --from "$2" "$3" "$4" --rpc-url "$RPC" 2>&1); then fail "$1: did not revert"; return 0; fi
  grep -qi revert <<< "$out" || { fail "$1: failed without a revert: $(tail -1 <<< "$out" | head -c 200)"; return 0; }
  if grep -qiE "$5" <<< "$out"; then echo "  OK   $1"; else fail "$1: reverted with $(tail -1 <<< "$out" | head -c 200)"; fi
}
# reverts LABEL FROM TO DATA ERROR_SIGNATURE — the same for a custom error; cast prints its selector, or its name when
# it can decode it.
reverts() { local sel; sel=$(cast sig "$5"); reverts_with "$1" "$2" "$3" "$4" "${sel#0x}|${5%%(*}"; }
# An address with no role anywhere.
ANYONE=0x1111111111111111111111111111111111111111

: "${UPGRADE_ENV:?set UPGRADE_ENV to the environment (stage or mainnet)}"
[ -f "$HERE/$UPGRADE_ENV.toml" ] || die "no $HERE/$UPGRADE_ENV.toml"
python3 -c 'import tomllib' 2>/dev/null || die "needs python3 >= 3.11 (tomllib)"
if [ "$PUBLISHED_ONLY" = "1" ]; then
  [ -n "${L1_RPC_URL:-}" ] || die "--published-only needs L1_RPC_URL"
elif [ -n "${L1_RPC_URL:-}" ]; then
  # Only the script's own anvil prepares: the prepare would broadcast to L1_RPC_URL.
  [ -n "${ECOSYSTEM_TOML:-}" ] || die "L1_RPC_URL needs ECOSYSTEM_TOML or --published-only; unset it to rehearse on this script's own anvil"
else
  : "${L1_FORK_URL:?set L1_FORK_URL to an RPC of the environment L1}"
  # The prepare runs as this account and the bundle is built for it: it must be the one that will broadcast.
  : "${DEPLOYER:?set DEPLOYER to the deployer EOA}"
fi
OUT_REL=/upgrade-envs/v0.34.2-era/output/$UPGRADE_ENV/ecosystem.toml
OUT=${ECOSYSTEM_TOML:-$WT$OUT_REL}
export OUT S HERE WT UPGRADE_ENV

# ---------------------------------------------------------------- inputs
python3 - "$HERE/$UPGRADE_ENV.toml" "$WT/upgrade-envs/permanent-values/$UPGRADE_ENV.toml" \
  "$WT/../configs/genesis/era/latest.json" "$WT/../AllContractsHashes.json" <<'PYINPUTS' > "$S/inputs.env" \
  || die "cannot read the inputs"
import json, os, re, sys, tomllib
env, permanent = (tomllib.load(open(p, "rb")) for p in sys.argv[1:3])
genesis, hashes = (json.load(open(p)) for p in sys.argv[3:5])
ctm = permanent["ctm_contracts"]["ctms"][0]  # the script's: the first CTM, which must be Era
if ctm["is_zk_sync_os"]:
    sys.exit("  permanent values: the first CTM is not Era")
old, new = env["old_protocol_version"], env["new_protocol_version"]
# createNewPatchUpgrade's rule: same major and minor, a higher patch.
PATCH = (1 << 32) - 1
if not (isinstance(old, int) and isinstance(new, int) and old >> 32 == new >> 32 and new & PATCH > old & PATCH):
    sys.exit(f"  {old} -> {new} is not a later patch of the same minor")
evm = {e["contractName"]: e for e in hashes}
verifier_name = "EraMultiProofTestnetVerifier" if env["testnet_verifier"] is True else "EraMultiProofVerifier"
ADDRESS, NUMBER, WORD, BOOL = r"0x[0-9a-fA-F]{40}", r"[0-9]+", r"0x[0-9a-fA-F]{64}", r"True|False"
facts = [
    ("CTM", ctm["proxy"], ADDRESS),
    ("TESTNET", env["testnet_verifier"], BOOL),
    ("OLD", old, NUMBER),
    ("NEW", new, NUMBER),
    ("SALT", env["create2_factory_salt"], WORD),
    ("CHAIN_IDS", " ".join(str(c) for c in env["chain_ids"]), r"[0-9]+( [0-9]+)*"),
    ("BOOJUM_VERIFIER", env["boojum_verifier"], ADDRESS),
    ("L1_CHAIN_ID", permanent["l1_chain_id"], NUMBER),
    ("FACTORY", permanent["permanent_contracts"]["create2_factory_addr"], ADDRESS),
    ("BRIDGEHUB", permanent["core_contracts"]["bridgehub_proxy_addr"], ADDRESS),
    ("VK_BOOJUM", genesis["prover"]["fflonk_snark_wrapper_vk_hash"], WORD),
    ("VK_AIRBENDER", genesis["prover"]["airbender_snark_wrapper_vk_hash"], WORD),
    ("VERIFIER_NAME", verifier_name, r"\w+"),
]
for key, name, field in [("ADAPTER", "EraAirbenderV3Verifier", "evmBytecodeHash"),
                         ("VERIFIER", verifier_name, "evmBytecodeHash"),
                         ("DEFAULT_UPGRADE", "DefaultUpgrade", "evmBytecodeHash"),
                         ("DEFAULT_UPGRADE", "DefaultUpgrade", "evmDeployedBytecodeHash"),
                         ("FFLONK", "EraVerifierFflonk", "evmDeployedBytecodeHash")]:
    entry = evm.get(f"l1-contracts/{name}")
    if entry is None:
        sys.exit(f"  AllContractsHashes.json has no l1-contracts/{name}: regenerate it")
    kind = "INIT" if field == "evmBytecodeHash" else "RUNTIME"
    facts.append((f"{kind}_HASH_{key}", entry[field], WORD))
# Optional mainnet inputs: previous_upgrade_toml (chains one minor behind take its cut first) and emergency_salt
# (governance as one Board proposal).
unset = []
if "previous_upgrade_toml" not in env:
    unset += ["PREV", "PREV_L2_TX_HASH", "PREV_SN_IMPL", "PREV_SN_ADMIN", "PREV_SN_ADMIN_OWNER"]
else:
    previous = tomllib.load(open(os.environ["WT"] + env["previous_upgrade_toml"], "rb"))
    prev = previous["contracts_config"]["old_protocol_version"]
    # SemVer: major << 64 | minor << 32 | patch.
    minor = lambda v: (v >> 32) & PATCH
    if not (isinstance(prev, int) and prev >> 64 == old >> 64 and minor(prev) + 1 == minor(old)):
        sys.exit(f"  previous_upgrade_toml's old_protocol_version {prev} is not one minor behind {old}")
    hex_files = [("prev_cut", previous["chain_upgrade_diamond_cut"]),
                 ("prev_sn_calls", previous["ctm_admin_calls"]["server_notifier_upgrade"])]
    for name, value in hex_files:
        if not re.fullmatch(r"0x([0-9a-fA-F]{2})+", value):
            sys.exit(f"  previous_upgrade_toml {name}: malformed")
        open(f"{os.environ['S']}/{name}.hex", "w").write(value.lower())
    facts += [
        ("PREV", prev, NUMBER),
        ("PREV_L2_TX_HASH", previous["contracts_config"]["l2_upgrade_tx_hash"], WORD),
        ("PREV_SN_IMPL", previous["state_transition"]["server_notifier_implementation_addr"], ADDRESS),
        ("PREV_SN_ADMIN", previous["ctm_admin_calls"]["chain_admin"], ADDRESS),
        ("PREV_SN_ADMIN_OWNER", previous["ctm_admin_calls"]["chain_admin_owner"], ADDRESS),
    ]
if "emergency_salt" in env:
    facts.append(("EMERGENCY_SALT", env["emergency_salt"], WORD))
else:
    unset.append("EMERGENCY_SALT")
for name in unset:
    print(f"export {name}=''")
for name, value, pattern in facts:
    # str() keeps a bool or a float from passing as a number.
    if not re.fullmatch(pattern, str(value)):
        sys.exit(f"  {name}: malformed {value!r}")
    print(f"export {name}='{value}'")
PYINPUTS
# shellcheck disable=SC1091
. "$S/inputs.env"
# Mirror ERA_TEST_CREATE_CHAIN_ID (DefaultCTMUpgrade.s.sol) and TEST_CREATE_CHAIN_SALT (CTMUpgrade_v34_2Era.s.sol).
export TEST_CHAIN_ID=555 TEST_CREATE_CHAIN_SALT=5
# Any non-zero value: it only tells the node. protocol_ops chain set-upgrade-timestamp sends the real one.
export TS=1
# Mirror PATCH_UPGRADE_TIMESTAMP (CTMUpgrade_v34_2Era.s.sol): the guarded entry's timestamp.
export PATCH_UPGRADE_TIMESTAMP=1
# A diamond's revert for a selector no facet has: Error("F").
F_REVERT='reverted: F($|[^A-Za-z0-9_])'
# Mirror IProtocolUpgradeHandler.UpgradeState: None and Done.
UPGRADE_STATE_NONE=0 UPGRADE_STATE_DONE=6
TESTNET_LC=$(tr 'A-Z' 'a-z' <<< "$TESTNET")
MAX_UINT=$(python3 -c 'print((1 << 256) - 1)')
ZERO=0x0000000000000000000000000000000000000000
MULTICALL='multicall((address,uint256,bytes)[],bool)'

# The vendored artifacts the script deploys from and the chain hashes the adapter accepts, from the reviewed files.
# Large hex goes through files: Linux caps one argument at 128 KiB.
VENDOR=$WT/contracts/vendor/airbender-v3
python3 - "$VENDOR/verifier.json" "$VENDOR/setup.json" "$WT/contracts/state-transition/verifiers/EraAirbenderV3ChainHashes.sol" \
  <<'PYVENDOR' > "$S/vendor.env" || die "cannot read the vendored Airbender v3 artifacts"
import json, os, re, sys
verifier, setup = (json.load(open(p)) for p in sys.argv[1:3])
S = os.environ["S"]
for name, code in [("gkr_creation", verifier["creation_code"]), ("gkr_zeroed", verifier["runtime_code_immutables_zeroed"]),
                   ("setup_init", setup["contract"]["initcode"])]:
    if not re.fullmatch(r"0x([0-9a-fA-F]{2})+", code):
        sys.exit(f"  {name}: malformed")
    open(f"{S}/{name}.hex", "w").write(code.lower())
refs = {r["name"]: (r["start"], r["length"]) for r in verifier["immutable_references"]}
if sorted(refs) != ["finalPcWord", "setupData", "setupRuntimeHash", "verificationRegistry"] or any(l != 32 for _, l in refs.values()):
    sys.exit(f"  verifier.json immutable_references: {verifier['immutable_references']}")
json.dump(refs, open(f"{S}/immutables.json", "w"))
src = open(sys.argv[3]).read()
hashes = [re.search(rf"ERA_AIRBENDER_V3_CHAIN_HASH_{i} = (0x[0-9a-fA-F]{{64}});", src) for i in range(3)]
if not all(hashes):
    sys.exit("  EraAirbenderV3ChainHashes.sol: a chain hash is missing")
for i, m in enumerate(hashes):
    print(f"export SRC_CHAIN_HASH_{i}={m.group(1)}")
aggregated = [re.search(rf"ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_{i} = (0x[0-9a-fA-F]{{64}});", src) for i in range(3)]
if not all(aggregated):
    sys.exit("  EraAirbenderV3ChainHashes.sol: an aggregated chain hash is missing")
values = [m.group(1).lower() for m in hashes + aggregated]
if len(set(values)) != 6 or any(int(v, 16) == 0 for v in values):
    sys.exit("  EraAirbenderV3ChainHashes.sol: the six chain hashes must be non-zero and distinct")
for i, m in enumerate(aggregated):
    print(f"export SRC_AGG_CHAIN_HASH_{i}={m.group(1)}")
print(f"export DECLARED_GKR_CREATION_KECCAK={verifier['creation_code_keccak256']}")
print(f"export DECLARED_GKR_ZEROED_KECCAK={verifier['runtime_code_immutables_zeroed_keccak256']}")
print(f"export DECLARED_SETUP_INIT_KECCAK={setup['contract']['initcode_hash']}")
print(f"export VENDOR_SETUP_RUNTIME_HASH={setup['contract']['runtime_hash']}")
print(f"export VENDOR_FINAL_PC={int(setup['final_pc'])}")
PYVENDOR
# shellcheck disable=SC1091
. "$S/vendor.env"
echo "== The vendored Airbender v3 artifacts against the pins"
chk "verifier.json creation_code: keccak = the pin" "$(cast keccak "$(cat "$S/gkr_creation.hex")")" "$PIN_GKR_CREATION_KECCAK"
chk "verifier.json creation_code_keccak256 = the pin" "$DECLARED_GKR_CREATION_KECCAK" "$PIN_GKR_CREATION_KECCAK"
chk "verifier.json runtime_code_immutables_zeroed: keccak = the pin" "$(cast keccak "$(cat "$S/gkr_zeroed.hex")")" "$PIN_GKR_ZEROED_KECCAK"
chk "verifier.json runtime_code_immutables_zeroed_keccak256 = the pin" "$DECLARED_GKR_ZEROED_KECCAK" "$PIN_GKR_ZEROED_KECCAK"
chk "setup.json initcode: keccak = the pin" "$(cast keccak "$(cat "$S/setup_init.hex")")" "$PIN_SETUP_INIT_KECCAK"
chk "setup.json initcode_hash = the pin" "$DECLARED_SETUP_INIT_KECCAK" "$PIN_SETUP_INIT_KECCAK"
chk "setup.json runtime_hash = the pin" "$VENDOR_SETUP_RUNTIME_HASH" "$PIN_SETUP_RUNTIME_HASH"
chk "setup.json final_pc = the pin" "$VENDOR_FINAL_PC" "$PIN_FINAL_PC"
# The adapter's key, from the pins and the reviewed chain hashes: what the genesis must carry.
KEY_PREIMAGE=0x${PIN_GKR_CREATION_KECCAK#0x}${PIN_SETUP_RUNTIME_HASH#0x}$(printf '%08x' "$PIN_FINAL_PC")
for i in 0 1 2; do v=SRC_CHAIN_HASH_$i; KEY_PREIMAGE=$KEY_PREIMAGE${!v#0x}; done
for i in 0 1 2; do v=SRC_AGG_CHAIN_HASH_$i; KEY_PREIMAGE=$KEY_PREIMAGE${!v#0x}; done
chk "genesis Airbender key = keccak(creation keccak, setup runtime hash, final PC, chain hashes 0..2, aggregated 0..2)" \
  "$(cast keccak "$KEY_PREIMAGE")" "$VK_AIRBENDER"
[ "$FAILED" = "0" ] || die "the vendored artifacts, the pins and the genesis disagree"

# ---------------------------------------------------------------- the RPC
if [ -n "${L1_RPC_URL:-}" ]; then
  RPC=$L1_RPC_URL
else
  RPC=http://127.0.0.1:$PORT
  # Never fund or send to another session's anvil.
  if cast block-number --rpc-url "$RPC" >/dev/null 2>&1; then die "port $PORT is in use; set PORT"; fi
  anvil --fork-url "$L1_FORK_URL" ${FORK_BLOCK:+--fork-block-number "$FORK_BLOCK"} --port "$PORT" \
    --auto-impersonate --disable-block-gas-limit --silent > "$S/anvil.log" 2>&1 &
  ANVIL_PID=$!
  for _ in $(seq 1 60); do
    kill -0 "$ANVIL_PID" 2>/dev/null || break
    cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break
    sleep 1
  done
  kill -0 "$ANVIL_PID" 2>/dev/null || die "anvil exited (log: $S/anvil.log)"
fi
export RPC
echo "RPC block: $(cast block-number --rpc-url "$RPC")"
[ "$(cast chain-id --rpc-url "$RPC")" = "$L1_CHAIN_ID" ] || die "the RPC is not chain $L1_CHAIN_ID"
if [ "$PUBLISHED_ONLY" = "0" ]; then
  # Fork guard: everything below may fund accounts and send as their real owners.
  cast rpc anvil_nodeInfo --rpc-url "$RPC" > /dev/null 2>&1 || die "refusing to send: the RPC is not an Anvil fork"
  echo "fork: $(cast rpc web3_clientVersion --rpc-url "$RPC" | python3 "$S/unwrap.py")"
fi

# ---------------------------------------------------------------- facts from the chain
# fact NAME CAST_CALL_ARGS… — one read, exported; a failed read, a zero or a non-address stops the run.
fact() {
  local v
  v=$(call "${@:2}" 2> "$S/fact.err") || v=
  [[ $v =~ ^0x[0-9a-fA-F]{40}$ && ! $v =~ ^0x0{40}$ ]] || die "$1 unreadable (${v:-no answer}): cast call ${*:2}"
  export "$1=$v"
}
# word NAME CAST_CALL_ARGS… — the same for a bytes32.
word() {
  local v
  v=$(call "${@:2}" 2> "$S/fact.err") || v=
  [[ $v =~ ^0x[0-9a-fA-F]{64}$ ]] || die "$1 unreadable (${v:-no answer}): cast call ${*:2}"
  export "$1=$v"
}
# Stable across the upgrade, so --published-only reads them too.
if [ -n "$PREV" ] && [ "$(call "$CTM" 'protocolVersion()(uint256)' | first)" = "$PREV" ]; then
  die "the CTM is still on the previous version $PREV: run the previous upgrade's governance on the fork first"
fi
fact CAH "$BRIDGEHUB" 'chainAssetHandler()(address)'
fact SN "$CTM" 'serverNotifierAddress()(address)'
fact VT "$CTM" 'validatorTimelockPostV29()(address)'
fact OLD_VERIFIER "$CTM" 'protocolVersionVerifier(uint256)(address)' "$OLD"
fact OLD_BOOJUM "$OLD_VERIFIER" 'BOOJUM_VERIFIER()(address)'
word OLD_VK "$OLD_VERIFIER" 'verificationKeyHash()(bytes32)'
word OLD_VK_BOOJUM "$OLD_VERIFIER" 'verificationKeyHash(uint256)(bytes32)' 0
word OLD_VK_AIRBENDER "$OLD_VERIFIER" 'verificationKeyHash(uint256)(bytes32)' 2
OLD_PROOF_TYPE=$(call "$OLD_VERIFIER" 'acceptedProofType()(uint256)' | first) || OLD_PROOF_TYPE=
export OLD_PROOF_TYPE ERA_MULTI_PROOF_TYPE

# ---------------------------------------------------------------- 1. prepare
if [ -n "${ECOSYSTEM_TOML:-}" ] || [ "$PUBLISHED_ONLY" = "1" ]; then
  echo "using the prepared output at $OUT"
  [ -f "$OUT" ] || die "$OUT not found"
else
  # As protocol_ops does: a dry run, then only the deployer's transactions, sent impersonated with gas the fork
  # estimates (Sepolia charges far more per deployed byte than forge's simulation assumes). forge builds into a scratch
  # dir: the script deploys the CI build it reads from out/, which a local compile must not overwrite.
  FORGE_OUT=${FOUNDRY_OUT:-$S/forge/out}
  FORGE_CACHE=${FOUNDRY_CACHE_PATH:-$S/forge/cache}
  realpath_lc() { python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]).lower())' "$1"; }
  for d in "$FORGE_OUT" "$FORGE_CACHE"; do
    case "$(realpath_lc "$d")/" in "$(realpath_lc "$WT")/out/"* | "$(realpath_lc "$WT")/cache-forge/"*)
      die "FOUNDRY_OUT and FOUNDRY_CACHE_PATH must be outside l1-contracts/out and cache-forge: they hold the CI build" ;;
    esac
  done
  cast rpc anvil_setBalance "$DEPLOYER" 0x56BC75E2D63100000 --rpc-url "$RPC" > /dev/null
  mkdir -p "$(dirname "$OUT")"
  # Never assert against an output left over from an earlier run; only a broadcast log of this run counts.
  rm -f "$OUT"
  touch "$S/before-prepare"
  PREPARE_EXIT=0
  (cd "$WT" && FOUNDRY_OUT=$FORGE_OUT FOUNDRY_CACHE_PATH=$FORGE_CACHE forge script \
    deploy-scripts/upgrade/v34-era/CTMUpgrade_v34_2Era.s.sol:CTMUpgrade_v34_2Era \
    --sig 'prepare(string,string,string)' "/upgrade-envs/permanent-values/$UPGRADE_ENV.toml" \
    "/upgrade-envs/v0.34.2-era/$UPGRADE_ENV.toml" "$OUT_REL" \
    --rpc-url "$RPC" --sender "$DEPLOYER" > "$S/prepare.log" 2>&1) || PREPARE_EXIT=$?
  echo "prepare (dry run) exit: $PREPARE_EXIT"
  grep -E 'v34\.2:|Error|revert' "$S/prepare.log" | tail -8 || true
  [ "$PREPARE_EXIT" = "0" ] && [ -f "$OUT" ] || die "prepare did not produce an output (log: $S/prepare.log)"
  BROADCAST_LOG=$(find "$WT/broadcast/CTMUpgrade_v34_2Era.s.sol" -name 'prepare-latest.json' -newer "$S/before-prepare" | head -1)
  [ -n "$BROADCAST_LOG" ] || die "prepare wrote no transaction log"
  # Forge's deploys of the script's own deploy-scripts/ libraries never reach the bundle (protocol_ops drops them).
  python3 - "$BROADCAST_LOG" > "$S/deployer_txs.txt" <<'PYDRYRUN' || die "cannot read the transactions in $BROADCAST_LOG"
import json, sys
log = json.load(open(sys.argv[1]))
libs = {lib.rsplit(":", 1)[1].lower() for lib in log.get("libraries", []) if lib.startswith("deploy-scripts/")}
for t in log["transactions"]:
    if t.get("transactionType") == "CREATE2" and (t.get("contractAddress") or "").lower() in libs:
        continue
    x = t["transaction"]
    print(x.get("to") or "-", x.get("input") or x.get("data") or "0x", int(str(x.get("value") or "0x0"), 16))
PYDRYRUN
  FAILED_BEFORE=$FAILED
  N=0
  while read -r to data value <&3; do
    N=$((N + 1))
    [ "$value" = "0" ] || die "deployer transaction $N sends value $value"
    send "$DEPLOYER" "$to" "$data" "deployer transaction $N to $to (${data:0:10}…), impersonated"
    gas=$(python3 -c 'import json, sys; print(int(json.load(open(sys.argv[1]))["gasUsed"], 16))' "$S/receipt.json" 2> /dev/null) || gas=
    if [ -n "$gas" ] && [ "$gas" -le "$TX_GAS_CAP" ]; then
      echo "     gas used: $gas (cap $TX_GAS_CAP)"
    else
      fail "deployer transaction $N: gas used ${gas:-unreadable}, cap $TX_GAS_CAP"
    fi
  done 3< "$S/deployer_txs.txt"
  [ "$FAILED" = "$FAILED_BEFORE" ] || die "deployer transactions failed on the fork"
fi
export BROADCAST_LOG

# The output's addresses, used below only after step 2 or 3 has tied them to reviewed code.
python3 - <<'PYADDR' > "$S/addresses.env" || die "cannot read the addresses from $OUT"
import os, re, tomllib
out = tomllib.load(open(os.environ["OUT"], "rb"))
st = out["state_transition"]
for name, key in [("FFLONK", "verifier_fflonk_addr"), ("ADAPTER", "airbender_verifier_addr"),
                  ("GKR", "gkr_whir_verifier_addr"), ("SETUP", "gkr_whir_verifier_setup_data_addr"),
                  ("VERIFIER", "verifier_addr"), ("DEFAULT_UPGRADE", "default_upgrade_addr")]:
    if not re.fullmatch(r"0x[0-9a-fA-F]{40}", st.get(key, "")):
        raise SystemExit(f"  {key}: malformed {st.get(key)!r}")
    print(f"export {name}={st[key]}")
PYADDR
# shellcheck disable=SC1091
. "$S/addresses.env"

# ---------------------------------------------------------------- 2. CREATE2 provenance
echo "== CREATE2 provenance (deployer, salt, init code = reviewed bytecode + constructor args, nothing else)"
PREPARE_DIR=$(dirname "$OUT")/prepare
export PREPARE_DIR
PREPARE_DIR="$PREPARE_DIR" python3 - <<'PYPROVENANCE' || fail "CREATE2 provenance (see above)"
import json, os, subprocess
E = os.environ
S = E["S"]

def cast(*args):
    r = subprocess.run(["cast", *args], capture_output=True, text=True)
    if r.returncode:
        raise SystemExit(f"  FAIL cast {args[0]}: {r.stderr.strip()[:400]}")
    return r.stdout.strip()

failed = 0
def ok(name, cond, detail=""):
    global failed
    print(f"  {'OK  ' if cond else 'FAIL'} {name}{'' if cond or not detail else ': ' + detail}")
    failed += not cond

def skip(name):
    print(f"  SKIP {name}")
    with open(f"{E['S']}/provenance-skips", "a") as f:
        f.write(name + "\n")

create2 = lambda deployer, salt, init_hash: "0x" + cast("keccak", "0xff" + deployer[2:] + salt[2:] + init_hash[2:])[-40:]
addr = {k: E[k].lower() for k in ["SETUP", "ADAPTER", "GKR", "VERIFIER", "DEFAULT_UPGRADE"]}
gkr_creation = open(f"{S}/gkr_creation.hex").read().strip()
names = {"SETUP": "GkrWhirVerifierSetupData", "ADAPTER": "EraAirbenderV3Verifier", "VERIFIER": E["VERIFIER_NAME"],
         "DEFAULT_UPGRADE": "DefaultUpgrade"}
init_hash = {k: E["PIN_SETUP_INIT_KECCAK"] if k == "SETUP" else E[f"INIT_HASH_{k}"] for k in names}
init_hash = {k: v.lower() for k, v in init_hash.items()}
# Constructor args from reviewed inputs: the adapter's are the vendored GkrWhirVerifier creation code and the program
# values next to it and this deployment's setup data; the verifier's are the env's FFLONK verifier and the adapter.
args = {"SETUP": "", "DEFAULT_UPGRADE": "",
        "ADAPTER": cast("abi-encode", "f(bytes,address,bytes32,uint32)", gkr_creation, addr["SETUP"],
                        E["PIN_SETUP_RUNTIME_HASH"], E["PIN_FINAL_PC"])[2:],
        "VERIFIER": cast("abi-encode", "f(address,address)", E["BOOJUM_VERIFIER"], addr["ADAPTER"])[2:]}
factory, salt = E["FACTORY"].lower(), E["SALT"].lower()

# (sender, to, data, value). Forge also CREATE2-deploys the script's linked deploy-scripts/ libraries; protocol_ops
# drops those from the deploy bundle (common/forge/cast_transactions.rs), so they never reach the real chain.
txs, source = None, None
if E.get("BROADCAST_LOG"):
    log = json.load(open(E["BROADCAST_LOG"]))
    libs = {lib.rsplit(":", 1)[1].lower() for lib in log.get("libraries", []) if lib.startswith("deploy-scripts/")}
    txs = []
    for t in log["transactions"]:
        if t.get("transactionType") == "CREATE2" and (t.get("contractAddress") or "").lower() in libs:
            print(f"     skipped: forge's deploy of script library {t.get('contractName')} (not in the deploy bundle)")
            continue
        x = t["transaction"]
        txs.append((x["from"].lower(), (x.get("to") or "").lower(), (x.get("input") or x.get("data") or "0x").lower(),
                    int(str(x.get("value") or "0x0"), 16)))
    source = E["BROADCAST_LOG"]
elif os.path.isfile(E["PREPARE_DIR"] + "/manifest.json"):
    prepare = E["PREPARE_DIR"]
    txs = []
    for b in sorted(json.load(open(prepare + "/manifest.json"))["bundles"], key=lambda b: b["index"]):
        txs += [(b["target"].lower(), t["to"].lower(), t["data"].lower(), int(str(t.get("value") or "0"), 0))
                for t in json.load(open(f"{prepare}/{b['file']}"))["transactions"]]
    source = prepare

if txs is not None:
    print(f"     {len(txs)} deployer transactions from {source}")
    ok(f"exactly {len(names)} deployer transactions", len(txs) == len(names), f"{len(txs)}")
    senders = sorted({t[0] for t in txs})
    ok(f"one sender ({', '.join(senders)})", len(senders) == 1)
    if E.get("DEPLOYER"):
        ok("the sender is DEPLOYER", senders == [E["DEPLOYER"].lower()], f"{senders}")
    matched = {}
    for sender, to, data, value in txs:
        ok(f"{data[:10]} to the CREATE2 factory {factory}, no value", to == factory and value == 0, f"to {to}, value {value}")
        tx_salt, init = "0x" + data[2:66], data[66:]
        found = None
        for key in names:
            if key in matched or not init.endswith(args[key]):
                continue
            if cast("keccak", "0x" + init[: len(init) - len(args[key])]) == init_hash[key]:
                found = key
                break
        if not found:
            ok(f"init code ({len(init) // 2} bytes) is one of the reviewed contracts with its constructor args", False)
            continue
        matched[found] = True
        address = create2(factory, tx_salt, cast("keccak", "0x" + init))
        ok(f"{names[found]}: salt = the env's, CREATE2 address = the output's {addr[found]}",
           tx_salt == salt and address == addr[found], f"salt {tx_salt}, address {address}")
    missing = [names[k] for k in names if k not in matched]
    ok(f"each of the {len(names)} deployed exactly once", not missing, f"missing {missing}")
elif E["PUBLISHED_ONLY"] == "1":
    # No transactions at hand: the address follows from the reviewed init code. Contracts with constructor args need
    # a build's creation code.
    for key in names:
        prefix = None
        if not args[key]:
            ok(f"{names[key]} at CREATE2(factory, env salt, reviewed init code)",
               create2(factory, salt, init_hash[key]) == addr[key])
            continue
        artifact = f"{E['WT']}/out/{names[key]}.sol/{names[key]}.json"
        if os.path.isfile(artifact):
            prefix = json.load(open(artifact))["bytecode"]["object"].lower()
        if not prefix or cast("keccak", prefix) != init_hash[key]:
            skip(f"{names[key]}'s CREATE2 provenance (no prepare/ next to the output, no matching build in out/)")
            continue
        ok(f"{names[key]} at CREATE2(factory, env salt, reviewed creation code + constructor args)",
           create2(factory, salt, cast("keccak", prefix + args[key])) == addr[key])
else:
    ok("deployer transactions: prepare/manifest.json next to ECOSYSTEM_TOML", False)

# The adapter's constructor deploys GkrWhirVerifier with CREATE2, a zero salt and itself as the registry.
gkr_args = cast("abi-encode", "f(address,address,bytes32,uint32)", addr["ADAPTER"], addr["SETUP"],
                E["PIN_SETUP_RUNTIME_HASH"], E["PIN_FINAL_PC"])[2:]
ok("GkrWhirVerifier at CREATE2(adapter, 0, vendored creation code + (adapter, setup data, runtime hash, final PC))",
   create2(addr["ADAPTER"], "0x" + "00" * 32, cast("keccak", gkr_creation + gkr_args)) == addr["GKR"])
raise SystemExit(1 if failed else 0)
PYPROVENANCE
[ ! -f "$S/provenance-skips" ] || SKIPPED=$((SKIPPED + $(wc -l < "$S/provenance-skips")))

# ---------------------------------------------------------------- 3. deployed code and keys
echo "== Deployed code and keys"
code_of() { cast code "$1" --rpc-url "$RPC" 2>/dev/null || true; }
code=$(code_of "$SETUP")
chk "setup data $SETUP: runtime keccak = the pinned runtime hash" "$( [ "${#code}" -gt 2 ] && cast keccak "$code")" "$PIN_SETUP_RUNTIME_HASH"
code=$(code_of "$DEFAULT_UPGRADE")
chk "DefaultUpgrade $DEFAULT_UPGRADE: runtime keccak = AllContractsHashes.json" "$( [ "${#code}" -gt 2 ] && cast keccak "$code")" "$RUNTIME_HASH_DEFAULT_UPGRADE"
# Reused, not deployed: EraVerifierFflonk has no immutables, so its runtime hash identifies it.
chk "output verifier_fflonk_addr = the env's boojum_verifier" "$FFLONK" "$BOOJUM_VERIFIER"
code=$(code_of "$BOOJUM_VERIFIER")
chk "reused FFLONK verifier $BOOJUM_VERIFIER: runtime keccak = AllContractsHashes.json EraVerifierFflonk" \
  "$( [ "${#code}" -gt 2 ] && cast keccak "$code")" "$RUNTIME_HASH_FFLONK"
chk "reused FFLONK verifier: key = genesis FFLONK key" "$(call "$BOOJUM_VERIFIER" 'verificationKeyHash()(bytes32)')" "$VK_BOOJUM"
if [ "$(lc "$OLD_VK_BOOJUM")" = "$(lc "$VK_BOOJUM")" ]; then
  chk "the FFLONK key is the live one, so the reused verifier is the live one" "$BOOJUM_VERIFIER" "$OLD_BOOJUM"
fi

# GkrWhirVerifier: the vendored runtime once its four immutables are zeroed, and the immutables themselves.
cast code "$GKR" --rpc-url "$RPC" > "$S/gkr_code.hex" 2>/dev/null || : > "$S/gkr_code.hex"
python3 - "$S/gkr_code.hex" > "$S/gkr.txt" <<'PYGKR' || fail "GkrWhirVerifier code unreadable (see above)"
import json, os, sys
E = os.environ
code = bytes.fromhex(open(sys.argv[1]).read().strip()[2:])
if not code:
    sys.exit("  FAIL GkrWhirVerifier: no code")
refs = json.load(open(E["S"] + "/immutables.json"))
pc = int(E["PIN_FINAL_PC"])
word = lambda a: bytes(12) + bytes.fromhex(a[2:])
expected = {"verificationRegistry": word(E["ADAPTER"]), "setupData": word(E["SETUP"]),
            "setupRuntimeHash": bytes.fromhex(E["PIN_SETUP_RUNTIME_HASH"][2:]),
            # GkrWhirVerifier keeps the final PC as a little-endian u32 in the word's high bytes.
            "finalPcWord": pc.to_bytes(4, "little") + bytes(28)}
zeroed = bytearray(code)
for name, (start, length) in refs.items():
    print(name, "ok" if code[start:start + length] == expected[name] else "differs")
    zeroed[start:start + length] = bytes(length)
open(E["S"] + "/gkr_zeroed_onchain.hex", "w").write("0x" + zeroed.hex())
PYGKR
while read -r name verdict; do
  [ "$verdict" = "ok" ] && echo "  OK   GkrWhirVerifier immutable $name = the expected value" || fail "GkrWhirVerifier immutable $name differs"
done < "$S/gkr.txt"
[ "$(wc -l < "$S/gkr.txt")" -eq 4 ] || fail "GkrWhirVerifier: expected 4 immutables, read $(wc -l < "$S/gkr.txt")"
[ -s "$S/gkr_zeroed_onchain.hex" ] && chk "GkrWhirVerifier $GKR: runtime with immutables zeroed = vendored (keccak)" \
  "$(cast keccak "$(cat "$S/gkr_zeroed_onchain.hex")")" "$PIN_GKR_ZEROED_KECCAK"

code=$(code_of "$ADAPTER")
[ "${#code}" -gt 2 ] && echo "  OK   adapter $ADAPTER has code" || fail "adapter $ADAPTER: no code"
chk "adapter GKR_WHIR_VERIFIER = the output's" "$(call "$ADAPTER" 'GKR_WHIR_VERIFIER()(address)')" "$GKR"
for i in 0 1 2; do
  v=SRC_CHAIN_HASH_$i
  chk "adapter CHAIN_HASH_$i = EraAirbenderV3ChainHashes.sol" "$(call "$ADAPTER" "CHAIN_HASH_$i()(bytes32)")" "${!v}"
  v=SRC_AGG_CHAIN_HASH_$i
  chk "adapter AGGREGATED_CHAIN_HASH_$i = EraAirbenderV3ChainHashes.sol" \
    "$(call "$ADAPTER" "AGGREGATED_CHAIN_HASH_$i()(bytes32)")" "${!v}"
done
chk "adapter verificationKeyHash() = genesis Airbender key" "$(call "$ADAPTER" 'verificationKeyHash()(bytes32)')" "$VK_AIRBENDER"

code=$(code_of "$VERIFIER")
[ "${#code}" -gt 2 ] && echo "  OK   verifier $VERIFIER has code" || fail "verifier $VERIFIER: no code"
chk "verifier BOOJUM_VERIFIER = the reused FFLONK verifier" "$(call "$VERIFIER" 'BOOJUM_VERIFIER()(address)')" "$BOOJUM_VERIFIER"
chk "verifier AIRBENDER_VERIFIER = the adapter" "$(call "$VERIFIER" 'AIRBENDER_VERIFIER()(address)')" "$ADAPTER"
chk "verifier IS_TESTNET_VERIFIER = testnet_verifier" "$(call "$VERIFIER" 'IS_TESTNET_VERIFIER()(bool)')" "$TESTNET_LC"
chk "verifier supportedProofSystems = Boojum | Airbender" "$(call "$VERIFIER" 'supportedProofSystems()(uint8)')" $((BOOJUM_MASK | AIRBENDER_MASK))
chk "verifier acceptedProofType = $ERA_MULTI_PROOF_TYPE (v3 layout)" "$(call "$VERIFIER" 'acceptedProofType()(uint256)' | first)" "$ERA_MULTI_PROOF_TYPE"
chk "verifier verificationKeyHash() = genesis FFLONK key (what the node stores)" "$(call "$VERIFIER" 'verificationKeyHash()(bytes32)')" "$VK_BOOJUM"
chk "verifier verificationKeyHash(0) = genesis FFLONK key" "$(call "$VERIFIER" 'verificationKeyHash(uint256)(bytes32)' 0)" "$VK_BOOJUM"
chk "verifier verificationKeyHash(2) = genesis Airbender key" "$(call "$VERIFIER" 'verificationKeyHash(uint256)(bytes32)' 2)" "$VK_AIRBENDER"
chk "old verifier acceptedProofType = $ERA_V2_MULTI_PROOF_TYPE (the v2 layout this patch retires)" "$OLD_PROOF_TYPE" "$ERA_V2_MULTI_PROOF_TYPE"
differs "new Airbender key differs from the old verifier's" "$VK_AIRBENDER" "$OLD_VK_AIRBENDER"
if [ "$TESTNET_LC" = "false" ]; then
  # The testnet verifier accepts an empty proof; the production one checks the layout first.
  reverts "verifier.verify with an empty proof reverts with InvalidProofFormat (production verifier)" "$ANYONE" "$VERIFIER" \
    "$(cast calldata 'verify(uint256[],uint256[])' '[]' '[]')" 'InvalidProofFormat()'
fi

echo "== Upstream's v3 fixture proof, sent to the new GkrWhirVerifier"
# 109 KB of calldata: built into request files and posted by curl, never passed as an argument.
FIXTURE=$WT/test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex
cat > "$S/v3req.py" <<'PYV3REQ'
# v3req.py PROOF_HEX_FILE TO FROM [FLIP] — the eth_call request sending the proof as the whole calldata, as a prover
# sends it to GkrWhirVerifier; FLIP=1 flips the lowest bit of its middle byte (#2760's tampered-proof test).
import json, os, re, sys
path, to, sender = sys.argv[1:4]
data = open(path).read().strip().removeprefix("0x")
if not re.fullmatch(r"([0-9a-fA-F]{2})+", data):
    sys.exit("proof: not hex")
proof = bytearray.fromhex(data)
if sys.argv[4:] == ["1"]:
    proof[len(proof) // 2] ^= 1
# EIP-7825's cap: a real submission must fit it too.
tx = {"from": sender, "to": to, "data": "0x" + proof.hex(), "gas": hex(int(os.environ["TX_GAS_CAP"]))}
print(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_call", "params": [tx, "latest"]}))
PYV3REQ
cat > "$S/revert.py" <<'PYREVERT'
# revert.py RESPONSE — "revert <data>" for a reverted eth_call (data 0x when none), else what came back.
import json, sys
r = json.load(open(sys.argv[1]))
if "result" in r:
    sys.exit(f"no revert: returned {r['result'][:80]}")
error = r.get("error") or {}
data = error.get("data")
data = data.get("data") if isinstance(data, dict) else data
if data is None and "revert" not in str(error.get("message", "")).lower():
    sys.exit(f"failed without a revert: {json.dumps(error)[:200]}")
print(f"revert {data or '0x'}")
PYREVERT
# fixture_revert FROM TO [FLIP] — the fixture's revert data, or why there is none.
fixture_revert() {
  python3 "$S/v3req.py" "$FIXTURE" "$2" "$1" "${3:-0}" > "$S/fixture_request.json" || { echo "request not built"; return 1; }
  curl -sS --max-time 120 -H 'Content-Type: application/json' --data-binary "@$S/fixture_request.json" "$RPC" \
    > "$S/fixture_response.json" 2> "$S/fixture.err" || { echo "post: $(head -c 200 "$S/fixture.err")"; return 1; }
  python3 "$S/revert.py" "$S/fixture_response.json" 2>&1
}
# GkrWhirVerifier passes markVerified's revert data through, so a verified fixture ends in exactly the adapter's error.
EXPECTED_UNACCEPTED=$(cast sig 'UnacceptedChainHash(bytes32)')${FIXTURE_CHAIN_HASH#0x}
got=$(fixture_revert "$ANYONE" "$GKR") || got="no revert data: $got"
chk "the fixture sent to GkrWhirVerifier from anyone: verified, then UnacceptedChainHash(its chain hash) from markVerified" \
  "${got#revert }" "$EXPECTED_UNACCEPTED"
# GkrWhirVerifier may refuse a bad proof by a revert or by another EVM error (out of gas, an invalid opcode): either
# passes. A success, the adapter's error, or a provider error (rate limit, timeout, a fork's failed fetch) doesn't.
got=$(fixture_revert "$ANYONE" "$GKR" 1) || got="no revert data: $got"
got_lc=$(tr '[:upper:]' '[:lower:]' <<< "$got")
if { [[ $got == revert* ]] && [ "$(lc "${got#revert }")" != "$(lc "$EXPECTED_UNACCEPTED")" ]; } \
  || { [[ $got == "no revert data: failed without a revert: "* ]] \
    && [[ $got_lc == *"evm error"* || $got_lc == *"out of gas"* ]] && [[ $got_lc != *database* ]]; }; then
  echo "  OK   the fixture with one bit flipped is refused by GkrWhirVerifier itself (${got:0:120})"
else
  fail "the fixture with one bit flipped: expected a failure other than UnacceptedChainHash, got ${got:0:120}"
fi
reverts "adapter.markVerified from anyone but GkrWhirVerifier reverts with Unauthorized" "$ANYONE" "$ADAPTER" \
  "$(cast calldata 'markVerified(bytes32,bytes32)' "$FIXTURE_PUBLIC_INPUT" "$SRC_CHAIN_HASH_0")" 'Unauthorized(address)'
chk "adapter: the fixture's public input is not recorded" "$(call "$ADAPTER" 'isVerified(bytes32)(bool)' "$FIXTURE_PUBLIC_INPUT")" false

if [ "$PUBLISHED_ONLY" = "1" ]; then
  echo
  NOTE=
  [ "$SKIPPED" = "0" ] || NOTE=" ($SKIPPED skipped)"
  if [ "$FAILED" = "0" ]; then echo "PUBLICATION CHECK PASSED$NOTE"; DONE=1; exit 0; fi
  echo "PUBLICATION CHECK FAILED ($FAILED)"; DONE=1; exit 1
fi

# ---------------------------------------------------------------- facts for the fork flow
fact PUH "$CTM" 'owner()(address)'
fact BH_ADMIN "$BRIDGEHUB" 'admin()(address)'
word INITIAL_CUT_HASH "$CTM" 'initialCutHash()(bytes32)'
word FDD_HASH "$CTM" 'initialForceDeploymentHash()(bytes32)'
UPGRADER_ROLE=$(cast keccak UPGRADER_ROLE)
REVERTER_ROLE=$(cast keccak REVERTER_ROLE)
# $S/prev_chains.txt: the chains on the previous version, which take the previous upgrade first.
: > "$S/chains.txt"
: > "$S/prev_chains.txt"
for id in $CHAIN_IDS; do
  fact DIAMOND "$CTM" 'getZKChain(uint256)(address)' "$id"
  fact CHAIN_ADMIN "$CTM" 'getChainAdmin(uint256)(address)' "$id"
  fact CHAIN_ADMIN_OWNER "$CHAIN_ADMIN" 'owner()(address)'
  n=$(call "$VT" 'getRoleMemberCount(address,bytes32)(uint256)' "$DIAMOND" "$UPGRADER_ROLE" | first) || n=
  case "$n" in '' | *[!0-9]*) die "chain $id: UPGRADER_ROLE member count unreadable" ;; 0) UPGRADER=$ZERO ;;
    *) fact UPGRADER "$VT" 'getRoleMember(address,bytes32,uint256)(address)' "$DIAMOND" "$UPGRADER_ROLE" 0 ;; esac
  echo "$id $DIAMOND $CHAIN_ADMIN $CHAIN_ADMIN_OWNER $UPGRADER" >> "$S/chains.txt"
  if [ -n "$PREV" ] && [ "$(call "$DIAMOND" 'getProtocolVersion()(uint256)' | first)" = "$PREV" ]; then
    echo "$id" >> "$S/prev_chains.txt"
  fi
done
on_prev() { grep -qx "$1" "$S/prev_chains.txt"; }
FIRST_ID=${CHAIN_IDS%% *}
word BASE_TOKEN "$BRIDGEHUB" 'baseTokenAssetId(uint256)(bytes32)' "$FIRST_ID"
export PUH BH_ADMIN INITIAL_CUT_HASH FDD_HASH BASE_TOKEN MAX_UINT
if [ -s "$S/prev_chains.txt" ]; then
  fact PREV_VERIFIER "$CTM" 'protocolVersionVerifier(uint256)(address)' "$PREV"
  PREV_CUT_HASH=$(cast keccak "$(cat "$S/prev_cut.hex")")
fi
if [ -n "$EMERGENCY_SALT" ]; then
  fact BOARD "$PUH" 'emergencyUpgradeBoard()(address)'
  fact SC "$BOARD" 'SECURITY_COUNCIL()(address)'
  fact ZKF "$BOARD" 'ZK_FOUNDATION_SAFE()(address)'
  export BOARD SC ZKF
fi

if [ -n "$PREV" ]; then
  echo "== Prerequisite: the previous upgrade's ServerNotifier implementation"
  # EIP-1967's implementation slot.
  SN_IMPL=$(cast storage "$SN" 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc --rpc-url "$RPC")
  SN_IMPL=0x${SN_IMPL: -40}
  if [ "$(lc "$SN_IMPL")" = "$(lc "$PREV_SN_IMPL")" ]; then
    echo "  OK   the ServerNotifier is already on $PREV_SN_IMPL"
  else
    # On mainnet this is the previous upgrade's own runbook; the fallbacks below need notifyProofSystemStatus.
    chk "previous upgrade's ctm_admin_calls.chain_admin = the CTM's admin()" "$(call "$CTM" 'admin()(address)')" "$PREV_SN_ADMIN"
    chk "its chain_admin_owner = that ChainAdmin's owner()" "$(call "$PREV_SN_ADMIN" 'owner()(address)')" "$PREV_SN_ADMIN_OWNER"
    calls=$(cast abi-decode --input 'f((address,uint256,bytes)[])' "$(cat "$S/prev_sn_calls.hex")" | tr -d ' ')
    cast rpc anvil_setBalance "$PREV_SN_ADMIN_OWNER" 0x56BC75E2D63100000 --rpc-url "$RPC" > /dev/null
    send "$PREV_SN_ADMIN_OWNER" "$PREV_SN_ADMIN" "$(cast calldata "$MULTICALL" "$calls" true)" \
      "PREREQUISITE, not this upgrade's: the previous upgrade's server_notifier_upgrade (ServerNotifier $SN_IMPL -> $PREV_SN_IMPL), from $PREV_SN_ADMIN_OWNER"
    SN_IMPL=$(cast storage "$SN" 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc --rpc-url "$RPC")
    chk "ServerNotifier implementation = the previous upgrade's" "0x${SN_IMPL: -40}" "$PREV_SN_IMPL"
  fi
fi

echo "== The inputs against the chain"
FAILED_BEFORE=$FAILED
chk "PUH: the CTM's owner() = the bridgehub's owner()" "$(call "$BRIDGEHUB" 'owner()(address)')" "$PUH"
chk "the CTM's BRIDGE_HUB() = bridgehub_proxy_addr" "$(call "$CTM" 'BRIDGE_HUB()(address)')" "$BRIDGEHUB"
chk "CTM protocolVersion = old" "$(call "$CTM" 'protocolVersion()(uint256)' | first)" "$OLD"
chk "CTM upgradeCutHash(old) = 0: no upgrade registered yet" "$(call "$CTM" 'upgradeCutHash(uint256)(bytes32)' "$OLD")" \
  0x0000000000000000000000000000000000000000000000000000000000000000
chk "CTM protocolVersionVerifier(new) = 0: no verifier registered yet" "$(call "$CTM" 'protocolVersionVerifier(uint256)(address)' "$NEW")" "$ZERO"
chk "old verifier IS_TESTNET_VERIFIER = testnet_verifier" "$(call "$OLD_VERIFIER" 'IS_TESTNET_VERIFIER()(bool)')" "$TESTNET_LC"
if [ -s "$S/prev_chains.txt" ]; then
  chk "CTM upgradeCutHash(previous) = keccak(previous_upgrade_toml's chain_upgrade_diamond_cut)" \
    "$(call "$CTM" 'upgradeCutHash(uint256)(bytes32)' "$PREV")" "$PREV_CUT_HASH"
fi
while read -r id diamond admin owner upgrader <&3; do
  chk "chain $id: the bridgehub's chainTypeManager = the CTM" "$(call "$BRIDGEHUB" 'chainTypeManager(uint256)(address)' "$id")" "$CTM"
  if on_prev "$id"; then
    echo "     chain $id is on the previous version $PREV: it takes the previous upgrade first"
    chk "chain $id: verifier = the previous version's" "$(call "$diamond" 'getVerifier()(address)')" "$PREV_VERIFIER"
    chk "chain $id: no pending L2 upgrade transaction" "$(call "$diamond" 'getL2SystemContractsUpgradeTxHash()(bytes32)')" \
      0x0000000000000000000000000000000000000000000000000000000000000000
  else
    chk "chain $id: protocol version = old" "$(call "$diamond" 'getProtocolVersion()(uint256)' | first)" "$OLD"
    chk "chain $id: verifier = the old version's" "$(call "$diamond" 'getVerifier()(address)')" "$OLD_VERIFIER"
  fi
  chk "chain $id: settles on L1" "$(call "$diamond" 'getSettlementLayer()(address)')" "$ZERO"
  if on_prev "$id"; then
    echo "     chain $id: diamond $diamond, ChainAdmin $admin (owner $owner), UPGRADER_ROLE holder $upgrader"
  else
    echo "     chain $id: diamond $diamond, ChainAdmin $admin (owner $owner), UPGRADER_ROLE holder $upgrader," \
      "disabledProofSystems $(call "$diamond" 'disabledProofSystems()((bool,bool))')"
  fi
done 3< "$S/chains.txt"
[ "$FAILED" = "$FAILED_BEFORE" ] || die "the inputs differ from the chain"

# ---------------------------------------------------------------- 4. the output, decoded
# Only what step 5 can't show on its own: the cut, the exact governance calls, the test calls' arguments and the keys
# people read. Also builds each chain's calls as `protocol_ops chain set-upgrade-timestamp` and `chain upgrade` do;
# the output has none. Writes $S/stage{0,1,2}.txt, $S/chain_<id>.env and $S/test_create_chain.txt.
python3 - <<'PYSTATIC' || fail "decoded output (see above)"
import json, os, subprocess, tomllib, traceback
E = os.environ

def cast(*args):
    r = subprocess.run(["cast", *args], capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(f"cast {args[0]}: {r.stderr.strip()[:400]}")
    return r.stdout.strip()

def cast_json(*args):
    v = json.loads(cast(*args))
    # cast >= 1.8 wraps --json output in {"schema_version", "success", "data"}.
    return v["data"] if isinstance(v, dict) and "schema_version" in v else v

def num(x):
    try:
        return int(str(x), 0)
    except ValueError:
        return None

CUT = "((address,uint8,bool,bytes4[])[],address,bytes)"
L2TX = "(uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256[4],bytes,bytes,uint256[],bytes,bytes)"
PU = f"({L2TX},bytes32,bytes32,bytes32,address,(bytes32,bytes32,bytes32),bytes,bytes,uint256,uint256)"
CALLS = "(address,uint256,bytes)[]"
MULTICALL = "multicall((address,uint256,bytes)[],bool)"
UPGRADE_CHAIN = f"upgradeChainFromVersion(address,uint256,{CUT})"
CREATE = "createNewChain(uint256,address,bytes32,uint256,address,bytes,bytes[])"
ZERO, Z32 = "0x" + "00" * 20, "0x" + "00" * 32
calldata = lambda s, *args: cast("calldata", s, *args)
calls_of = lambda data: [[c[0], num(c[1]), c[2]] for c in cast_json("abi-decode", "--json", "--input", f"f({CALLS})", data)[0]]

def norm(v):
    if isinstance(v, str):
        return v.lower()
    if isinstance(v, (list, tuple)):
        return [norm(x) for x in v]
    return v

def short(v):
    text = v if isinstance(v, str) else json.dumps(v)
    return text if len(text) <= 160 else f"{text[:80]}…({len(text)} chars)…{text[-40:]}"

def where(got, expected):
    """The differing elements, and for strings the first differing character."""
    if isinstance(got, list) and isinstance(expected, list) and len(got) == len(expected):
        return "; ".join(f"[{i}] {where(g, e)}" for i, (g, e) in enumerate(zip(got, expected)) if g != e)
    if isinstance(got, str) and isinstance(expected, str):
        i = next((k for k, (a, b) in enumerate(zip(got, expected)) if a != b), min(len(got), len(expected)))
        return f"from char {i}: expected …{expected[max(0, i - 8):i + 32]}…, got …{got[max(0, i - 8):i + 32]}…"
    return f"expected {short(expected)}, got {short(got)}"

failed = 0
def check(name, got, expected):
    global failed
    got, expected = norm(got), norm(expected)
    if got == expected:
        print(f"  OK   {name}")
        return
    failed += 1
    print(f"  FAIL {name}: {where(got, expected)}")

def section(title, body):
    """A section that can't run (missing key, undecodable value) is one failure, not the end of the step."""
    global failed
    print(f"== {title}")
    try:
        body()
    except Exception as e:
        failed += 1
        print(f"  FAIL {title}: {type(e).__name__}: {e}")
        traceback.print_exc(limit=1)

eco = tomllib.load(open(E["OUT"], "rb"))
get = lambda table, key: eco.get(table, {}).get(key)
chains = [line.split() for line in open(E["S"] + "/chains.txt")]
# The cut createNewPatchUpgrade builds on chain: no facets, DefaultUpgrade, upgrade(emptyProposedUpgrade(new)).
empty_tx = "(0,0,0,0,0,0,0,0,0,0,[0,0,0,0],0x,0x,[],0x,0x)"
proposed = f"({empty_tx},{Z32},{Z32},{Z32},{ZERO},({Z32},{Z32},{Z32}),0x,0x,0,{num(E['NEW'])})"
cut = f"([],{E['DEFAULT_UPGRADE']},{calldata(f'upgrade({PU})', proposed)})"
expected_cut = cast("abi-encode", f"f({CUT})", cut)
cut_hash = cast("keccak", expected_cut)
open(E["S"] + "/expected.env", "w").write(f"export EXP_CUT_HASH={cut_hash}\nexport EXP_CUT_DATA={expected_cut}\n")

def the_cut():
    check("upgrade_cut_data = ([], DefaultUpgrade, upgrade(emptyProposedUpgrade(new)))", get("contracts_config", "upgrade_cut_data"), expected_cut)
    check("upgrade_cut_hash = its keccak", get("contracts_config", "upgrade_cut_hash"), cut_hash)

def expected_stages():
    pause, unpause = calldata("pauseMigration()"), calldata("unpauseMigration()")
    patch = calldata("createNewPatchUpgrade(uint256,uint256,uint256,address,address)", E["OLD"], E["MAX_UINT"], E["NEW"],
                     E["VERIFIER"], E["DEFAULT_UPGRADE"])
    return [[[E["CAH"], 0, pause]], [[E["CAH"], 0, pause], [E["CTM"], 0, patch]], [[E["CAH"], 0, unpause]]]

def governance():
    stages = {s: calls_of(get("governance_calls", f"stage{s}_calls")) for s in range(3)}
    for s in range(3):
        open(E["S"] + f"/stage{s}.txt", "w").write("".join(f"{c[0]} {c[2]}\n" for c in stages[s]))
    expected = expected_stages()
    check("createNewPatchUpgrade selector", expected[1][1][2][:10], "0x81a8e48e")
    check("stage 0 = [ChainAssetHandler.pauseMigration()]", stages[0], expected[0])
    check("stage 1 = [ChainAssetHandler.pauseMigration(), CTM.createNewPatchUpgrade(old, 2^256-1, new, verifier, DefaultUpgrade)]",
          stages[1], expected[1])
    check("stage 2 = [ChainAssetHandler.unpauseMigration()]", stages[2], expected[2])

def test_calls():
    # The creation params themselves are checked on the fork: createNewChain reverts unless they hash to the CTM's.
    create = calls_of(get("test_upgrade_calls", "test_create_chain_era"))
    check("test_create_chain_era is one call to the bridgehub, no value", [[c[0], c[1], c[2][:10]] for c in create],
          [[E["BRIDGEHUB"], 0, cast("sig", CREATE)]])
    args = cast_json("calldata-decode", "--json", CREATE, create[0][2])
    check(f"test_create_chain_era: createNewChain({E['TEST_CHAIN_ID']}, CTM, chain {chains[0][0]}'s base token, salt "
          f"{E['TEST_CREATE_CHAIN_SALT']}, bridgehub admin, …, []), from the bridgehub admin",
          [num(args[0]), args[1], args[2], num(args[3]), args[4], args[6], get("test_upgrade_calls", "test_create_chain_era_caller")],
          [num(E["TEST_CHAIN_ID"]), E["CTM"], E["BASE_TOKEN"], num(E["TEST_CREATE_CHAIN_SALT"]), E["BH_ADMIN"], [], E["BH_ADMIN"]])
    open(E["S"] + "/test_create_chain.txt", "w").write(f"{create[0][0]} {create[0][2]}\n")
    cid, diamond, admin = chains[0][:3]
    check(f"test_upgrade_chain_era = [chain {cid}.upgradeChainFromVersion(diamond, old, cut)], from its ChainAdmin",
          [calls_of(get("test_upgrade_calls", "test_upgrade_chain_era")), get("test_upgrade_calls", "test_upgrade_chain_era_caller")],
          [[[diamond, 0, calldata(UPGRADE_CHAIN, diamond, E["OLD"], cut)]], admin])

def other_keys():
    keys = [
        ("contracts_config", "old_protocol_version", num, E["OLD"]), ("contracts_config", "new_protocol_version", num, E["NEW"]),
        ("contracts_config", "old_protocol_version_deadline", num, E["MAX_UINT"]),
        ("contracts_config", "chain_type_manager", str, E["CTM"]), ("state_transition", "chain_type_manager_proxy", str, E["CTM"]),
        ("contracts_config", "old_verifier", str, E["OLD_VERIFIER"]), ("contracts_config", "old_verifier_vk_hash", str, E["OLD_VK"]),
        ("contracts_config", "old_accepted_proof_type", num, E["OLD_PROOF_TYPE"]),
        ("contracts_config", "old_boojum_vk_hash", str, E["OLD_VK_BOOJUM"]),
        ("contracts_config", "old_airbender_vk_hash", str, E["OLD_VK_AIRBENDER"]),
        ("contracts_config", "verifier", str, E["VERIFIER"]), ("contracts_config", "verifier_vk_hash", str, E["VK_BOOJUM"]),
        ("contracts_config", "accepted_proof_type", num, E["ERA_MULTI_PROOF_TYPE"]),
        ("contracts_config", "boojum_vk_hash", str, E["VK_BOOJUM"]), ("contracts_config", "airbender_vk_hash", str, E["VK_AIRBENDER"]),
        ("state_transition", "verifier_fflonk_addr", str, E["BOOJUM_VERIFIER"]),
        ("deployed_addresses", "chain_asset_handler_addr", str, E["CAH"]),
        ("deployed_addresses", "server_notifier_proxy_addr", str, E["SN"]),
        ("deployed_addresses", "validator_timelock_addr", str, E["VT"]),
        ("contracts", "create2_factory_addr", str, E["FACTORY"]), ("contracts", "create2_factory_salt", str, E["SALT"]),
    ]
    bad = [f"{t}.{k}" for t, k, kind, want in keys
           if get(t, k) is None or norm(num(get(t, k)) if kind is num else str(get(t, k))) != norm(num(want) if kind is num else want)]
    check(f"the {len(keys)} other output keys = the env's, the chain's and the genesis' (mismatches listed)", bad, [])
    # The patch upgrades no validator: an output from the validator-upgrade version must not pass for this one.
    stale = [("contracts_config", k) for k in ["validators_proxy_admin", "old_validator_timelock_implementation",
                                                "era_multisig_validators", "old_era_multisig_validator_implementations"]]
    stale += [("state_transition", k) for k in ["validator_timelock_addr", "validator_timelock_implementation_addr",
                                                "era_multisig_validator_implementation_addr"]]
    check("no validator-upgrade keys", [f"{t}.{k}" for t, k in stale if get(t, k) is not None], [])

prev_ids = [line.strip() for line in open(E["S"] + "/prev_chains.txt") if line.strip()]
multicall = lambda calls: calldata(MULTICALL, "[" + ",".join(f"({t},0,{d})" for t, d in calls) + "]", "true")

def chain_admin_txs(cid, diamond):
    """[chain_upgrades.<id>]'s entries in order: (key, simulator tag, ChainAdmin.multicall calldata)."""
    notify = lambda airbender_off: calldata("notifyProofSystemStatus(uint256,(bool,bool))", cid, f"(false,{airbender_off})")
    airbender = lambda enabled: calldata("setProofSystemStatus(uint8,bool)", E["AIRBENDER"], enabled)
    guard = calldata("disabledProofSystems()")
    timestamp = calldata("setUpgradeTimestamp(uint256,uint256)", cid, E["PATCH_UPGRADE_TIMESTAMP"])
    return [
        ("guarded_v0_34_2_timestamp", "timestamp", multicall([(diamond, guard), (E["SN"], timestamp)])),
        ("boojum_only_fallback_notify", "boojum-only", multicall([(E["SN"], notify("true"))])),
        ("boojum_only_fallback_disable", "boojum-only", multicall([(diamond, airbender("false"))])),
        ("airbender_reenable_notify", "airbender-reenable", multicall([(E["SN"], notify("false"))])),
        ("airbender_reenable", "airbender-reenable", multicall([(diamond, airbender("true"))])),
    ]

def previous_cut_literal():
    """previous_upgrade_toml's cut as a cast literal; re-encoding it must give the same bytes."""
    data = open(E["S"] + "/prev_cut.hex").read().strip()
    facets, init, init_data = cast_json("abi-decode", "--json", "--input", f"f({CUT})", data)[0]
    flag = lambda v: str(v).lower()
    literal = "([" + ",".join(f"({f[0]},{num(f[1])},{flag(f[2])},[{','.join(f[3])}])" for f in facets) + f"],{init},{init_data})"
    if cast("abi-encode", f"f({CUT})", literal).lower() != data:
        raise RuntimeError("previous_upgrade_toml's cut does not round-trip through cast")
    return literal

def chain_calls():
    prev_cut = previous_cut_literal() if prev_ids else None
    for cid, diamond, admin, owner, upgrader in chains:
        notify = f"[({E['SN']},0,{calldata('setUpgradeTimestamp(uint256,uint256)', cid, E['TS'])})]"
        inner = calldata(UPGRADE_CHAIN, diamond, E["OLD"], cut)
        sends = {
            "LEGACY_TS_CALLDATA": calldata("setUpgradeTimestamp(uint256,uint256)", E["NEW"], E["TS"]),
            "SN_TS_CALLDATA": calldata(MULTICALL, notify, "true"),
            "VT_CALLDATA": inner,
            "CA_CALLDATA": calldata(MULTICALL, f"[({diamond},0,{inner})]", "true"),
        }
        if cid in prev_ids:
            # Hop 1, the previous upgrade's: its timestamp, as protocol_ops chain set-upgrade-timestamp builds it, and
            # its cut.
            hop1 = calldata(UPGRADE_CHAIN, diamond, E["PREV"], prev_cut)
            sends["PREV_LEGACY_TS_CALLDATA"] = calldata("setUpgradeTimestamp(uint256,uint256)", E["OLD"], E["TS"])
            sends["HOP1_CALLDATA"] = hop1
            sends["HOP1_CA_CALLDATA"] = multicall([(diamond, hop1)])
            names = {"guarded_v0_34_2_timestamp": "GUARDED_CALLDATA", "boojum_only_fallback_notify": "FB_NOTIFY_OFF_CALLDATA",
                     "boojum_only_fallback_disable": "FB_DISABLE_CALLDATA", "airbender_reenable_notify": "FB_NOTIFY_ON_CALLDATA",
                     "airbender_reenable": "FB_ENABLE_CALLDATA"}
            sends.update({names[key]: data for key, _, data in chain_admin_txs(cid, diamond)})
        # Built here from cast's output, never copied from the output being checked: bash sources this file.
        open(E["S"] + f"/chain_{cid}.env", "w").write("".join(f"{k}={v}\n" for k, v in sends.items()))
        print(f"  OK   chain {cid}: calls built")

def chain_upgrade_entries():
    table = eco.get("chain_upgrades", {})
    check("[chain_upgrades] has exactly the chains on the previous version", sorted(table), sorted(prev_ids))
    network = {"1": "mainnet", "11155111": "sepolia"}.get(E["L1_CHAIN_ID"])
    for cid, diamond, admin, owner, upgrader in chains:
        if cid not in prev_ids:
            continue
        expected = chain_admin_txs(cid, diamond)
        entries = table.get(cid, {})
        check(f"chain {cid}: the five entries", sorted(entries), sorted(key for key, _, _ in expected))
        for key, _, data in expected:
            e = entries.get(key, {})
            check(f"chain {cid} {key}: ChainAdmin.multicall(…) from its owner, data built here",
                  [e.get("target"), e.get("sender"), e.get("data")], [admin, owner, data])
            check(f"chain {cid} {key}: has a description", bool(e.get("description")), True)
        # The runbook input the script writes next to the output. The generate run uploads it; a deploy bundle has none.
        path = os.path.join(os.path.dirname(E["OUT"]), "sim-inputs", f"chain-{cid}-txs.json")
        if not os.path.isfile(path):
            print(f"  SKIP chain {cid}: no {path} next to the output")
            with open(E["S"] + "/static-skips", "a") as f:
                f.write(path + "\n")
            continue
        txs = json.load(open(path))
        check(f"chain {cid}: {os.path.basename(path)} = the entries in order, each tagged, from the owner to the ChainAdmin",
              [[t.get("description"), t.get("network"), t.get("from"), t.get("to"), t.get("data"), t.get("tag")] for t in txs],
              [[entries.get(key, {}).get("description"), network, owner, admin, data, tag] for key, tag, data in expected])
        check(f"chain {cid}: {os.path.basename(path)} has no other fields (no value, no storage rewrites)",
              sorted({k for t in txs for k in t}), sorted(["description", "network", "from", "to", "data", "tag"]))

def rpc_call(to, sig, *args):
    return cast("call", to, sig, *args, "--rpc-url", E["RPC"])

def emergency_proposal():
    p = eco.get("emergency_proposal", {})
    calls = sum(expected_stages(), [])
    check("calls = stage 0 ‖ stage 1 ‖ stage 2", calls_of(p.get("calls")), calls)
    literal = "[" + ",".join(f"({t},{v},{d})" for t, v, d in calls) + "]"
    proposal = f"({literal},{E['BOARD']},{E['EMERGENCY_SALT']})"
    pid = cast("keccak", cast("abi-encode", "f(((address,uint256,bytes)[],address,bytes32))", proposal))
    k = lambda text: cast("keccak", text)
    domain = k(cast("abi-encode", "f(bytes32,bytes32,bytes32,uint256,address)",
                    k("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                    k("EmergencyUpgradeBoard"), k("1"), E["L1_CHAIN_ID"], E["BOARD"]))
    digest = lambda typehash: k("0x1901" + domain[2:] + k(cast("abi-encode", "f(bytes32,bytes32)", k(typehash), pid))[2:])
    sc_digest = digest("ExecuteEmergencyUpgradeSecurityCouncil(bytes32 id)")
    zkf_digest = digest("ExecuteEmergencyUpgradeZKFoundation(bytes32 id)")
    threshold = num(rpc_call(E["SC"], "EIP1271_THRESHOLD()(uint256)").split()[0])
    check("[emergency_proposal]: handler, executor (the PUH's Board), salt, id, domain, Council, its threshold, digests, "
          "ZK Foundation Safe",
          [p.get("protocol_upgrade_handler"), p.get("executor"), p.get("salt"), p.get("proposal_id"), p.get("domain_separator"),
           p.get("security_council"), num(p.get("security_council_threshold")), p.get("security_council_digest"),
           p.get("zk_foundation_safe"), p.get("zk_foundation_digest")],
          [E["PUH"], E["BOARD"], E["EMERGENCY_SALT"], pid, domain, E["SC"], threshold, sc_digest, E["ZKF"], zkf_digest])
    members = []
    while True:
        r = subprocess.run(["cast", "call", E["SC"], "members(uint256)(address)", str(len(members)), "--rpc-url", E["RPC"]],
                           capture_output=True, text=True)
        if r.returncode:
            break
        members.append(r.stdout.strip())
    check("the Security Council has 8 members", len(members), 8)
    safes = [("security_council", m, sc_digest) for m in members] + [("zk_foundation", E["ZKF"], zkf_digest)]
    table = {a.lower(): v for a, v in p.get("signing_safes", {}).items()}
    check("signing_safes = the Council's members and the ZK Foundation Safe", sorted(table), sorted(a.lower() for _, a, _ in safes))
    lines = []
    for group, safe, dig in safes:
        safe_hash = rpc_call(safe, "getMessageHash(bytes)(bytes32)", cast("abi-encode", "f(bytes32)", dig))
        version = rpc_call(safe, "VERSION()(string)").strip('"')
        safe_threshold = num(rpc_call(safe, "getThreshold()(uint256)").split()[0])
        e = table.get(safe.lower(), {})
        check(f"signing_safes.{safe}: group, version, threshold, getMessageHash(abi.encode(digest)) read on chain",
              [e.get("group"), e.get("version"), num(e.get("threshold")), e.get("safe_message_hash")],
              [group, version, safe_threshold, safe_hash])
        lines.append(f"{group} {safe} {safe_hash}\n")
    # Built here, never copied from the output being checked: bash sources these.
    open(E["S"] + "/board_safes.txt", "w").write("".join(lines))
    open(E["S"] + "/board.env", "w").write(f"PROPOSAL_ID={pid}\nSC_THRESHOLD={threshold}\n")
    open(E["S"] + "/board_calls.txt", "w").write(literal + "\n")

section("The cut", the_cut)
section("Governance calls", governance)
section("Test calls", test_calls)
section("The output's other keys", other_keys)
section("Each chain's calls, as protocol_ops chain set-upgrade-timestamp and chain upgrade build them", chain_calls)
if prev_ids:
    section("[chain_upgrades]: the guarded timestamp and the fallbacks, from the ChainAdmin's owner", chain_upgrade_entries)
if E["EMERGENCY_SALT"]:
    section("[emergency_proposal]: the Board proposal and what its signers sign", emergency_proposal)
raise SystemExit(1 if failed else 0)
PYSTATIC
[ -f "$S/expected.env" ] || die "the decoded-output step wrote no expectations"
[ ! -f "$S/static-skips" ] || SKIPPED=$((SKIPPED + $(wc -l < "$S/static-skips")))
# shellcheck disable=SC1091
. "$S/expected.env"

# ---------------------------------------------------------------- 5. the fork flow
# emitted LABEL ADDRESS EVENT_SIGNATURE TOPICS DATA — $S/receipt.json holds exactly one such log with those leading
# indexed arguments (space-separated numbers; none for an event without indexed arguments) and exactly that data.
emitted() {
  if python3 - "$S/receipt.json" "$2" "$(cast keccak "$3")" "$4" "$5" <<'PYEMITTED'; then echo "  OK   $1"; else fail "$1"; fi
import json, sys
receipt, address, topic0, topics, data = sys.argv[1:]
want = [int(t, 0) for t in topics.split()]
logs = [l for l in json.load(open(receipt))["logs"] if l["address"].lower() == address.lower() and l["topics"][:1] == [topic0]
        and [int(t, 16) for t in l["topics"][1:]][:len(want)] == want and (want or len(l["topics"]) == 1)]
sys.exit(0 if len(logs) == 1 and logs[0]["data"].lower() == data.lower() else 1)
PYEMITTED
}
receipt_block() { python3 -c 'import json, sys; print(int(json.load(open(sys.argv[1]))["blockNumber"], 16))' "$S/receipt.json"; }
# dump DIAMOND FILE — what a patch must not change: base-system hashes, the pending L2 upgrade, batch counters, proof
# systems, admin, and every facet's selectors with their freezability. Any failed read fails the dump.
dump() {
  DIAMOND_ADDR=$1 python3 - > "$2" <<'PYDUMP'
import json, os, subprocess
E = os.environ
cast = lambda *a: subprocess.run(["cast", *a, "--rpc-url", E["RPC"]], capture_output=True, text=True, check=True).stdout.strip()
d = E["DIAMOND_ADDR"]
for getter in ["getL2BootloaderBytecodeHash()(bytes32)", "getL2DefaultAccountBytecodeHash()(bytes32)",
               "getL2EvmEmulatorBytecodeHash()(bytes32)", "getL2SystemContractsUpgradeTxHash()(bytes32)",
               "getTotalBatchesCommitted()(uint256)", "getTotalBatchesVerified()(uint256)",
               "getTotalBatchesExecuted()(uint256)", "disabledProofSystems()((bool,bool))", "getAdmin()(address)"]:
    print(getter.split("(")[0], cast("call", d, getter))
facets = json.loads(subprocess.run(["cast", "abi-decode", "--json", "f()((address,bytes4[])[])", cast("call", d, "facets()")],
                                   capture_output=True, text=True, check=True).stdout)
# cast >= 1.8 wraps --json output in {"schema_version", "success", "data"}.
facets = (facets["data"] if isinstance(facets, dict) and "schema_version" in facets else facets)[0]
for facet, selectors in sorted(facets):
    for s in sorted(selectors):
        print("facet", facet.lower(), s.lower(), cast("call", d, "isFunctionFreezable(bytes4)(bool)", s))
PYDUMP
}

for a in "$PUH" "$BH_ADMIN" "$ANYONE"; do cast rpc anvil_setBalance "$a" 0x56BC75E2D63100000 --rpc-url "$RPC" > /dev/null; done
while read -r _ _ _ owner upgrader <&3; do
  for a in "$owner" "$upgrader"; do
    [ "$a" = "$ZERO" ] || cast rpc anvil_setBalance "$a" 0x56BC75E2D63100000 --rpc-url "$RPC" > /dev/null
  done
done 3< "$S/chains.txt"

B_OWNER=$(call "$CTM" 'owner()(address)')
B_ADMIN=$(call "$CTM" 'admin()(address)')
B_GENESIS_UPGRADE=$(call "$CTM" 'l1GenesisUpgrade()(address)')
B_PARAMS_BLOCK=$(call "$CTM" 'newChainCreationParamsBlock(uint256)(uint256)' "$OLD" | first)
echo "     CTM newChainCreationParamsBlock(old) = $B_PARAMS_BLOCK"

for n in 0 1 2; do [ -f "$S/stage$n.txt" ] || die "no stage $n calls from step 4 (see above)"; done
echo "== Before governance"
read -r _ PATCH_DATA < <(tail -1 "$S/stage1.txt" 2> /dev/null) || die "no stage 1 createNewPatchUpgrade call (see step 4)"
reverts "createNewPatchUpgrade without paused migrations reverts with MigrationsNotPaused" "$PUH" "$CTM" "$PATCH_DATA" 'MigrationsNotPaused()'
while read -r id diamond admin owner upgrader <&3; do
  [ -f "$S/chain_$id.env" ] || { fail "chain $id: no calls from step 4 (see above)"; continue; }
  # shellcheck disable=SC1090
  . "$S/chain_$id.env"
  # two_hops checks a chain on the previous version.
  if on_prev "$id"; then continue; fi
  reverts "chain $id: the ServerNotifier timestamp reverts with CutDataForProtocolVersionNotAvailable" \
    "$owner" "$admin" "$SN_TS_CALLDATA" 'CutDataForProtocolVersionNotAvailable(uint256)'
  if [ "$upgrader" = "$ZERO" ]; then
    fail "chain $id: no UPGRADER_ROLE holder on the ValidatorTimelock"
  else
    reverts "chain $id: the ValidatorTimelock upgrade from $upgrader reverts with HashMismatch" \
      "$upgrader" "$VT" "$VT_CALLDATA" 'HashMismatch(bytes32,bytes32)'
  fi
done 3< "$S/chains.txt"

TOPIC_CUT_DATA=$(cast keccak "NewUpgradeCutData(uint256,((address,uint8,bool,bytes4[])[],address,bytes))")
# check_cut_data — $S/receipt.json holds createNewPatchUpgrade's two NewUpgradeCutData events, with the expected cut.
check_cut_data() {
  python3 - "$S/receipt.json" "$CTM" "$TOPIC_CUT_DATA" "$OLD" "$NEW" "$EXP_CUT_DATA" <<'PYCUTDATA' \
    && echo "  OK   createNewPatchUpgrade emitted NewUpgradeCutData(old, cut) and NewUpgradeCutData(new, cut), cut = the expected one" \
    || fail "NewUpgradeCutData events (protocol_ops chain commands read the cut from them)"
import json, sys
receipt, ctm, topic0, old, new, cut = sys.argv[1:]
logs = [l for l in json.load(open(receipt))["logs"] if l["address"].lower() == ctm.lower() and l["topics"][0] == topic0]
sys.exit(0 if sorted(int(l["topics"][1], 16) for l in logs) == sorted([int(old), int(new)])
         and all(l["data"].lower() == cut.lower() for l in logs) else 1)
PYCUTDATA
}

# safe_signature SAFE HASH — its lowest-addressed owners, as many as its threshold, each approveHash(HASH),
# impersonated. Sets SIG to their approved-hash signatures (r = owner, s = 0, v = 1), ascending by owner.
safe_signature() {
  local safe=$1 hash=$2 threshold owners owner
  SIG=0x
  threshold=$(call "$safe" 'getThreshold()(uint256)' | first)
  owners=$(call "$safe" 'getOwners()(address[])' | python3 -c '
import sys
owners = [a for a in sys.stdin.read().strip().strip("[]").replace(" ", "").split(",") if a]
threshold = int(sys.argv[1])
if len(owners) < threshold:
    sys.exit(f"{len(owners)} owners, threshold {threshold}")
print(" ".join(sorted(owners, key=lambda a: int(a, 16))[:threshold]))' "$threshold") || { fail "$safe: owners unreadable"; return 0; }
  for owner in $owners; do
    cast rpc anvil_setBalance "$owner" 0x56BC75E2D63100000 --rpc-url "$RPC" > /dev/null
    send "$owner" "$safe" "$(cast calldata 'approveHash(bytes32)' "$hash")" "Safe $safe: owner $owner approveHash"
    SIG=$SIG$(printf '%064s' "${owner#0x}" | tr ' ' 0)$(printf '%064d' 0)01
  done
}
# board_sign — the first SC_THRESHOLD Council member Safes and the ZK Foundation Safe approve their Safe hashes.
# Sets SC_SIGNERS, SC_SIGS and ZKF_SIG.
board_sign() {
  local group safe hash n=0
  SC_SIGNERS='' SC_SIGS='' ZKF_SIG=''
  while read -r group safe hash <&4; do
    if [ "$group" = "security_council" ]; then
      [ "$n" -lt "$SC_THRESHOLD" ] || continue
      n=$((n + 1))
      safe_signature "$safe" "$hash"
      SC_SIGNERS=${SC_SIGNERS:+$SC_SIGNERS,}$safe
      SC_SIGS=${SC_SIGS:+$SC_SIGS,}$SIG
    else
      safe_signature "$safe" "$hash"
      ZKF_SIG=$SIG
    fi
  done 4< "$S/board_safes.txt"
}
board_governance() {
  echo "== Governance, as one Emergency Upgrade Board proposal (stages 0, 1 and 2), sent by anyone"
  [ -f "$S/board.env" ] && [ -s "$S/board_safes.txt" ] || die "no Board proposal from step 4 (see above)"
  # shellcheck disable=SC1091
  . "$S/board.env"
  chk "PUH upgradeState(proposal id) = None" "$(call "$PUH" 'upgradeState(bytes32)(uint8)' "$PROPOSAL_ID")" "$UPGRADE_STATE_NONE"
  local gas
  board_sign
  send "$ANYONE" "$BOARD" "$(cast calldata 'executeEmergencyUpgrade((address,uint256,bytes)[],bytes32,bytes,bytes)' \
    "$(cat "$S/board_calls.txt")" "$EMERGENCY_SALT" "$(cast abi-encode 'f(address[],bytes[])' "[$SC_SIGNERS]" "[$SC_SIGS]")" \
    "$ZKF_SIG")" \
    "Board.executeEmergencyUpgrade(stages 0-2, salt, $SC_THRESHOLD Council Safes, the ZK Foundation Safe) from $ANYONE"
  gas=$(python3 -c 'import json, sys; print(int(json.load(open(sys.argv[1]))["gasUsed"], 16))' "$S/receipt.json" 2> /dev/null) || gas=
  if [ -n "$gas" ] && [ "$gas" -le "$TX_GAS_CAP" ]; then echo "     gas used: $gas (cap $TX_GAS_CAP)"; else fail "Board call: gas used ${gas:-unreadable}, cap $TX_GAS_CAP"; fi
  emitted "PUH emitted EmergencyUpgradeExecuted(proposal id)" "$PUH" 'EmergencyUpgradeExecuted(bytes32)' "$PROPOSAL_ID" 0x
  PATCH_BLOCK=$(receipt_block)
  check_cut_data
  chk "PUH upgradeState(proposal id) = Done" "$(call "$PUH" 'upgradeState(bytes32)(uint8)' "$PROPOSAL_ID")" "$UPGRADE_STATE_DONE"
}

PATCH_BLOCK=
if [ -n "$EMERGENCY_SALT" ]; then
  board_governance
else
  echo "== Governance, as the PUH"
  while read -r target data <&3; do send "$PUH" "$target" "$data" "stage 0 ${data:0:10} -> $target"; done 3< "$S/stage0.txt"
  chk "migrations paused" "$(call "$CAH" 'migrationPaused()(bool)')" true
  # Anyone can unpause in between (PUH.reinforceUnfreeze needs only an unfrozen protocol), and so does every emergency
  # execution: stage 1 must re-pause before createNewPatchUpgrade.
  send "$ANYONE" "$PUH" "$(cast calldata 'reinforceUnfreeze()')" "PUH.reinforceUnfreeze() from $ANYONE"
  chk "migrations unpaused by reinforceUnfreeze()" "$(call "$CAH" 'migrationPaused()(bool)')" false
  PATCH_BLOCK=
  while read -r target data <&3; do
    send "$PUH" "$target" "$data" "stage 1 ${data:0:10} -> $target"
    [ "$(lc "$target")" = "$(lc "$CTM")" ] && PATCH_BLOCK=$(receipt_block) || true
  done 3< "$S/stage1.txt"
  check_cut_data
  while read -r target data <&3; do send "$PUH" "$target" "$data" "stage 2 ${data:0:10} -> $target"; done 3< "$S/stage2.txt"

fi

echo "== The CTM after governance"
chk "protocolVersion = new" "$(call "$CTM" 'protocolVersion()(uint256)' | first)" "$NEW"
chk "protocolVersionVerifier(new) = the new verifier" "$(call "$CTM" 'protocolVersionVerifier(uint256)(address)' "$NEW")" "$VERIFIER"
chk "protocolVersionVerifier(old) unchanged" "$(call "$CTM" 'protocolVersionVerifier(uint256)(address)' "$OLD")" "$OLD_VERIFIER"
chk "upgradeCutHash(old) = upgrade_cut_hash" "$(call "$CTM" 'upgradeCutHash(uint256)(bytes32)' "$OLD")" "$EXP_CUT_HASH"
chk "upgradeCutDataBlock(old) = stage 1's block" "$(call "$CTM" 'upgradeCutDataBlock(uint256)(uint256)' "$OLD" | first)" "$PATCH_BLOCK"
chk "protocolVersionDeadline(old) = 2^256-1" "$(call "$CTM" 'protocolVersionDeadline(uint256)(uint256)' "$OLD" | first)" "$MAX_UINT"
chk "protocolVersionDeadline(new) = 2^256-1" "$(call "$CTM" 'protocolVersionDeadline(uint256)(uint256)' "$NEW" | first)" "$MAX_UINT"
case "$B_PARAMS_BLOCK" in '' | 0) fail "newChainCreationParamsBlock(old) was ${B_PARAMS_BLOCK:-unreadable}" ;; esac
chk "newChainCreationParamsBlock(new) = newChainCreationParamsBlock(old)" \
  "$(call "$CTM" 'newChainCreationParamsBlock(uint256)(uint256)' "$NEW" | first)" "$B_PARAMS_BLOCK"
chk "initialCutHash unchanged" "$(call "$CTM" 'initialCutHash()(bytes32)')" "$INITIAL_CUT_HASH"
chk "initialForceDeploymentHash unchanged" "$(call "$CTM" 'initialForceDeploymentHash()(bytes32)')" "$FDD_HASH"
chk "l1GenesisUpgrade unchanged" "$(call "$CTM" 'l1GenesisUpgrade()(address)')" "$B_GENESIS_UPGRADE"
chk "owner unchanged" "$(call "$CTM" 'owner()(address)')" "$B_OWNER"
chk "admin unchanged" "$(call "$CTM" 'admin()(address)')" "$B_ADMIN"
chk "migrations unpaused" "$(call "$CAH" 'migrationPaused()(bool)')" false
if [ -s "$S/prev_chains.txt" ]; then
  # A chain on the previous version can still take the previous upgrade.
  chk "upgradeCutHash(previous) unchanged" "$(call "$CTM" 'upgradeCutHash(uint256)(bytes32)' "$PREV")" "$PREV_CUT_HASH"
  chk "protocolVersionVerifier(previous) unchanged" "$(call "$CTM" 'protocolVersionVerifier(uint256)(address)' "$PREV")" "$PREV_VERIFIER"
fi

# after_upgrade LABEL ID DIAMOND BEFORE_DUMP — the chain is on the new version with the new verifier, nothing else moved.
after_upgrade() {
  chk "$1: protocol version = new" "$(call "$3" 'getProtocolVersion()(uint256)' | first)" "$NEW"
  chk "$1: verifier = the new verifier" "$(call "$3" 'getVerifier()(address)')" "$VERIFIER"
  if dump "$3" "$S/after.txt" 2> "$S/dump.err"; then
    if diff "$4" "$S/after.txt" > "$S/dump.diff"; then
      echo "  OK   $1: base-system hashes, pending L2 upgrade, batch counters, proof systems, admin, facets unchanged"
    else
      fail "$1: state changed: $(head -c 400 "$S/dump.diff")"
    fi
  else
    fail "$1: state unreadable: $(head -c 300 "$S/dump.err")"
  fi
}

# The v3 path. GkrWhirVerifier's only call out is markVerified, so sending that as GkrWhirVerifier (impersonated) stands
# in for a verified proof. Records are global, so they are written once, before the chains upgrade. The router reads
# the policy from its caller, so router calls come from the diamond; with Boojum disabled only the Airbender part of the
# proof is checked.
V3_PI=$(cast keccak "v0.34.2 rehearsal: an Airbender v3 public input")
V3_PI_UNRECORDED=$(cast keccak "v0.34.2 rehearsal: an unrecorded Airbender v3 public input")
read -r V3_PI_DEC V3_PI_SHIFTED < <(python3 -c 'import sys; v = int(sys.argv[1], 16); print(v, v >> 32)' "$V3_PI")
read -r V3_UNREC_DEC V3_UNREC_SHIFTED < <(python3 -c 'import sys; v = int(sys.argv[1], 16); print(v, v >> 32)' "$V3_PI_UNRECORDED")
ZEROS_24=$(python3 -c 'print(",".join(["0"] * 24))')
V3_INPUTS="[1,$V3_PI_SHIFTED]"
V3_PROOF="[$ERA_MULTI_PROOF_TYPE,$ZEROS_24,$V3_PI_DEC]"
V3_VERIFY=$(cast calldata 'verify(uint256[],uint256[])' "$V3_INPUTS" "$V3_PROOF")
V3_UNRECORDED_VERIFY=$(cast calldata 'verify(uint256[],uint256[])' "[1,$V3_UNREC_SHIFTED]" \
  "[$ERA_MULTI_PROOF_TYPE,$ZEROS_24,$V3_UNREC_DEC]")
# A recorded word offered for another batch: the Executor's input doesn't match the word's.
V3_OTHER_BATCH_VERIFY=$(cast calldata 'verify(uint256[],uint256[])' "[1,$V3_UNREC_SHIFTED]" "$V3_PROOF")
# The retired layout: [4, boojum 24 words, Airbender PLONK 44 words].
V2_VERIFY=$(cast calldata 'verify(uint256[],uint256[])' "$V3_INPUTS" \
  "[$ERA_V2_MULTI_PROOF_TYPE,$(python3 -c 'print(",".join(["0"] * 68))')]")
FFLONK_REJECTS='commitment 0 is not on curve'
proof_systems() { call "$1" 'disabledProofSystems()((bool,bool))' | tr -d '() '; }
# set_proof_system ID DIAMOND ADMIN OWNER SYSTEM ENABLED — setProofSystemStatus through the ChainAdmin, from its owner.
set_proof_system() {
  local inner
  inner=$(cast calldata 'setProofSystemStatus(uint8,bool)' "$5" "$6")
  send "$4" "$3" "$(cast calldata "$MULTICALL" "[($2,0,$inner)]" true)" \
    "chain $1: ChainAdmin multicall(setProofSystemStatus($5, enabled $6))"
}
v3_flow() {
  local id=$1 diamond=$2 admin=$3 owner=$4
  echo "== Chain $id: Airbender v3 inputs through the new verifier, Boojum disabled"
  chk "chain $id: disabledProofSystems = (false, false)" "$(proof_systems "$diamond")" false,false
  set_proof_system "$id" "$diamond" "$admin" "$owner" "$BOOJUM" false
  chk "chain $id: disabledProofSystems = (true, false)" "$(proof_systems "$diamond")" true,false
  chk "chain $id: verifier.verify([_, input >> 32], [$ERA_MULTI_PROOF_TYPE, 24 zero words, recorded input]) = true" \
    "$(call --from "$diamond" "$VERIFIER" 'verify(uint256[],uint256[])(bool)' "$V3_INPUTS" "$V3_PROOF")" true
  reverts "chain $id: an unrecorded input reverts with AirbenderVerificationFailed" \
    "$diamond" "$VERIFIER" "$V3_UNRECORDED_VERIFY" 'AirbenderVerificationFailed()'
  reverts "chain $id: the recorded input for another batch's public input reverts with AirbenderVerificationFailed" \
    "$diamond" "$VERIFIER" "$V3_OTHER_BATCH_VERIFY" 'AirbenderVerificationFailed()'
  reverts "chain $id: the v2 layout reverts with InvalidProofFormat" "$diamond" "$VERIFIER" "$V2_VERIFY" 'InvalidProofFormat()'
  set_proof_system "$id" "$diamond" "$admin" "$owner" "$BOOJUM" true
  chk "chain $id: disabledProofSystems = (false, false)" "$(proof_systems "$diamond")" false,false
  reverts_with "chain $id: with Boojum required again, the zero Boojum proof reverts in FFLONK" \
    "$diamond" "$VERIFIER" "$V3_VERIFY" "$FFLONK_REJECTS"

  echo "== Chain $id: the fallback, Airbender disabled by the ChainAdmin"
  set_proof_system "$id" "$diamond" "$admin" "$owner" "$AIRBENDER" false
  chk "chain $id: disabledProofSystems = (false, true)" "$(proof_systems "$diamond")" false,true
  chk "verifier requiredProofSystems(Airbender disabled) = Boojum" \
    "$(call "$VERIFIER" 'requiredProofSystems(uint8)(uint8)' "$AIRBENDER_MASK")" "$BOOJUM_MASK"
  chk "verifier requiredProofSystems(Boojum disabled) = Airbender" \
    "$(call "$VERIFIER" 'requiredProofSystems(uint8)(uint8)' "$BOOJUM_MASK")" "$AIRBENDER_MASK"
  reverts "verifier requiredProofSystems(both disabled) reverts with InvalidDisabledProofSystemsMask" "$ANYONE" "$VERIFIER" \
    "$(cast calldata 'requiredProofSystems(uint8)' $((BOOJUM_MASK | AIRBENDER_MASK)))" 'InvalidDisabledProofSystemsMask(uint8)'
  reverts "chain $id: disabling Boojum as well reverts with InvalidDisabledProofSystemsMask" "$admin" "$diamond" \
    "$(cast calldata 'setProofSystemStatus(uint8,bool)' "$BOOJUM" false)" 'InvalidDisabledProofSystemsMask(uint8)'
  reverts_with "chain $id: with only Boojum required, the zero Boojum proof reverts in FFLONK" \
    "$diamond" "$VERIFIER" "$V3_VERIFY" "$FFLONK_REJECTS"
  set_proof_system "$id" "$diamond" "$admin" "$owner" "$AIRBENDER" true
  chk "chain $id: disabledProofSystems = (false, false)" "$(proof_systems "$diamond")" false,false
}

# after_patch LABEL ID DIAMOND — after_upgrade against the chain's before-state.
after_patch() { after_upgrade "$1" "$2" "$3" "$S/before_$2.txt"; }
# after_hop1 LABEL ID DIAMOND — the chain is where the previous upgrade leaves it.
after_hop1() {
  chk "$1: protocol version = old" "$(call "$3" 'getProtocolVersion()(uint256)' | first)" "$OLD"
  chk "$1: verifier = the old version's" "$(call "$3" 'getVerifier()(address)')" "$OLD_VERIFIER"
  chk "$1: pending L2 upgrade transaction = the previous upgrade's" \
    "$(call "$3" 'getL2SystemContractsUpgradeTxHash()(bytes32)')" "$PREV_L2_TX_HASH"
  chk "$1: disabledProofSystems = (false, false)" "$(proof_systems "$3")" false,false
}
snapshot() { cast rpc evm_snapshot --rpc-url "$RPC" | python3 "$S/unwrap.py"; }
# revert_to SNAPSHOT ID DIAMOND VERSION NAME — back to the snapshot, and the chain back on VERSION.
revert_to() {
  [ "$(cast rpc evm_revert "$1" --rpc-url "$RPC" | python3 "$S/unwrap.py")" = "true" ] || die "evm_revert($1) failed"
  chk "chain $2: back on $5 after evm_revert" "$(call "$3" 'getProtocolVersion()(uint256)' | first)" "$4"
}
# through_contracts ID DIAMOND CALLDATA CHECK VERSION NAME — for each contract holding UPGRADER_ROLE on the timelock
# (a multisig validator, the nodes' path), on a snapshot: CALLDATA from its own UPGRADER_ROLE holder, then CHECK, then
# back on VERSION. Skips EOA members. Sets NODE_CONTRACT and NODE_UPGRADER to the first contract and its holder.
through_contracts() {
  local id=$1 diamond=$2 data=$3 check=$4 n i m code k m_upgrader snap contracts=0
  NODE_CONTRACT='' NODE_UPGRADER=''
  n=$(call "$VT" 'getRoleMemberCount(address,bytes32)(uint256)' "$diamond" "$UPGRADER_ROLE" | first) || n=
  case "$n" in '' | *[!0-9]*) fail "chain $id: UPGRADER_ROLE member count unreadable"; n=0 ;; esac
  for ((i = 0; i < n; i++)); do
    m=$(call "$VT" 'getRoleMember(address,bytes32,uint256)(address)' "$diamond" "$UPGRADER_ROLE" "$i") || m=
    if [ -z "$m" ]; then fail "chain $id: UPGRADER_ROLE member $i unreadable"; continue; fi
    # A failed read must not pass for an EOA or an empty role: either would skip the node's path silently.
    if ! code=$(cast code "$m" --rpc-url "$RPC" 2> /dev/null); then fail "chain $id: code of UPGRADER_ROLE member $m unreadable"; continue; fi
    [ "${#code}" -gt 2 ] || continue
    contracts=$((contracts + 1))
    echo "== Chain $id: upgrade through $m, a contract holding UPGRADER_ROLE on the timelock, from its UPGRADER_ROLE holder"
    chk "chain $id: $m.validatorTimelock() = the CTM's ValidatorTimelock" "$(call "$m" 'validatorTimelock()(address)' 2> /dev/null)" "$VT"
    k=$(call "$m" 'getRoleMemberCount(address,bytes32)(uint256)' "$diamond" "$UPGRADER_ROLE" | first) || k=
    case "$k" in
      '' | *[!0-9]*) fail "chain $id: UPGRADER_ROLE member count on $m unreadable"; continue ;;
      0) skip "chain $id: no UPGRADER_ROLE holder on $m; the node can't upgrade through it"; continue ;;
    esac
    m_upgrader=$(call "$m" 'getRoleMember(address,bytes32,uint256)(address)' "$diamond" "$UPGRADER_ROLE" 0) || m_upgrader=
    if [ -z "$m_upgrader" ]; then fail "chain $id: UPGRADER_ROLE member 0 on $m unreadable"; continue; fi
    cast rpc anvil_setBalance "$m_upgrader" 0x56BC75E2D63100000 --rpc-url "$RPC" > /dev/null
    [ -n "$NODE_CONTRACT" ] || { NODE_CONTRACT=$m; NODE_UPGRADER=$m_upgrader; }
    snap=$(snapshot)
    send "$m_upgrader" "$m" "$data" "chain $id: $m.upgradeChainFromVersion from $m_upgrader"
    "$check" "chain $id (through $m)" "$id" "$diamond"
    revert_to "$snap" "$id" "$diamond" "$5" "$6"
  done
  [ "$contracts" -gt 0 ] || skip "chain $id: no contract holds UPGRADER_ROLE on the timelock; only the EOA path is checked"
}
# drain ID DIAMOND ADMIN OWNER — hop 1 needs every committed batch executed, and a fork executes none. As protocol_ops'
# chain upgrade check: revertBatchesSharedBridge(diamond, executed) on the timelock, from its other REVERTER_ROLE holder.
drain() {
  local id=$1 diamond=$2 committed executed n i m reverter=
  committed=$(call "$diamond" 'getTotalBatchesCommitted()(uint256)' | first)
  executed=$(call "$diamond" 'getTotalBatchesExecuted()(uint256)' | first)
  if [ "$committed" = "$executed" ]; then echo "     chain $id: nothing to drain ($executed batches, all executed)"; return 0; fi
  reverts "chain $id: hop 1 before the drain reverts with NotAllBatchesExecuted" "$4" "$3" "$HOP1_CA_CALLDATA" 'NotAllBatchesExecuted()'
  n=$(call "$VT" 'getRoleMemberCount(address,bytes32)(uint256)' "$diamond" "$REVERTER_ROLE" | first) || n=0
  for ((i = 0; i < n; i++)); do
    m=$(call "$VT" 'getRoleMember(address,bytes32,uint256)(address)' "$diamond" "$REVERTER_ROLE" "$i") || continue
    if [ "$(lc "$m")" != "$(lc "$VT")" ]; then reverter=$m; break; fi
  done
  if [ -z "$reverter" ]; then fail "chain $id: no REVERTER_ROLE holder on the timelock"; return 0; fi
  cast rpc anvil_setBalance "$reverter" 0x56BC75E2D63100000 --rpc-url "$RPC" > /dev/null
  send "$reverter" "$VT" "$(cast calldata 'revertBatchesSharedBridge(address,uint256)' "$diamond" "$executed")" \
    "chain $id: revertBatchesSharedBridge(diamond, $executed) on the timelock from $reverter ($committed committed)"
  chk "chain $id: batches committed / verified / executed" "$(call "$diamond" 'getTotalBatchesCommitted()(uint256)' | first) $(
    call "$diamond" 'getTotalBatchesVerified()(uint256)' | first) $(call "$diamond" 'getTotalBatchesExecuted()(uint256)' | first)" \
    "$executed $executed $executed"
}
# fallback_pass ID DIAMOND ADMIN OWNER VERSION NAME — on a snapshot, [chain_upgrades.<id>]'s Boojum-only fallback and
# its way back, then back on VERSION.
fallback_pass() {
  local id=$1 diamond=$2 admin=$3 owner=$4 snap
  local proof_systems_event='ProofSystemStatusNotified(uint256,(bool,bool))'
  echo "== Chain $id: on $6, the Boojum-only fallback and the way back, as [chain_upgrades.$id], on a snapshot"
  snap=$(snapshot)
  send "$owner" "$admin" "$FB_NOTIFY_OFF_CALLDATA" "chain $id: boojum_only_fallback_notify"
  emitted "chain $id: ProofSystemStatusNotified($id, (false, true))" "$SN" "$proof_systems_event" "$id" \
    "$(cast abi-encode 'f((bool,bool))' '(false,true)')"
  send "$owner" "$admin" "$FB_DISABLE_CALLDATA" "chain $id: boojum_only_fallback_disable"
  chk "chain $id: disabledProofSystems = (false, true)" "$(proof_systems "$diamond")" false,true
  chk "chain $id: its verifier then requires Boojum only" \
    "$(call "$(call "$diamond" 'getVerifier()(address)')" 'requiredProofSystems(uint8)(uint8)' "$AIRBENDER_MASK")" "$BOOJUM_MASK"
  send "$owner" "$admin" "$FB_NOTIFY_ON_CALLDATA" "chain $id: airbender_reenable_notify"
  emitted "chain $id: ProofSystemStatusNotified($id, (false, false))" "$SN" "$proof_systems_event" "$id" \
    "$(cast abi-encode 'f((bool,bool))' '(false,false)')"
  send "$owner" "$admin" "$FB_ENABLE_CALLDATA" "chain $id: airbender_reenable"
  chk "chain $id: disabledProofSystems = (false, false)" "$(proof_systems "$diamond")" false,false
  revert_to "$snap" "$id" "$diamond" "$5" "$6"
}
# two_hops ID DIAMOND ADMIN OWNER — a chain on the previous version: hop 1, then this patch, with [chain_upgrades.<id>].
two_hops() {
  local id=$1 diamond=$2 admin=$3 owner=$4 snap
  echo "== Chain $id: on the previous version, before hop 1"
  reverts_with "chain $id: guarded_v0_34_2_timestamp reverts with F" "$owner" "$admin" "$GUARDED_CALLDATA" "$F_REVERT"
  echo "== Chain $id: hop 1's timestamp, as protocol_ops chain set-upgrade-timestamp's bundle for old, from the ChainAdmin's owner"
  send "$owner" "$admin" "$PREV_LEGACY_TS_CALLDATA" "chain $id: ChainAdmin.setUpgradeTimestamp(old, $TS), directly (a legacy write)"
  send "$owner" "$admin" "$SN_TS_CALLDATA" "chain $id: ChainAdmin multicall(ServerNotifier.setUpgradeTimestamp($id, $TS))"
  emitted "chain $id: UpgradeTimestampUpdated($id, previous, $TS) emitted by the ServerNotifier" "$SN" \
    'UpgradeTimestampUpdated(uint256,uint256,uint256)' "$id $PREV" "$(cast abi-encode 'f(uint256)' "$TS")"
  echo "== Chain $id: drain (hop 1 requires every committed batch executed)"
  drain "$id" "$diamond" "$admin" "$owner"

  echo "== Chain $id: hop 1, previous -> old"
  snap=$(snapshot)
  send "$owner" "$admin" "$HOP1_CA_CALLDATA" "chain $id, on a snapshot: hop 1 as a ChainAdmin multicall (the previous upgrade's fallback)"
  after_hop1 "chain $id (hop 1, ChainAdmin)" "$id" "$diamond"
  revert_to "$snap" "$id" "$diamond" "$PREV" previous
  through_contracts "$id" "$diamond" "$HOP1_CALLDATA" after_hop1 "$PREV" previous
  [ -n "$NODE_CONTRACT" ] || die "chain $id: no contract holding UPGRADER_ROLE has a holder of its own: the node's path is missing"
  send "$NODE_UPGRADER" "$NODE_CONTRACT" "$HOP1_CALLDATA" "chain $id: hop 1 through $NODE_CONTRACT from $NODE_UPGRADER (the node's path)"
  after_hop1 "chain $id after hop 1" "$id" "$diamond"
  if dump "$diamond" "$S/before_$id.txt" 2> "$S/dump.err"; then
    echo "     chain $id after hop 1: $(grep -c '^facet' "$S/before_$id.txt") selectors"
  else
    die "chain $id: state unreadable: $(head -c 300 "$S/dump.err")"
  fi
  reverts "chain $id: on old, the old verifier refuses the type-$ERA_MULTI_PROOF_TYPE layout, even with the input recorded" \
    "$diamond" "$OLD_VERIFIER" "$V3_VERIFY" 'InvalidProofFormat()'
  fallback_pass "$id" "$diamond" "$admin" "$owner" "$OLD" old

  echo "== Chain $id: guarded_v0_34_2_timestamp, from the ChainAdmin's owner, right after hop 1"
  reverts "chain $id: hop 2 through $NODE_CONTRACT before it reverts with UpgradeTimestampNotReached" \
    "$NODE_UPGRADER" "$NODE_CONTRACT" "$VT_CALLDATA" 'UpgradeTimestampNotReached(uint256,uint256)'
  send "$owner" "$admin" "$GUARDED_CALLDATA" "chain $id: guarded_v0_34_2_timestamp"
  emitted "chain $id: UpgradeTimestampUpdated($id, old, $PATCH_UPGRADE_TIMESTAMP), keyed by old" "$SN" \
    'UpgradeTimestampUpdated(uint256,uint256,uint256)' "$id $OLD" "$(cast abi-encode 'f(uint256)' "$PATCH_UPGRADE_TIMESTAMP")"
  # One event for the chain: the previous version's key wasn't written.
  emitted "chain $id: no other UpgradeTimestampUpdated for $id" "$SN" \
    'UpgradeTimestampUpdated(uint256,uint256,uint256)' "$id" "$(cast abi-encode 'f(uint256)' "$PATCH_UPGRADE_TIMESTAMP")"
  chk "chain $id: ServerNotifier timestamp for old = $PATCH_UPGRADE_TIMESTAMP" \
    "$(call "$SN" 'protocolVersionToUpgradeTimestamp(uint256,uint256)(uint256)' "$id" "$OLD" | first)" "$PATCH_UPGRADE_TIMESTAMP"

  echo "== Chain $id: hop 2, old -> new"
  snap=$(snapshot)
  send "$owner" "$admin" "$CA_CALLDATA" "chain $id, on a snapshot: hop 2 as protocol_ops chain upgrade's bundle"
  after_patch "chain $id (hop 2, ChainAdmin)" "$id" "$diamond"
  revert_to "$snap" "$id" "$diamond" "$OLD" old
  through_contracts "$id" "$diamond" "$VT_CALLDATA" after_patch "$OLD" old
  send "$NODE_UPGRADER" "$NODE_CONTRACT" "$VT_CALLDATA" "chain $id: hop 2 through $NODE_CONTRACT from $NODE_UPGRADER (the node's path)"
  after_patch "chain $id after hop 2" "$id" "$diamond"
  chk "chain $id: pending L2 upgrade transaction still the previous upgrade's" \
    "$(call "$diamond" 'getL2SystemContractsUpgradeTxHash()(bytes32)')" "$PREV_L2_TX_HASH"
  chk "verifier requiredProofSystems(none disabled) = Boojum | Airbender" \
    "$(call "$VERIFIER" 'requiredProofSystems(uint8)(uint8)' 0)" $((BOOJUM_MASK | AIRBENDER_MASK))
  reverts "chain $id: guarded_v0_34_2_timestamp after hop 2 reverts with CutDataForProtocolVersionNotAvailable" \
    "$owner" "$admin" "$GUARDED_CALLDATA" 'CutDataForProtocolVersionNotAvailable(uint256)'

  fallback_pass "$id" "$diamond" "$admin" "$owner" "$NEW" new
}

echo "== The v3 record path: markVerified from GkrWhirVerifier (impersonated), one input under each Era chain hash"
chk "adapter: the input is not recorded yet" "$(call "$ADAPTER" 'isVerified(bytes32)(bool)' "$V3_PI")" false
reverts "adapter: markVerified from GkrWhirVerifier under the fixture's chain hash reverts with UnacceptedChainHash" \
  "$GKR" "$ADAPTER" "$(cast calldata 'markVerified(bytes32,bytes32)' "$V3_PI" "$FIXTURE_CHAIN_HASH")" 'UnacceptedChainHash(bytes32)'
cast rpc anvil_setBalance "$GKR" 0x56BC75E2D63100000 --rpc-url "$RPC" > /dev/null
for i in 0 1 2; do
  v=SRC_CHAIN_HASH_$i
  if [ "$i" = "0" ]; then input=$V3_PI; else input=$(cast keccak "v0.34.2 rehearsal: an input under CHAIN_HASH_$i"); fi
  send "$GKR" "$ADAPTER" "$(cast calldata 'markVerified(bytes32,bytes32)' "$input" "${!v}")" \
    "adapter.markVerified(input $i, CHAIN_HASH_$i) from GkrWhirVerifier"
  emitted "adapter emitted MarkedVerified(input $i, CHAIN_HASH_$i)" "$ADAPTER" 'MarkedVerified(bytes32,bytes32)' "$input" \
    "$(cast abi-encode 'f(bytes32)' "${!v}")"
  chk "adapter: isVerified(input $i)" "$(call "$ADAPTER" 'isVerified(bytes32)(bool)' "$input")" true
done
chk "adapter: the unrecorded input stays unrecorded" "$(call "$ADAPTER" 'isVerified(bytes32)(bool)' "$V3_PI_UNRECORDED")" false

echo "== The aggregated record path: an aggregate from GkrWhirVerifier (impersonated), then opened by anyone"
# Hash 0 with two batches, hashes 1 and 2 with one each (the aggregator's minimum).
for i in 0 1 2; do
  v=SRC_AGG_CHAIN_HASH_$i
  first_pi=$(cast keccak "v0.34.2 rehearsal: batch a of the aggregate under AGGREGATED_CHAIN_HASH_$i")
  if [ "$i" = "0" ]; then
    second_pi=$(cast keccak "v0.34.2 rehearsal: batch b of the aggregate under AGGREGATED_CHAIN_HASH_0")
    list="[$first_pi,$second_pi]"; count=2; aggregate=$(cast keccak "0x${first_pi#0x}${second_pi#0x}")
  else
    second_pi=; list="[$first_pi]"; count=1; aggregate=$(cast keccak "$first_pi")
  fi
  open=$(cast calldata 'recordAggregatedBatches(bytes32[])' "$list")
  reverts "adapter: recordAggregatedBatches before aggregate $i is verified reverts with AggregateNotVerified" \
    "$ANYONE" "$ADAPTER" "$open" 'AggregateNotVerified(bytes32)'
  send "$GKR" "$ADAPTER" "$(cast calldata 'markVerified(bytes32,bytes32)' "$aggregate" "${!v}")" \
    "adapter.markVerified(aggregate $i, AGGREGATED_CHAIN_HASH_$i) from GkrWhirVerifier"
  emitted "adapter emitted MarkedVerifiedAggregate(aggregate $i, AGGREGATED_CHAIN_HASH_$i)" "$ADAPTER" \
    'MarkedVerifiedAggregate(bytes32,bytes32)' "$aggregate" "$(cast abi-encode 'f(bytes32)' "${!v}")"
  chk "adapter: isAggregateVerified(aggregate $i)" "$(call "$ADAPTER" 'isAggregateVerified(bytes32)(bool)' "$aggregate")" true
  chk "adapter: the aggregate itself is not a batch record" "$(call "$ADAPTER" 'isVerified(bytes32)(bool)' "$aggregate")" false
  chk "adapter: its first batch is not recorded yet" "$(call "$ADAPTER" 'isVerified(bytes32)(bool)' "$first_pi")" false
  reverts "adapter: another list than aggregate $i's reverts with AggregateNotVerified" "$ANYONE" "$ADAPTER" \
    "$(cast calldata 'recordAggregatedBatches(bytes32[])' "[$first_pi,$V3_PI_UNRECORDED]")" 'AggregateNotVerified(bytes32)'
  send "$ANYONE" "$ADAPTER" "$open" "adapter.recordAggregatedBatches($count of aggregate $i) from anyone"
  emitted "adapter emitted MarkedVerifiedAggregatedBatches(aggregate $i, $count)" "$ADAPTER" \
    'MarkedVerifiedAggregatedBatches(bytes32,uint256)' "$aggregate" "$(cast abi-encode 'f(uint256)' "$count")"
  for pi in $first_pi $second_pi; do
    chk "adapter: isVerified(a batch of aggregate $i)" "$(call "$ADAPTER" 'isVerified(bytes32)(bool)' "$pi")" true
  done
done
reverts "adapter: recordAggregatedBatches of an empty list reverts with TooFewAggregatedBatches" "$ANYONE" "$ADAPTER" \
  "$(cast calldata 'recordAggregatedBatches(bytes32[])' '[]')" 'TooFewAggregatedBatches(uint256)'
chk "adapter: the unrecorded input still stays unrecorded" "$(call "$ADAPTER" 'isVerified(bytes32)(bool)' "$V3_PI_UNRECORDED")" false

while read -r id diamond admin owner upgrader <&3; do
  [ -f "$S/chain_$id.env" ] || { fail "chain $id: no calls from step 4 (see above)"; continue; }
  # shellcheck disable=SC1090
  . "$S/chain_$id.env"
  if on_prev "$id"; then
    two_hops "$id" "$diamond" "$admin" "$owner"
    v3_flow "$id" "$diamond" "$admin" "$owner"
    continue
  fi
  echo "== Chain $id: timestamp, as protocol_ops chain set-upgrade-timestamp's bundle, from the ChainAdmin's owner"
  [ "$upgrader" = "$ZERO" ] || reverts "chain $id: the ValidatorTimelock upgrade before the timestamp reverts with UpgradeTimestampNotReached" \
    "$upgrader" "$VT" "$VT_CALLDATA" 'UpgradeTimestampNotReached(uint256,uint256)'
  send "$owner" "$admin" "$LEGACY_TS_CALLDATA" "chain $id: ChainAdmin.setUpgradeTimestamp(new, $TS), directly (onlyOwner; pre-v31 nodes)"
  chk "chain $id: ChainAdmin protocolVersionToUpgradeTimestamp(new) = $TS" \
    "$(call "$admin" 'protocolVersionToUpgradeTimestamp(uint256)(uint256)' "$NEW" | first)" "$TS"
  send "$owner" "$admin" "$SN_TS_CALLDATA" "chain $id: ChainAdmin multicall(ServerNotifier.setUpgradeTimestamp($id, $TS))"
  emitted "chain $id: UpgradeTimestampUpdated($id, old, $TS) emitted by the ServerNotifier" "$SN" \
    'UpgradeTimestampUpdated(uint256,uint256,uint256)' "$id $OLD" "$(cast abi-encode 'f(uint256)' "$TS")"
  chk "chain $id: protocolVersionToUpgradeTimestamp($id, old) = $TS" \
    "$(call "$SN" 'protocolVersionToUpgradeTimestamp(uint256,uint256)(uint256)' "$id" "$OLD" | first)" "$TS"

  if dump "$diamond" "$S/before_$id.txt" 2> "$S/dump.err"; then
    echo "     chain $id before: $(grep -c '^facet' "$S/before_$id.txt") selectors; batches committed/verified/executed" \
      "$(awk '/^getTotalBatches/ {printf "%s ", $2}' "$S/before_$id.txt")(no drain: in-flight batches stay)"
  else
    die "chain $id: state unreadable: $(head -c 300 "$S/dump.err")"
  fi
  reverts "chain $id: before its upgrade, the old verifier refuses the type-$ERA_MULTI_PROOF_TYPE layout, even with the input recorded" \
    "$diamond" "$OLD_VERIFIER" "$V3_VERIFY" 'InvalidProofFormat()'
  SNAPSHOT=$(cast rpc evm_snapshot --rpc-url "$RPC" | python3 "$S/unwrap.py")
  echo "== Chain $id: upgrade through the ValidatorTimelock, from the UPGRADER_ROLE holder"
  # Whether the env's node can send this depends on which contract it proves through: see the README.
  echo "     the server's path, if the node proves through this ValidatorTimelock as the UPGRADER_ROLE holder"
  if [ "$upgrader" = "$ZERO" ]; then
    fail "chain $id: no UPGRADER_ROLE holder"
  else
    send "$upgrader" "$VT" "$VT_CALLDATA" "chain $id: ValidatorTimelock.upgradeChainFromVersion from $upgrader"
    after_upgrade "chain $id (ValidatorTimelock)" "$id" "$diamond" "$S/before_$id.txt"
  fi
  [ "$(cast rpc evm_revert "$SNAPSHOT" --rpc-url "$RPC" | python3 "$S/unwrap.py")" = "true" ] || die "evm_revert($SNAPSHOT) failed"
  chk "chain $id: back on old after evm_revert" "$(call "$diamond" 'getProtocolVersion()(uint256)' | first)" "$OLD"
  through_contracts "$id" "$diamond" "$VT_CALLDATA" after_patch "$OLD" old

  echo "== Chain $id: upgrade as protocol_ops chain upgrade's bundle, from the ChainAdmin's owner"
  send "$owner" "$admin" "$CA_CALLDATA" "chain $id: ChainAdmin multicall(upgradeChainFromVersion)"
  after_upgrade "chain $id (ChainAdmin)" "$id" "$diamond" "$S/before_$id.txt"
  [ "$upgrader" = "$ZERO" ] || reverts "chain $id: the ValidatorTimelock upgrade afterwards reverts with ProtocolIdMismatch" \
    "$upgrader" "$VT" "$VT_CALLDATA" 'ProtocolIdMismatch(uint256,uint256)'
  v3_flow "$id" "$diamond" "$admin" "$owner"
done 3< "$S/chains.txt"

echo "== Test chain $TEST_CHAIN_ID, created by the bridgehub admin"
chk "chain $TEST_CHAIN_ID not registered yet" "$(call "$BRIDGEHUB" 'getZKChain(uint256)(address)' "$TEST_CHAIN_ID")" "$ZERO"
NEW_CHAIN=
if [ -f "$S/test_create_chain.txt" ]; then
  read -r TC_TARGET TC_DATA < "$S/test_create_chain.txt"
  send "$BH_ADMIN" "$TC_TARGET" "$TC_DATA" "Bridgehub.createNewChain($TEST_CHAIN_ID)"
  NEW_CHAIN=$(call "$BRIDGEHUB" 'getZKChain(uint256)(address)' "$TEST_CHAIN_ID") || NEW_CHAIN=
fi
if [ -n "$NEW_CHAIN" ] && [ "$NEW_CHAIN" != "$ZERO" ]; then
  chk "test chain: protocol version = new" "$(call "$NEW_CHAIN" 'getProtocolVersion()(uint256)' | first)" "$NEW"
  chk "test chain: verifier = the new verifier" "$(call "$NEW_CHAIN" 'getVerifier()(address)')" "$VERIFIER"
  chk "test chain: disabledProofSystems = (false, false)" "$(proof_systems "$NEW_CHAIN")" false,false
else
  fail "test chain not registered (or no test_create_chain_era call from step 4)"
fi

echo
DONE=1
NOTE=
[ "$SKIPPED" = "0" ] || NOTE=" ($SKIPPED skipped)"
if [ "$FAILED" = "0" ]; then
  echo "REHEARSAL PASSED$NOTE"
else
  echo "REHEARSAL FAILED ($FAILED)$NOTE"
  exit 1
fi
