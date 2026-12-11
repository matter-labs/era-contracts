#!/usr/bin/env bash
# Rehearse the v0.34.2 Era verifier patch (Airbender v3) of one environment on an L1 fork and check the L1 state it
# leaves. The environment is UPGRADE_ENV (stage). Expected values come from $UPGRADE_ENV.toml, permanent-values, the
# genesis, AllContractsHashes.json, the vendored Airbender v3 artifacts (pinned below) and the chain, never from the
# output being checked.
#   1. prepare (standalone only): CTMUpgrade_v34_2Era.prepare as a dry run from DEPLOYER, then its deployer
#      transactions sent impersonated, each checked against EIP-7825's gas cap; forge builds into FOUNDRY_OUT (default:
#      a temp dir), never out/. Writes output/$UPGRADE_ENV/ecosystem.toml
#   2. CREATE2 provenance of the deployer transactions (five, six with a multisig validator), and of the
#      GkrWhirVerifier the adapter deploys
#   3. deployed code and keys; each validator proxy still on the output's old implementation (or already on the new
#      one), and the new implementations keep every function of the live ones; upstream's v3 fixture proof: sent to
#      GkrWhirVerifier directly, verified and its statement returned; submitted through the adapter, verified and
#      then rejected for its chain hash
#   4. the output decoded, only what step 5 can't show: the cut, the exact governance calls, the test calls'
#      arguments, the keys people read; and each chain's calls, built as protocol_ops' chain commands build them
#   5. on the fork, as the real senders (impersonated): what must revert before governance, stages 0/1/2 with an
#      unpause by anyone between 0 and 1, the validators (with each multisig validator's roles and latest approval)
#      and the CTM after them, each chain's timestamp, its upgrade through the ValidatorTimelock, each multisig
#      validator and, from the same state, its ChainAdmin; nothing recorded by the fixture sent to GkrWhirVerifier or
#      by markVerified with Era's chain hash; then on the upgraded chain the fixture from every PROVER_ROLE holder on
#      the timelock and each multisig validator (at least one EOA able to submit), an unrecorded input refused by the
#      new verifier with Boojum disabled, and the fallback of disabling Airbender; and a test chain
#
# Usage:
#   UPGRADE_ENV=<env> DEPLOYER=<eoa> L1_FORK_URL=<rpc> [FORK_BLOCK=<n>] [PORT=<p>] ./rehearse.sh
#       Starts its own anvil fork (stopped by PID on exit) and prepares on it. Needs the Linux CI build in
#       {system,l1,l2}-contracts/zkout, l1-contracts/out and da-contracts/out (macOS zksolc hashes differ).
#   UPGRADE_ENV=<env> L1_RPC_URL=<fork> ECOSYSTEM_TOML=<bundle's toml> ./rehearse.sh
#       protocol_ops' verify_fork: a fork the bundle was replayed on. No anvil, no prepare, no build; the deployer
#       transactions come from prepare/ next to ECOSYSTEM_TOML.
#   UPGRADE_ENV=<env> L1_RPC_URL=<chain> [ECOSYSTEM_TOML=<toml>] ./rehearse.sh --published-only
#       Read-only, safe against the real chain: steps 2 and 3. Without prepare/ next to the output, the provenance of
#       contracts with constructor args needs l1-contracts/out; without ECOSYSTEM_TOML it reads the committed output.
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
BOOJUM_MASK=1 AIRBENDER_MASK=2
# EIP-7825's per-transaction gas cap.
TX_GAS_CAP=16777216
# EIP-1967's implementation and admin slots.
IMPLEMENTATION_SLOT=0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc
ADMIN_SLOT=0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103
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

: "${UPGRADE_ENV:?set UPGRADE_ENV to the environment (stage)}"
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
import json, re, sys, tomllib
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
    ("MULTISIGS", " ".join(env["era_multisig_validators"]), rf"({ADDRESS}( {ADDRESS})*)?"),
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
                         ("VT_IMPL", "ValidatorTimelock", "evmBytecodeHash"),
                         ("EMV_IMPL", "EraMultisigValidator", "evmBytecodeHash"),
                         ("FFLONK", "EraVerifierFflonk", "evmDeployedBytecodeHash")]:
    entry = evm.get(f"l1-contracts/{name}")
    if entry is None:
        sys.exit(f"  AllContractsHashes.json has no l1-contracts/{name}: regenerate it")
    kind = "INIT" if field == "evmBytecodeHash" else "RUNTIME"
    facts.append((f"{kind}_HASH_{key}", entry[field], WORD))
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
chk "genesis Airbender key = keccak(creation keccak, setup runtime hash, final PC, chain hashes 0..2)" \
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
st, cc = out["state_transition"], out["contracts_config"]
ADDRESS = r"0x[0-9a-fA-F]{40}"
for name, table, key in [("FFLONK", st, "verifier_fflonk_addr"), ("ADAPTER", st, "airbender_verifier_addr"),
                         ("GKR", st, "gkr_whir_verifier_addr"), ("SETUP", st, "gkr_whir_verifier_setup_data_addr"),
                         ("VERIFIER", st, "verifier_addr"), ("DEFAULT_UPGRADE", st, "default_upgrade_addr"),
                         ("VT_IMPL", st, "validator_timelock_implementation_addr"),
                         # Zero when no multisig validator is listed.
                         ("EMV_IMPL", st, "era_multisig_validator_implementation_addr"),
                         ("OLD_VT_IMPL", cc, "old_validator_timelock_implementation")]:
    if not re.fullmatch(ADDRESS, table.get(key, "")):
        raise SystemExit(f"  {key}: malformed {table.get(key)!r}")
    print(f"export {name}={table[key]}")
old = cc.get("old_era_multisig_validator_implementations")
if not isinstance(old, list) or not all(re.fullmatch(ADDRESS, a) for a in old):
    raise SystemExit(f"  old_era_multisig_validator_implementations: malformed {old!r}")
print(f"export OLD_EMV_IMPLS='{' '.join(old)}'")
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
addr = {k: E[k].lower() for k in ["SETUP", "ADAPTER", "GKR", "VERIFIER", "DEFAULT_UPGRADE", "VT_IMPL", "EMV_IMPL"]}
gkr_creation = open(f"{S}/gkr_creation.hex").read().strip()
names = {"SETUP": "GkrWhirVerifierSetupData", "ADAPTER": "EraAirbenderV3Verifier", "VERIFIER": E["VERIFIER_NAME"],
         "DEFAULT_UPGRADE": "DefaultUpgrade", "VT_IMPL": "ValidatorTimelock"}
if E["MULTISIGS"]:
    names["EMV_IMPL"] = "EraMultisigValidator"
init_hash = {k: E["PIN_SETUP_INIT_KECCAK"] if k == "SETUP" else E[f"INIT_HASH_{k}"] for k in names}
init_hash = {k: v.lower() for k, v in init_hash.items()}
# Constructor args from reviewed inputs: the adapter's are the vendored GkrWhirVerifier creation code and the program
# values next to it, this deployment's setup data and the CTM's ValidatorTimelock; the verifier's are the env's FFLONK
# verifier and the adapter; the validator implementations take the bridgehub.
bridgehub_arg = cast("abi-encode", "f(address)", E["BRIDGEHUB"])[2:]
args = {"SETUP": "", "DEFAULT_UPGRADE": "", "VT_IMPL": bridgehub_arg, "EMV_IMPL": bridgehub_arg,
        "ADAPTER": cast("abi-encode", "f(bytes,address,bytes32,uint32,address)", gkr_creation, addr["SETUP"],
                        E["PIN_SETUP_RUNTIME_HASH"], E["PIN_FINAL_PC"], E["VT"])[2:],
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
done
chk "adapter verificationKeyHash() = genesis Airbender key" "$(call "$ADAPTER" 'verificationKeyHash()(bytes32)')" "$VK_AIRBENDER"
chk "adapter VALIDATOR_TIMELOCK = the CTM's ValidatorTimelock" "$(call "$ADAPTER" 'VALIDATOR_TIMELOCK()(address)')" "$VT"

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

echo "== The validator implementations"
# One line per upgraded proxy: name, proxy, live implementation (the output's), new implementation.
echo "ValidatorTimelock $VT $OLD_VT_IMPL $VT_IMPL" > "$S/upgrades.txt"
chk "the output's old multisig validator implementations: one per listed multisig validator" \
  "$(wc -w <<< "$OLD_EMV_IMPLS" | tr -d ' ')" "$(wc -w <<< "$MULTISIGS" | tr -d ' ')"
i=0
for m in $MULTISIGS; do
  i=$((i + 1))
  echo "EraMultisigValidator $m $(cut -d ' ' -f "$i" <<< "$OLD_EMV_IMPLS") $EMV_IMPL" >> "$S/upgrades.txt"
done
[ -n "$MULTISIGS" ] || chk "no multisig validator listed: era_multisig_validator_implementation_addr = 0" "$EMV_IMPL" "$ZERO"
# A proxy upgrade must not drop a function: compares the dispatchers' selectors (PUSH4 then EQ) of both runtimes.
cat > "$S/dropped.py" <<'PYDROPPED'
import sys
def selectors(path):
    code, found, i = bytes.fromhex(open(path).read().strip()[2:]), set(), 0
    while i < len(code):
        op = code[i]
        width = op - 0x5f if 0x60 <= op <= 0x7f else 0
        if width == 4 and i + 5 < len(code) and code[i + 5] == 0x14:
            found.add("0x" + code[i + 1:i + 5].hex())
        i += 1 + width
    return found
old, new = selectors(sys.argv[1]), selectors(sys.argv[2])
if not old or not new:
    sys.exit("no code")
print(" ".join(sorted(old - new)) or "none")
PYDROPPED
while read -r name proxy old new <&3; do
  # ProxyAdmin.upgrade replaces whatever is there: before governance the proxy must still be on the output's old one.
  cur=$(cast storage "$proxy" "$IMPLEMENTATION_SLOT" --rpc-url "$RPC" 2> /dev/null) || cur=
  cur=$(lc "0x${cur: -40}")
  if [ "$cur" = "$(lc "$old")" ]; then
    echo "  OK   $name $proxy: still on the output's old implementation $old"
  elif [ "$cur" = "$(lc "$new")" ]; then
    echo "  OK   $name $proxy: already on the new implementation (governance executed)"
  else
    fail "$name $proxy: implementation $cur is neither the output's old $old nor its new $new: regenerate"
  fi
  chk "$name $proxy: new implementation $new: BRIDGE_HUB = the bridgehub" "$(call "$new" 'BRIDGE_HUB()(address)')" "$BRIDGEHUB"
  differs "$name $proxy: the new implementation is not the live one" "$new" "$old"
  cast code "$old" --rpc-url "$RPC" > "$S/old_code.hex" 2> /dev/null || : > "$S/old_code.hex"
  cast code "$new" --rpc-url "$RPC" > "$S/new_code.hex" 2> /dev/null || : > "$S/new_code.hex"
  chk "$name $proxy: the new implementation keeps every function of the live one $old (selectors dropped)" \
    "$(python3 "$S/dropped.py" "$S/old_code.hex" "$S/new_code.hex" 2>&1)" none
done 3< "$S/upgrades.txt"

echo "== Upstream's v3 fixture proof"
# 109 KB of calldata: built into request files and posted by curl, never passed as an argument. v3req.py's encoding is
# checked against cast's on a short proof first.
FIXTURE=$WT/test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex
SIG_SUBMIT_PROOF='submitProof(address,bytes)'
SIG_VT_SUBMIT='submitAirbenderV3Proof(address,bytes)'
export SEL_SUBMIT_PROOF SEL_VT_SUBMIT
SEL_SUBMIT_PROOF=$(cast sig "$SIG_SUBMIT_PROOF")
SEL_VT_SUBMIT=$(cast sig "$SIG_VT_SUBMIT")
cat > "$S/v3req.py" <<'PYV3REQ'
# v3req.py PROOF_HEX_FILE KIND CHAIN TO FROM — the eth_call request (eth_sendTransaction with V3_SEND=1; with TO = -,
# the calldata) sending the proof by KIND: gkr (the raw GkrWhirVerifier calldata), adapter (submitProof), vt
# (submitAirbenderV3Proof).
import json, os, re, sys
path, kind, chain, to, sender = sys.argv[1:]
data = open(path).read().strip().removeprefix("0x")
if not re.fullmatch(r"([0-9a-fA-F]{2})+", data):
    sys.exit("proof: not hex")
proof = bytes.fromhex(data)
word = lambda n: n.to_bytes(32, "big")
address = lambda a: bytes(12) + bytes.fromhex(a[2:])
def encode(selector, args):
    # args: ("w", 32-byte word) or ("b", bytes); dynamic values go to the tail in order.
    head, tail = b"", b""
    for kind_, value in args:
        if kind_ == "w":
            head += value
        else:
            head += word(32 * len(args) + len(tail))
            tail += word(len(value)) + value + bytes(-len(value) % 32)
    return bytes.fromhex(os.environ[selector][2:]) + head + tail
calldata = {
    "gkr": lambda: proof,
    "adapter": lambda: encode("SEL_SUBMIT_PROOF", [("w", address(chain)), ("b", proof)]),
    "vt": lambda: encode("SEL_VT_SUBMIT", [("w", address(chain)), ("b", proof)]),
}[kind]()
if to == "-":
    print("0x" + calldata.hex())
else:
    # EIP-7825's cap: a real submission must fit it too.
    tx = {"from": sender, "to": to, "data": "0x" + calldata.hex(), "gas": hex(int(os.environ["TX_GAS_CAP"]))}
    send = os.environ.get("V3_SEND") == "1"
    print(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "eth_sendTransaction" if send else "eth_call",
                      "params": [tx] if send else [tx, "latest"]}))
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
cat > "$S/result.py" <<'PYRESULT'
# result.py RESPONSE — what a successful eth_call or eth_sendTransaction returned.
import json, sys
r = json.load(open(sys.argv[1]))
if "result" not in r:
    sys.exit(f"failed: {json.dumps(r.get('error'))[:200]}")
print(r["result"])
PYRESULT
echo 0xdeadbeef > "$S/short_proof.hex"
chk "v3req.py's submitProof encoding = cast's" "$(python3 "$S/v3req.py" "$S/short_proof.hex" adapter "$VT" - -)" \
  "$(cast calldata "$SIG_SUBMIT_PROOF" "$VT" 0xdeadbeef)"
chk "v3req.py's submitAirbenderV3Proof encoding = cast's" "$(python3 "$S/v3req.py" "$S/short_proof.hex" vt "$VT" - -)" \
  "$(cast calldata "$SIG_VT_SUBMIT" "$VT" 0xdeadbeef)"
# fixture_post FROM TO KIND CHAIN — posts the fixture sent by KIND; the response lands in $S/fixture_response.json.
fixture_post() {
  python3 "$S/v3req.py" "$FIXTURE" "$3" "$4" "$2" "$1" > "$S/fixture_request.json" || { echo "request not built"; return 1; }
  curl -sS --max-time 120 -H 'Content-Type: application/json' --data-binary "@$S/fixture_request.json" "$RPC" \
    > "$S/fixture_response.json" 2> "$S/fixture.err" || { echo "post: $(head -c 200 "$S/fixture.err")"; return 1; }
}
# fixture_call LABEL FROM TO KIND CHAIN EXPECTED — must revert with exactly EXPECTED (revert data); an empty EXPECTED
# accepts any revert.
fixture_call() {
  local got
  got=$(fixture_post "$2" "$3" "$4" "$5") || { fail "$1: $got"; return 0; }
  got=$(python3 "$S/revert.py" "$S/fixture_response.json" 2>&1) || { fail "$1: $got"; return 0; }
  if [ -z "$6" ]; then echo "  OK   $1 ($got)"; else chk "$1" "${got#revert }" "$6"; fi
}
# fixture_returns LABEL FROM TO KIND CHAIN EXPECTED — must return exactly EXPECTED.
fixture_returns() {
  local got
  got=$(fixture_post "$2" "$3" "$4" "$5") || { fail "$1: $got"; return 0; }
  got=$(python3 "$S/result.py" "$S/fixture_response.json" 2>&1) || { fail "$1: $got"; return 0; }
  chk "$1" "$got" "$6"
}
EXPECTED_UNACCEPTED=$(cast sig 'UnacceptedChainHash(bytes32)')${FIXTURE_CHAIN_HASH#0x}
fixture_returns "the fixture sent to GkrWhirVerifier directly: verified, returns (public input, chain hash)" \
  "$ANYONE" "$GKR" gkr "$ZERO" "$(cast abi-encode 'f(bytes32,bytes32)' "$FIXTURE_PUBLIC_INPUT" "$FIXTURE_CHAIN_HASH")"
fixture_call "adapter.submitProof(fixture) from the ValidatorTimelock: verified, then UnacceptedChainHash(its chain hash)" \
  "$VT" "$ADAPTER" adapter "$ZERO" "$EXPECTED_UNACCEPTED"
reverts "adapter.submitProof from anyone else reverts with Unauthorized" \
  "$ANYONE" "$ADAPTER" "$(cast calldata "$SIG_SUBMIT_PROOF" "$ZERO" 0x)" 'Unauthorized(address)'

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
: > "$S/chains.txt"
for id in $CHAIN_IDS; do
  fact DIAMOND "$CTM" 'getZKChain(uint256)(address)' "$id"
  fact CHAIN_ADMIN "$CTM" 'getChainAdmin(uint256)(address)' "$id"
  fact CHAIN_ADMIN_OWNER "$CHAIN_ADMIN" 'owner()(address)'
  n=$(call "$VT" 'getRoleMemberCount(address,bytes32)(uint256)' "$DIAMOND" "$UPGRADER_ROLE" | first) || n=
  case "$n" in '' | *[!0-9]*) die "chain $id: UPGRADER_ROLE member count unreadable" ;; 0) UPGRADER=$ZERO ;;
    *) fact UPGRADER "$VT" 'getRoleMember(address,bytes32,uint256)(address)' "$DIAMOND" "$UPGRADER_ROLE" 0 ;; esac
  echo "$id $DIAMOND $CHAIN_ADMIN $CHAIN_ADMIN_OWNER $UPGRADER" >> "$S/chains.txt"
done
FIRST_ID=${CHAIN_IDS%% *}
word BASE_TOKEN "$BRIDGEHUB" 'baseTokenAssetId(uint256)(bytes32)' "$FIRST_ID"
export PUH BH_ADMIN INITIAL_CUT_HASH FDD_HASH BASE_TOKEN MAX_UINT
PROVER_ROLE=$(cast keccak PROVER_ROLE)
# slot_address NAME PROXY SLOT — an EIP-1967 address slot, exported; a failed read or a zero stops the run.
slot_address() {
  local w
  w=$(cast storage "$2" "$3" --rpc-url "$RPC" 2> "$S/fact.err") || w=
  [[ $w =~ ^0x0{24}([0-9a-fA-F]{40})$ ]] || die "$1 unreadable (${w:-no answer}): slot $3 of $2"
  local a=0x${BASH_REMATCH[1]}
  [ "$a" != "$ZERO" ] || die "$1 is zero: slot $3 of $2"
  export "$1=$a"
}
slot_address PROXY_ADMIN "$VT" "$ADMIN_SLOT"
fact PROXY_ADMIN_OWNER "$PROXY_ADMIN" 'owner()(address)'
slot_address LIVE_VT_IMPL "$VT" "$IMPLEMENTATION_SLOT"
LIVE_EMV_IMPLS=
for m in $MULTISIGS; do
  slot_address LIVE_EMV_IMPL "$m" "$IMPLEMENTATION_SLOT"
  LIVE_EMV_IMPLS="$LIVE_EMV_IMPLS $LIVE_EMV_IMPL"
done
LIVE_EMV_IMPLS=${LIVE_EMV_IMPLS# }
export PROXY_ADMIN LIVE_VT_IMPL LIVE_EMV_IMPLS

echo "== The inputs against the chain"
FAILED_BEFORE=$FAILED
chk "PUH: the CTM's owner() = the bridgehub's owner()" "$(call "$BRIDGEHUB" 'owner()(address)')" "$PUH"
chk "the CTM's BRIDGE_HUB() = bridgehub_proxy_addr" "$(call "$CTM" 'BRIDGE_HUB()(address)')" "$BRIDGEHUB"
chk "CTM protocolVersion = old" "$(call "$CTM" 'protocolVersion()(uint256)' | first)" "$OLD"
chk "CTM upgradeCutHash(old) = 0: no upgrade registered yet" "$(call "$CTM" 'upgradeCutHash(uint256)(bytes32)' "$OLD")" \
  0x0000000000000000000000000000000000000000000000000000000000000000
chk "CTM protocolVersionVerifier(new) = 0: no verifier registered yet" "$(call "$CTM" 'protocolVersionVerifier(uint256)(address)' "$NEW")" "$ZERO"
chk "old verifier IS_TESTNET_VERIFIER = testnet_verifier" "$(call "$OLD_VERIFIER" 'IS_TESTNET_VERIFIER()(bool)')" "$TESTNET_LC"
chk "the validators' ProxyAdmin $PROXY_ADMIN is the PUH's" "$PROXY_ADMIN_OWNER" "$PUH"
for m in $MULTISIGS; do
  slot_address EMV_ADMIN "$m" "$ADMIN_SLOT"
  chk "multisig validator $m: ProxyAdmin = the ValidatorTimelock's" "$EMV_ADMIN" "$PROXY_ADMIN"
  chk "multisig validator $m: validatorTimelock() = the CTM's" "$(call "$m" 'validatorTimelock()(address)')" "$VT"
done
while read -r id diamond admin owner upgrader <&3; do
  chk "chain $id: the bridgehub's chainTypeManager = the CTM" "$(call "$BRIDGEHUB" 'chainTypeManager(uint256)(address)' "$id")" "$CTM"
  chk "chain $id: protocol version = old" "$(call "$diamond" 'getProtocolVersion()(uint256)' | first)" "$OLD"
  chk "chain $id: verifier = the old version's" "$(call "$diamond" 'getVerifier()(address)')" "$OLD_VERIFIER"
  chk "chain $id: settles on L1" "$(call "$diamond" 'getSettlementLayer()(address)')" "$ZERO"
  echo "     chain $id: diamond $diamond, ChainAdmin $admin (owner $owner), UPGRADER_ROLE holder $upgrader," \
    "disabledProofSystems $(call "$diamond" 'disabledProofSystems()((bool,bool))')"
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

def governance():
    stages = {s: calls_of(get("governance_calls", f"stage{s}_calls")) for s in range(3)}
    for s in range(3):
        open(E["S"] + f"/stage{s}.txt", "w").write("".join(f"{c[0]} {c[2]}\n" for c in stages[s]))
    pause, unpause = calldata("pauseMigration()"), calldata("unpauseMigration()")
    patch = calldata("createNewPatchUpgrade(uint256,uint256,uint256,address,address)", E["OLD"], E["MAX_UINT"], E["NEW"],
                     E["VERIFIER"], E["DEFAULT_UPGRADE"])
    check("createNewPatchUpgrade selector", patch[:10], "0x81a8e48e")
    upgrade = lambda proxy, impl: [E["PROXY_ADMIN"], 0, calldata("upgrade(address,address)", proxy, impl)]
    validators = [upgrade(E["VT"], E["VT_IMPL"])]
    validators += [upgrade(m, E["EMV_IMPL"]) for m in E["MULTISIGS"].split()]
    check("stage 0 = [ChainAssetHandler.pauseMigration()]", stages[0], [[E["CAH"], 0, pause]])
    check("stage 1 = [ChainAssetHandler.pauseMigration(), ProxyAdmin.upgrade(proxy, new implementation) for the "
          "ValidatorTimelock and each listed multisig validator, "
          "CTM.createNewPatchUpgrade(old, 2^256-1, new, verifier, DefaultUpgrade)]",
          stages[1], [[E["CAH"], 0, pause]] + validators + [[E["CTM"], 0, patch]])
    check("stage 2 = [ChainAssetHandler.unpauseMigration()]", stages[2], [[E["CAH"], 0, unpause]])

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
        ("state_transition", "validator_timelock_addr", str, E["VT"]),
        ("contracts_config", "validators_proxy_admin", str, E["PROXY_ADMIN"]),
        ("contracts_config", "old_validator_timelock_implementation", str, E["LIVE_VT_IMPL"]),
        ("contracts", "create2_factory_addr", str, E["FACTORY"]), ("contracts", "create2_factory_salt", str, E["SALT"]),
    ]
    bad = [f"{t}.{k}" for t, k, kind, want in keys
           if get(t, k) is None or norm(num(get(t, k)) if kind is num else str(get(t, k))) != norm(num(want) if kind is num else want)]
    check(f"the {len(keys)} other output keys = the env's, the chain's and the genesis' (mismatches listed)", bad, [])
    check("era_multisig_validators = the env's", get("contracts_config", "era_multisig_validators"), E["MULTISIGS"].split())
    check("old_era_multisig_validator_implementations = their live implementations",
          get("contracts_config", "old_era_multisig_validator_implementations"), E["LIVE_EMV_IMPLS"].split())

def chain_calls():
    for cid, diamond, admin, owner, upgrader in chains:
        notify = f"[({E['SN']},0,{calldata('setUpgradeTimestamp(uint256,uint256)', cid, E['TS'])})]"
        inner = calldata(UPGRADE_CHAIN, diamond, E["OLD"], cut)
        sends = {
            "LEGACY_TS_CALLDATA": calldata("setUpgradeTimestamp(uint256,uint256)", E["NEW"], E["TS"]),
            "SN_TS_CALLDATA": calldata(MULTICALL, notify, "true"),
            "VT_CALLDATA": inner,
            "CA_CALLDATA": calldata(MULTICALL, f"[({diamond},0,{inner})]", "true"),
        }
        # Built here from cast's output, never copied from the output being checked: bash sources this file.
        open(E["S"] + f"/chain_{cid}.env", "w").write("".join(f"{k}={v}\n" for k, v in sends.items()))
        print(f"  OK   chain {cid}: calls built")

section("The cut", the_cut)
section("Governance calls", governance)
section("Test calls", test_calls)
section("The output's other keys", other_keys)
section("Each chain's calls, as protocol_ops chain set-upgrade-timestamp and chain upgrade build them", chain_calls)
raise SystemExit(1 if failed else 0)
PYSTATIC
[ -f "$S/expected.env" ] || die "the decoded-output step wrote no expectations"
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
# Each multisig validator's latest HashApproved in the last APPROVAL_WINDOW blocks (root, key, hash): its 2FA state is
# compared across the upgrade. None is a skip; an unreadable answer a failure.
APPROVAL_WINDOW=1000
TOPIC_HASH_APPROVED=$(cast keccak 'HashApproved(bytes32,address,bytes32)')
: > "$S/approvals.txt"
for m in $MULTISIGS; do
  tip=$(cast block-number --rpc-url "$RPC" 2> /dev/null) || tip=
  if [[ ! $tip =~ ^[0-9]+$ ]]; then fail "multisig validator $m: block number unreadable"; continue; fi
  from=$((tip > APPROVAL_WINDOW ? tip - APPROVAL_WINDOW : 0))
  printf '{"jsonrpc":"2.0","id":1,"method":"eth_getLogs","params":[{"address":"%s","topics":["%s"],"fromBlock":"0x%x","toBlock":"latest"}]}' \
    "$m" "$TOPIC_HASH_APPROVED" "$from" > "$S/approvals_request.json"
  curl -sS --max-time 60 -H 'Content-Type: application/json' --data-binary "@$S/approvals_request.json" "$RPC" \
    > "$S/approvals.json" 2> "$S/approvals.err" || : > "$S/approvals.json"
  if ! latest=$(python3 - "$S/approvals.json" 2>&1 <<'PYAPPROVALS'
import json, sys
d = json.load(open(sys.argv[1]))
if "result" not in d:
    sys.exit(f"eth_getLogs: {d.get('error')}")
if d["result"]:
    t = d["result"][-1]["topics"]
    print(t[1], "0x" + t[2][-40:], t[3])
PYAPPROVALS
  ); then
    fail "multisig validator $m: HashApproved logs unreadable: ${latest:0:200} $(head -c 200 "$S/approvals.err")"
  elif [ -z "$latest" ]; then
    skip "multisig validator $m: no HashApproved in the last $APPROVAL_WINDOW blocks, so no 2FA state to compare"
  else
    echo "$m $latest" >> "$S/approvals.txt"
  fi
done
# validators_state — what the validator upgrades must keep: the timelock's owner and delay, every chain's role members
# on it; each multisig validator's owner, timelock, threshold, role members, approval digest and latest approval's
# state. A failed read prints UNREADABLE.
read_or_flag() { call "$@" 2> /dev/null || echo UNREADABLE; }
# roles_of TARGET LABEL — every chain's role members on TARGET.
roles_of() {
  local id diamond role n i
  while read -r id diamond _ <&4; do
    for role in COMMITTER_ROLE PROVER_ROLE EXECUTOR_ROLE REVERTER_ROLE UPGRADER_ROLE; do
      n=$(read_or_flag "$1" 'getRoleMemberCount(address,bytes32)(uint256)' "$diamond" "$(cast keccak "$role")" | first)
      echo "$2 chain $id $role $n"
      [[ $n =~ ^[0-9]+$ ]] || continue
      for ((i = 0; i < n; i++)); do
        echo "  $(read_or_flag "$1" 'getRoleMember(address,bytes32,uint256)(address)' "$diamond" "$(cast keccak "$role")" "$i")"
      done
    done
  done 4< "$S/chains.txt"
}
validators_state() {
  local m root key hash
  echo "timelock owner $(read_or_flag "$VT" 'owner()(address)') delay $(read_or_flag "$VT" 'executionDelay()(uint32)')"
  roles_of "$VT" timelock
  for m in $MULTISIGS; do
    echo "multisig $m owner $(read_or_flag "$m" 'owner()(address)') timelock $(read_or_flag "$m" 'validatorTimelock()(address)')" \
      "threshold $(read_or_flag "$m" 'threshold()(uint256)')" \
      "approvalDigest(1, 2) $(read_or_flag "$m" 'approvalDigest(bytes32,bytes32)(bytes32)' "$(cast to-uint256 1)" "$(cast to-uint256 2)")"
    roles_of "$m" "multisig $m"
    while read -r _ root key hash; do
      echo "multisig $m root $root member $(read_or_flag "$m" 'executionMultisigMember(bytes32)(bool)' "$root")" \
        "key $key used $(read_or_flag "$m" 'usedKeys(address)(bool)' "$key")" \
        "approved $(read_or_flag "$m" 'individualApprovals(bytes32,bytes32)(bool)' "$root" "$hash")" \
        "approvals $(read_or_flag "$m" 'getApprovals(bytes32)(uint256)' "$hash" | first)"
    done < <(grep -i "^$m " "$S/approvals.txt" || true)
  done
}
validators_state > "$S/validators_before.txt"
# A key and an approval are never cleared, so the latest approval's must read true: the comparison isn't vacuous.
while read -r m root key hash; do
  chk "multisig validator $m: the latest HashApproved's key is used and its approval recorded" \
    "$(read_or_flag "$m" 'usedKeys(address)(bool)' "$key"),$(read_or_flag "$m" 'individualApprovals(bytes32,bytes32)(bool)' "$root" "$hash")" \
    true,true
done < "$S/approvals.txt"

for n in 0 1 2; do [ -f "$S/stage$n.txt" ] || die "no stage $n calls from step 4 (see above)"; done
echo "== Before governance"
read -r _ PATCH_DATA < <(tail -1 "$S/stage1.txt" 2> /dev/null) || die "no stage 1 createNewPatchUpgrade call (see step 4)"
reverts "createNewPatchUpgrade without paused migrations reverts with MigrationsNotPaused" "$PUH" "$CTM" "$PATCH_DATA" 'MigrationsNotPaused()'
while read -r id diamond admin owner upgrader <&3; do
  [ -f "$S/chain_$id.env" ] || { fail "chain $id: no calls from step 4 (see above)"; continue; }
  # shellcheck disable=SC1090
  . "$S/chain_$id.env"
  reverts "chain $id: the ServerNotifier timestamp reverts with CutDataForProtocolVersionNotAvailable" \
    "$owner" "$admin" "$SN_TS_CALLDATA" 'CutDataForProtocolVersionNotAvailable(uint256)'
  if [ "$upgrader" = "$ZERO" ]; then
    fail "chain $id: no UPGRADER_ROLE holder on the ValidatorTimelock"
  else
    reverts "chain $id: the ValidatorTimelock upgrade from $upgrader reverts with HashMismatch" \
      "$upgrader" "$VT" "$VT_CALLDATA" 'HashMismatch(bytes32,bytes32)'
  fi
done 3< "$S/chains.txt"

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
TOPIC_CUT_DATA=$(cast keccak "NewUpgradeCutData(uint256,((address,uint8,bool,bytes4[])[],address,bytes))")
python3 - "$S/receipt.json" "$CTM" "$TOPIC_CUT_DATA" "$OLD" "$NEW" "$EXP_CUT_DATA" <<'PYCUTDATA' \
  && echo "  OK   createNewPatchUpgrade emitted NewUpgradeCutData(old, cut) and NewUpgradeCutData(new, cut), cut = the expected one" \
  || fail "NewUpgradeCutData events (protocol_ops chain commands read the cut from them)"
import json, sys
receipt, ctm, topic0, old, new, cut = sys.argv[1:]
logs = [l for l in json.load(open(receipt))["logs"] if l["address"].lower() == ctm.lower() and l["topics"][0] == topic0]
sys.exit(0 if sorted(int(l["topics"][1], 16) for l in logs) == sorted([int(old), int(new)])
         and all(l["data"].lower() == cut.lower() for l in logs) else 1)
PYCUTDATA
while read -r target data <&3; do send "$PUH" "$target" "$data" "stage 2 ${data:0:10} -> $target"; done 3< "$S/stage2.txt"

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

echo "== The validators after governance"
while read -r name proxy _ new <&3; do
  slot_address GOT "$proxy" "$IMPLEMENTATION_SLOT"
  chk "$name $proxy: implementation = $new" "$GOT" "$new"
  slot_address GOT "$proxy" "$ADMIN_SLOT"
  chk "$name $proxy: ProxyAdmin unchanged" "$GOT" "$PROXY_ADMIN"
done 3< "$S/upgrades.txt"
validators_state > "$S/validators_after.txt"
if grep -q UNREADABLE "$S/validators_before.txt" "$S/validators_after.txt"; then
  fail "validator state unreadable: $(grep -h UNREADABLE "$S/validators_before.txt" "$S/validators_after.txt" | head -3)"
elif diff "$S/validators_before.txt" "$S/validators_after.txt" > "$S/validators.diff"; then
  echo "  OK   the timelock's owner, delay and role members, and each multisig validator's owner, timelock," \
    "threshold, role members, approval digest and latest approval, unchanged" \
    "($(grep -c '^  ' "$S/validators_before.txt") role members)"
else
  fail "validator state changed: $(head -c 400 "$S/validators.diff")"
fi
while read -r id diamond _ <&3; do
  chk "chain $id: chainExecutionDelay = 0" "$(call "$VT" 'chainExecutionDelay(address)(uint32)' "$diamond")" 0
  chk "chain $id: getExecutionDelay = executionDelay" "$(call "$VT" 'getExecutionDelay(address)(uint32)' "$diamond")" \
    "$(call "$VT" 'executionDelay()(uint32)')"
done 3< "$S/chains.txt"
# Proxies and implementations alike: initialized, or initializers disabled.
INIT_VT=$(cast calldata 'initialize(address,uint32)' "$ANYONE" 0)
INIT_EMV=$(cast calldata 'initialize(address,uint32,address)' "$ANYONE" 0 "$VT")
for target in "$VT" "$VT_IMPL"; do
  reverts_with "ValidatorTimelock $target: initialize reverts" "$ANYONE" "$target" "$INIT_VT" 'already initialized'
done
for target in $MULTISIGS ${MULTISIGS:+$EMV_IMPL}; do
  reverts_with "EraMultisigValidator $target: initialize reverts" "$ANYONE" "$target" "$INIT_EMV" 'already initialized'
done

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

# The v3 path on an upgraded chain. No input can be recorded here: the adapter records only what the ValidatorTimelock
# submits, and no EraVM v3 proof exists. So the fixture goes through each submit path to the adapter's chain-hash check,
# and the new verifier is shown refusing an unrecorded input. The router reads the policy and the record under its
# caller, so router calls come from the diamond; with Boojum disabled only the Airbender part of the proof is checked.
V3_PI=$(cast keccak "v0.34.2 rehearsal: an Airbender v3 public input")
read -r V3_PI_DEC V3_PI_SHIFTED < <(python3 -c 'import sys; v = int(sys.argv[1], 16); print(v, v >> 32)' "$V3_PI")
ZEROS_24=$(python3 -c 'print(",".join(["0"] * 24))')
V3_INPUTS="[1,$V3_PI_SHIFTED]"
V3_VERIFY=$(cast calldata 'verify(uint256[],uint256[])' "$V3_INPUTS" "[$ERA_MULTI_PROOF_TYPE,$ZEROS_24,$V3_PI_DEC]")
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
# first_prover VALIDATOR DIAMOND — the chain's first PROVER_ROLE holder on VALIDATOR, empty if none.
first_prover() { call "$1" 'getRoleMember(address,bytes32,uint256)(address)' "$2" "$PROVER_ROLE" 0 2> /dev/null || true; }
v3_flow() {
  local id=$1 diamond=$2 admin=$3 owner=$4 prover m n i eoas=0 code
  echo "== Chain $id: upstream's fixture through each submit path, verified, then UnacceptedChainHash"
  # Every PROVER_ROLE holder on the timelock; the node sends from an EOA among them.
  n=$(call "$VT" 'getRoleMemberCount(address,bytes32)(uint256)' "$diamond" "$PROVER_ROLE" | first) || n=
  case "$n" in '' | *[!0-9]*) fail "chain $id: PROVER_ROLE member count unreadable"; n=0 ;; esac
  for ((i = 0; i < n; i++)); do
    prover=$(call "$VT" 'getRoleMember(address,bytes32,uint256)(address)' "$diamond" "$PROVER_ROLE" "$i") || prover=
    if [ -z "$prover" ]; then fail "chain $id: PROVER_ROLE member $i unreadable"; continue; fi
    code=$(code_of "$prover")
    [ "${#code}" -gt 2 ] || eoas=$((eoas + 1))
    fixture_call "chain $id: ValidatorTimelock.submitAirbenderV3Proof from PROVER_ROLE holder $prover" \
      "$prover" "$VT" vt "$diamond" "$EXPECTED_UNACCEPTED"
  done
  reverts "chain $id: ValidatorTimelock.submitAirbenderV3Proof from anyone else reverts with RoleAccessDenied" \
    "$ANYONE" "$VT" "$(cast calldata "$SIG_VT_SUBMIT" "$diamond" 0x)" 'RoleAccessDenied(address,bytes32,address)'
  for m in $MULTISIGS; do
    prover=$(first_prover "$m" "$diamond")
    if [ -z "$prover" ]; then
      fail "chain $id: no PROVER_ROLE holder on multisig validator $m"
    else
      fixture_call "chain $id: multisig validator $m.submitAirbenderV3Proof from its prover $prover" \
        "$prover" "$m" vt "$diamond" "$EXPECTED_UNACCEPTED"
    fi
    # Its provers reach the adapter only if the timelock takes it as a prover.
    [ "$(call "$VT" 'hasRole(address,bytes32,address)(bool)' "$diamond" "$PROVER_ROLE" "$m")" = true ] || continue
    n=$(call "$m" 'getRoleMemberCount(address,bytes32)(uint256)' "$diamond" "$PROVER_ROLE" | first) || n=
    case "$n" in '' | *[!0-9]*) fail "chain $id: PROVER_ROLE member count on multisig validator $m unreadable"; n=0 ;; esac
    for ((i = 0; i < n; i++)); do
      prover=$(call "$m" 'getRoleMember(address,bytes32,uint256)(address)' "$diamond" "$PROVER_ROLE" "$i") || prover=
      if [ -z "$prover" ]; then fail "chain $id: PROVER_ROLE member $i on multisig validator $m unreadable"; continue; fi
      code=$(code_of "$prover")
      [ "${#code}" -gt 2 ] || eoas=$((eoas + 1))
    done
  done
  if [ "$eoas" -gt 0 ]; then
    echo "  OK   chain $id: $eoas EOA provers can submit v3 proofs, on the ValidatorTimelock or through a multisig validator"
  else
    fail "chain $id: no EOA can submit v3 proofs, on the ValidatorTimelock or through a listed multisig validator"
  fi

  echo "== Chain $id: an unrecorded Airbender v3 input through the new verifier, Boojum disabled"
  chk "chain $id: disabledProofSystems = (false, false)" "$(proof_systems "$diamond")" false,false
  set_proof_system "$id" "$diamond" "$admin" "$owner" "$BOOJUM" false
  chk "chain $id: disabledProofSystems = (true, false)" "$(proof_systems "$diamond")" true,false
  chk "adapter: the input is not recorded for chain $id" \
    "$(call "$ADAPTER" 'isVerified(address,bytes32)(bool)' "$diamond" "$V3_PI")" false
  reverts "chain $id: verifier.verify of an unrecorded input reverts with AirbenderVerificationFailed" \
    "$diamond" "$VERIFIER" "$V3_VERIFY" 'AirbenderVerificationFailed()'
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

echo "== Nothing records outside submitProof: the fixture sent to GkrWhirVerifier, and markVerified with Era's chain hash"
# receipt_status HASH — a mined transaction's status (0x1 on success), empty if unreadable.
receipt_status() {
  [[ $1 =~ ^0x[0-9a-fA-F]{64}$ ]] || return 0
  curl -sS --max-time 30 -H 'Content-Type: application/json' \
    --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_getTransactionReceipt\",\"params\":[\"$1\"]}" "$RPC" 2> /dev/null \
    | python3 -c 'import json, sys; print((json.load(sys.stdin).get("result") or {}).get("status", ""))' 2> /dev/null || true
}
# GkrWhirVerifier reports to the adapter's markVerified, which ignores it.
if hash=$(V3_SEND=1 fixture_post "$ANYONE" "$GKR" gkr "$ZERO") \
  && hash=$(python3 "$S/result.py" "$S/fixture_response.json" 2>&1); then
  chk "the fixture sent to GkrWhirVerifier from $ANYONE: mined and succeeded" "$(receipt_status "$hash")" 0x1
else
  fail "the fixture sent to GkrWhirVerifier: ${hash:-no answer}"
fi
# The fixture's chain hash isn't Era's, so also report an Era statement to markVerified directly.
cast rpc anvil_setBalance "$GKR" 0x56BC75E2D63100000 --rpc-url "$RPC" > /dev/null
MARK_ERA=$(cast calldata 'markVerified(bytes32,bytes32)' "$V3_PI" "$SRC_CHAIN_HASH_0")
send "$GKR" "$ADAPTER" "$MARK_ERA" "adapter.markVerified(input, CHAIN_HASH_0) from GkrWhirVerifier"
send "$ANYONE" "$ADAPTER" "$MARK_ERA" "adapter.markVerified(input, CHAIN_HASH_0) from $ANYONE"
for who in "$ANYONE" "$GKR" "$ZERO" $(cut -d ' ' -f 2 "$S/chains.txt"); do
  chk "adapter: neither input is recorded for $who" \
    "$(call "$ADAPTER" 'isVerified(address,bytes32)(bool)' "$who" "$FIXTURE_PUBLIC_INPUT"),$(call "$ADAPTER" \
      'isVerified(address,bytes32)(bool)' "$who" "$V3_PI")" false,false
done

while read -r id diamond admin owner upgrader <&3; do
  [ -f "$S/chain_$id.env" ] || { fail "chain $id: no calls from step 4 (see above)"; continue; }
  # shellcheck disable=SC1090
  . "$S/chain_$id.env"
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
  prover=$(first_prover "$VT" "$diamond")
  [ -z "$prover" ] || fixture_call "chain $id: before its upgrade, submitAirbenderV3Proof reverts (v0.34.1's verifier)" \
    "$prover" "$VT" vt "$diamond" ""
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
  for m in $MULTISIGS; do
    echo "== Chain $id: upgrade through multisig validator $m, from its UPGRADER_ROLE holder (the node's path there)"
    m_upgrader=$(call "$m" 'getRoleMember(address,bytes32,uint256)(address)' "$diamond" "$UPGRADER_ROLE" 0 2> /dev/null) || m_upgrader=
    if [ -z "$m_upgrader" ]; then
      skip "chain $id: no UPGRADER_ROLE holder on multisig validator $m; the node can't upgrade through it"
      continue
    fi
    SNAPSHOT=$(cast rpc evm_snapshot --rpc-url "$RPC" | python3 "$S/unwrap.py")
    send "$m_upgrader" "$m" "$VT_CALLDATA" "chain $id: multisig validator $m.upgradeChainFromVersion from $m_upgrader"
    after_upgrade "chain $id (multisig validator $m)" "$id" "$diamond" "$S/before_$id.txt"
    [ "$(cast rpc evm_revert "$SNAPSHOT" --rpc-url "$RPC" | python3 "$S/unwrap.py")" = "true" ] || die "evm_revert($SNAPSHOT) failed"
    chk "chain $id: back on old after evm_revert" "$(call "$diamond" 'getProtocolVersion()(uint256)' | first)" "$OLD"
  done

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
