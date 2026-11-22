#!/bin/bash
# deploy-guarded.sh: the ONLY supported way to deploy the stack to a real chain. Procedure (README "Guarded deploy"):
#   0  chain checks: chain id must be 196; a real X Layer (anything that is not a local anvil fork) is REFUSED unless --i-really-mean-mainnet
#   1  DRY RUN: the exact deployment simulated WITHOUT --broadcast against the RPC's current state (same flags, incl. --gas-estimate-multiplier 110)
#   2  PLAN CHECK, before any broadcast: every planned tx gas LIMIT must be < GUARD_MAX_LIMIT (16,000,000), <= the current block gasLimit, and
#      >= its measured minimum successful limit + headroom (deploy/gas-minima.json). Any violation, missing file or unmeasured tx type: exit 1, nothing sent
#   3  SEND of EXACTLY the reviewed txs: step 2 writes $OUT/plan.json (to/create, data, value, nonce, chainId, gas limit, sha256 per tx, plan hash);
#      step 3 signs + sends those fields one at a time (cast mktx + publish), no new forge run. Before each tx: chain nonce == planned nonce,
#      chain id == 196, plan.json still has the reviewed plan hash. After each: receipt status 1 and, for a create, contractAddress == planned.
#      Any mismatch: STOP (exit 1, prints what was sent so far)
#   4  POST-CHECK: sent plan == dry run, every mined tx == plan.json, every receipt status 1 and gasUsed < limit; report file written
# Gas limit rule per tx (printed in the plan): measured min < 100,000 = "fixed-100k" (limit 100,000, guard requires min <= 60,000); else "min+bps"
# (limit >= min + headroom bps, < 16,000,000, <= block gasLimit). The measured minima are bound to the source/config/tool hashes (binding in gas-minima.json).
# Two-step flow on a real chain: (1) --plan-only writes plan.json and prints PLANHASH; a human reviews both; (2) --send-plan plan.json --approved <PLANHASH> sends
# exactly that plan. A one-shot run (no flag) is allowed on a LOCAL anvil fork only. GUARD_FORGE_FLAGS is limited to simulation flags (-v.., --slow, --threads N).
# Usage:  PK=<deployer key> [OWNER=.. TREASURY=..] script/deploy-guarded.sh --rpc <url> [--report <file>] [--plan-only] [--dry-only] [--send-plan plan.json --approved <hash> [--accept-fork-plan]] [--i-really-mean-mainnet]
# Env knobs: GUARD_MAX_LIMIT (16000000), GUARD_HEADROOM_BPS (default from the minima file, 150; applies to min+bps txs only), GUARD_MINIMA (deploy/gas-minima.json),
#            GUARD_FORGE_FLAGS (extra forge flags for the dry run), GUARD_GAS_PRICE (50000000) / GUARD_PRIORITY_PRICE (1000000) fees recorded in the plan,
#            GUARD_TEST_HOOK (test only, honoured on a local anvil fork only), GUARD_ASSUME_NOT_FORK=1 (test hook: only makes the guard stricter).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
RPC=; REPORT=; ACCEPT_FORK=0; SEND_PLAN=; APPROVED=; PLAN_ONLY=0; DRY_ONLY=0; MAINNET_OK=0
while [ $# -gt 0 ]; do case "$1" in
  --rpc) RPC=${2:-}; shift 2;; --report) REPORT=${2:-}; shift 2;; --plan-only) PLAN_ONLY=1; shift;; --dry-only) DRY_ONLY=1; shift;;
  --accept-fork-plan) ACCEPT_FORK=1; shift;; --send-plan) SEND_PLAN=${2:-}; shift 2;; --approved) APPROVED=${2:-}; shift 2;;
  --i-really-mean-mainnet) MAINNET_OK=1; shift;; *) echo "unknown arg $1" >&2; exit 2;; esac; done
[ -n "$RPC" ] || { echo "--rpc required" >&2; exit 2; }
if [ -n "$SEND_PLAN" ] || [ -n "$APPROVED" ]; then
  [ -s "$SEND_PLAN" ] && [[ "$APPROVED" =~ ^[0-9a-f]{64}$ ]] || { echo "--send-plan <plan.json> needs --approved <the 64-hex plan hash printed by --plan-only>" >&2; exit 2; }
  [ "$PLAN_ONLY" = 0 ] && [ "$DRY_ONLY" = 0 ] || { echo "--send-plan cannot be combined with --plan-only / --dry-only" >&2; exit 2; }
fi
# GUARD_FORGE_FLAGS: simulation-only allowlist. Anything else (--broadcast, --resume, --unlocked, --private-key, --rpc-url, build flags ...) is refused before forge runs.
read -ra GFF <<<"${GUARD_FORGE_FLAGS:-}"; want=0
for f in ${GFF[@]+"${GFF[@]}"}; do
  if [ "$want" = 1 ]; then [[ "$f" =~ ^[0-9]+$ ]] || { echo "REFUSE: GUARD_FORGE_FLAGS: --threads needs a number, got '$f'" >&2; exit 1; }; want=0; continue; fi
  case "$f" in -v|-vv|-vvv|-vvvv|-vvvvv|--slow) ;; --threads) want=1;; --threads=[0-9]*) ;;
    *) echo "REFUSE: GUARD_FORGE_FLAGS: '$f' is not an allowlisted simulation flag (allowed: -v..-vvvvv, --slow, --threads N); the dry run must never broadcast or change the build" >&2; exit 1;; esac
done
[ "$want" = 0 ] || { echo "REFUSE: GUARD_FORGE_FLAGS: --threads needs a number" >&2; exit 1; }
[ -n "${PK:-}" ] || { echo "PK (deployer key, env) required" >&2; exit 2; }
for t in forge cast jq python3; do command -v $t >/dev/null || { echo "missing tool $t" >&2; exit 1; }; done
GUARD_PY=${GUARD_PY:-script/deploy_guard.py}   # (mutation tests point this at a scratch copy)
MAXL=${GUARD_MAX_LIMIT:-16000000}
MINIMA=${GUARD_MINIMA:-deploy/gas-minima.json}
GP=${GUARD_GAS_PRICE:-50000000}; PP=${GUARD_PRIORITY_PRICE:-1000000}
if [ "$DRY_ONLY" = 0 ]; then   # --dry-only (used by measure-gas-minima.sh) only needs the dry-run file
[ -s "$MINIMA" ] || { echo "REFUSE: minima file $MINIMA missing or empty" >&2; exit 1; }
BPS=${GUARD_HEADROOM_BPS:-$(jq -r '.headroomBps' "$MINIMA")}
[[ "$BPS" =~ ^[0-9]+$ ]] || { echo "REFUSE: bad headroom bps" >&2; exit 1; }
[ "$BPS" -ge 150 ] || { echo "REFUSE: GUARD_HEADROOM_BPS/headroomBps $BPS < 150 (overrides may only add headroom)" >&2; exit 1; }
[[ "$MAXL" =~ ^[0-9]+$ ]] && [ "$MAXL" -le 16000000 ] || { echo "REFUSE: GUARD_MAX_LIMIT $MAXL must be a number <= 16000000 (overrides may only lower it)" >&2; exit 1; }
python3 -I "$GUARD_PY" checkbinding "$MINIMA" || exit 1   # minima bound to the src / config / tool hashes they were measured on
fi
OUT=${GUARD_OUT:-${TMPDIR:-/tmp}/outguardx-guarded.$$}; mkdir -p "$OUT"
REPORT=${REPORT:-$OUT/deploy-report-$(date +%Y%m%dT%H%M%S)-$$.json}
# the report is written to a NEW path: never over a journal (sent-*.json) or any other existing file
[ ! -e "$REPORT" ] || { echo "REFUSE: report path $REPORT already exists (a report must not overwrite a journal or any earlier file)" >&2; exit 1; }
DEPLOYER=$(cast wallet address --private-key "$PK") || exit 1

# ---- step 0: chain / mainnet gate (read-only RPC calls only)
CID=$(cast chain-id --rpc-url "$RPC") || { echo "REFUSE: cannot read chain id" >&2; exit 1; }
[ "$CID" = "196" ] || { echo "REFUSE: chain id $CID, this stack deploys to X Layer (196) only" >&2; exit 1; }
LOCAL=0   # a local anvil fork of 196: loopback RPC host AND the anvil-only RPC method answers
case "$RPC" in http://127.0.0.1:*|http://localhost:*) cast rpc --rpc-url "$RPC" anvil_nodeInfo >/dev/null 2>&1 && LOCAL=1;; esac
[ "${GUARD_ASSUME_NOT_FORK:-0}" = "1" ] && LOCAL=0
if [ "$LOCAL" = 1 ]; then export FORK=1; echo "chain 196 = LOCAL anvil fork ($RPC): FORK=1"
else
  unset FORK GUARD_ALLOW_HOOK GUARD_TEST_HOOK   # a caller-supplied FORK=1 must never reach a real chain
  [ "$MAINNET_OK" = 1 ] || { echo "REFUSE: chain id 196 on a non-local RPC ($RPC) is mainnet; pass --i-really-mean-mainnet (and CONFIRM_MAINNET=1) to deploy there" >&2; exit 1; }
  echo "MAINNET deploy acknowledged by --i-really-mean-mainnet"
fi
export PK
KIND=live; [ "$LOCAL" = 1 ] && KIND=local-fork
if [ -n "$SEND_PLAN" ]; then
  # ---- two-step live send: consume an EXISTING plan.json, only if its hash equals the independently supplied approved hash
  PLAN=$SEND_PLAN; PLANHASH=$APPROVED; BC="$OUT/sent-$(date +%Y%m%dT%H%M%S)-$$.json"
  [ "$LOCAL" = 1 ] && [ -n "${GUARD_TEST_HOOK:-}" ] && export GUARD_ALLOW_HOOK=1
  echo "== send-plan: $PLAN, approved hash $PLANHASH (provenance, nonce / chain id / plan hash / signer checked; plan read once)"
  python3 -I "$GUARD_PY" run "$PLAN" "$PLANHASH" "$RPC" "$BC" "$REPORT" "$MINIMA" "$KIND" "$ACCEPT_FORK" || { echo "SEND/POST-CHECK STOPPED, see above; record in $BC" >&2; exit 1; }
  echo "GUARDED DEPLOY OK; report $REPORT"; exit 0
fi
if [ "$LOCAL" = 0 ] && [ "$PLAN_ONLY" = 0 ] && [ "$DRY_ONLY" = 0 ]; then
  echo "REFUSE: a one-shot run cannot approve its own plan on a real chain. Run --plan-only, review $OUT/plan.json, then: --send-plan <plan.json> --approved <PLANHASH>" >&2; exit 1
fi
FLAGS=(--rpc-url "$RPC" --private-key "$PK" --threads 2 --slow --gas-estimate-multiplier 110 --with-gas-price "$GP" --priority-gas-price "$PP" ${GUARD_FORGE_FLAGS:-})
# PRIVATE working dir per invocation: the dry artifact and the plan live here until the anchor is re-checked; concurrent invocations sharing GUARD_OUT cannot pair
# one run's artifact with another run's anchor. Only the finished plan.json is moved into $OUT (atomic rename).
WORKD=$(mktemp -d "$OUT/run.XXXXXX") || { echo "REFUSE: cannot create a private working dir under $OUT" >&2; exit 1; }
export FOUNDRY_BROADCAST="$WORKD/broadcast"
DRY="$WORKD/broadcast/DeployStack.s.sol/196/dry-run/run-latest.json"
PLAN="$OUT/plan.json"; WPLAN="$WORKD/plan.json"; BC="$OUT/sent-$(date +%Y%m%dT%H%M%S)-$$.json"
# an older published plan must not survive into a run that may refuse; a dir / symlink at the published path is never touched
if [ -L "$PLAN" ] || { [ -e "$PLAN" ] && [ ! -f "$PLAN" ]; }; then echo "REFUSE: $PLAN exists and is not a regular file (dir/symlink): refusing to publish there" >&2; exit 1; fi
rm -f "$PLAN"

# ---- step 1: dry run, no --broadcast
# simulation anchor: head N and its hash are captured BEFORE the dry run; forge is pinned to N; the hash of N is re-read afterwards
HEAD0=$(cast block-number --rpc-url "$RPC") || { echo "REFUSE: cannot read the head block" >&2; exit 1; }
H0=$(cast block "$HEAD0" --field hash --rpc-url "$RPC") || { echo "REFUSE: cannot read the head block hash" >&2; exit 1; }
FLAGS+=(--fork-block-number "$HEAD0")
echo "== step 1: dry run (no broadcast) against $RPC pinned to block $HEAD0 ($H0)"
N0=$(cast nonce --rpc-url "$RPC" "$DEPLOYER")
forge script script/DeployStack.s.sol:DeployStack "${FLAGS[@]}" > "$WORKD/dry.log" 2>&1 || { echo "REFUSE: dry run failed, see $WORKD/dry.log" >&2; tail -5 "$WORKD/dry.log" >&2; exit 1; }
[ -s "$DRY" ] || { echo "REFUSE: no dry-run plan file $DRY" >&2; exit 1; }
cp "$DRY" "$OUT/dry-run.json"   # informational copy (the guard itself reads the private one)

[ "$DRY_ONLY" = 1 ] && { echo "dry-only: OK, nothing broadcast"; exit 0; }

# ---- step 2: plan check BEFORE any broadcast; writes plan.json = the exact txs that will be sent
echo "== step 2: plan check (limit < $MAXL, <= block gasLimit, >= measured minimum + $BPS bps; tiny txs fixed 100000) -> $PLAN"
BGL=$(cast block latest --field gasLimit --rpc-url "$RPC") || { echo "REFUSE: cannot read block gas limit" >&2; exit 1; }
H1=$(cast block "$HEAD0" --field hash --rpc-url "$RPC") || { echo "REFUSE: cannot re-read block $HEAD0" >&2; exit 1; }
[ "$H1" = "$H0" ] || { echo "REFUSE: block $HEAD0 hash changed during the dry run ($H0 -> $H1): chain reorganised, re-run" >&2; exit 1; }
# plan anchor: a live RPC = the pinned block N + its hash; a local fork = its fork block (the history it shares with the live chain)
SB=$HEAD0; SBH=$H0
if [ "$LOCAL" = 1 ]; then F=$(cast rpc --rpc-url "$RPC" anvil_nodeInfo | jq -r '.forkConfig.forkBlockNumber // empty'); if [ -n "$F" ]; then SB=$F; SBH=$(cast block "$SB" --field hash --rpc-url "$RPC") || { echo "REFUSE: cannot read the fork block hash" >&2; exit 1; }; fi; fi
PO=$(python3 -I "$GUARD_PY" plan "$DRY" "$MINIMA" "$MAXL" "$BGL" "$BPS" "$WPLAN" "$DEPLOYER" "$N0" "$GP" "$PP" "$KIND" "$SB" "$SBH"); PRC=$?
echo "$PO"
[ "$PRC" = 0 ] || { echo "REFUSED before broadcast: nothing was sent (deployer nonce $N0)" >&2; exit 1; }
PLANHASH=$(awk '$1=="PLANHASH"{print $2}' <<<"$PO"); [[ "$PLANHASH" =~ ^[0-9a-f]{64}$ ]] || { echo "REFUSE: no plan hash" >&2; exit 1; }
# publish a COPY (no-replace hard link, then drop the staging name); the send below reads the private plan, never the shared path
cp "$WPLAN" "$PLAN.stage.$$" && ln "$PLAN.stage.$$" "$PLAN" && rm -f "$PLAN.stage.$$" || { rm -f "$PLAN.stage.$$"; echo "REFUSE: cannot publish $PLAN (something appeared there)" >&2; exit 1; }
echo "reviewed plan hash $PLANHASH"
[ "$PLAN_ONLY" = 1 ] && { echo "plan-only: OK, nothing broadcast"; exit 0; }
if [ "$LOCAL" = 1 ] && [ -n "${GUARD_TEST_HOOK:-}" ]; then export GUARD_ALLOW_HOOK=1; "$GUARD_TEST_HOOK" after-review 0; fi

# ---- step 3: send exactly plan.json (no new forge run)
N1=$(cast nonce --rpc-url "$RPC" "$DEPLOYER") || { echo "REFUSE: cannot read nonce" >&2; exit 1; }
[ "$N1" = "$N0" ] || { echo "REFUSE: deployer nonce moved $N0 -> $N1 since the dry run; re-run the procedure" >&2; exit 1; }
echo "== step 3: send the reviewed plan.json, tx by tx (nonce / chain id / plan hash checked before each)"
python3 -I "$GUARD_PY" run "$WPLAN" "$PLANHASH" "$RPC" "$BC" "$REPORT" "$MINIMA" "$KIND" "$ACCEPT_FORK" "$DRY" || { echo "SEND/POST-CHECK STOPPED, see above; record in $BC" >&2; exit 1; }
echo "GUARDED DEPLOY OK; report $REPORT"
