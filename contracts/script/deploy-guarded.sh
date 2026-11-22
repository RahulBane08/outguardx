#!/bin/bash
# deploy-guarded.sh: the ONLY supported way to deploy the stack to a real chain. Procedure (README "Guarded deploy"):
#   0  chain checks: chain id must be 196; a real X Layer (anything that is not a local anvil fork) is REFUSED unless --i-really-mean-mainnet
#   1  DRY RUN: the exact deployment simulated WITHOUT --broadcast against the RPC's current state (same flags, incl. --gas-estimate-multiplier 110)
#   2  PLAN CHECK, before any broadcast: every planned tx gas LIMIT must be < GUARD_MAX_LIMIT (16,000,000), <= the current block gasLimit, and
#      >= its measured minimum successful limit + headroom (deploy/gas-minima.json). Any violation, missing file or unmeasured tx type: exit 1, nothing sent
#   3  BROADCAST of the identical plan (deployer nonce re-checked right before; plan compared afterwards)
#   4  POST-CHECK: every receipt status 1 and gasUsed < limit; tx plan + receipts written to the report file
# Usage:  PK=<deployer key> [OWNER=.. TREASURY=..] script/deploy-guarded.sh --rpc <url> [--report <file>] [--plan-only] [--i-really-mean-mainnet]
# Env knobs: GUARD_MAX_LIMIT (16000000), GUARD_HEADROOM_BPS (default from the minima file, 500), GUARD_MINIMA (deploy/gas-minima.json),
#            GUARD_FORGE_FLAGS (extra forge flags, same for dry run and broadcast), GUARD_ASSUME_NOT_FORK=1 (test hook: only makes the guard stricter).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
RPC=; REPORT=; PLAN_ONLY=0; MAINNET_OK=0
while [ $# -gt 0 ]; do case "$1" in
  --rpc) RPC=${2:-}; shift 2;; --report) REPORT=${2:-}; shift 2;; --plan-only) PLAN_ONLY=1; shift;;
  --i-really-mean-mainnet) MAINNET_OK=1; shift;; *) echo "unknown arg $1" >&2; exit 2;; esac; done
[ -n "$RPC" ] || { echo "--rpc required" >&2; exit 2; }
[ -n "${PK:-}" ] || { echo "PK (deployer key, env) required" >&2; exit 2; }
for t in forge cast jq python3; do command -v $t >/dev/null || { echo "missing tool $t" >&2; exit 1; }; done
GUARD_PY=${GUARD_PY:-script/deploy_guard.py}   # (mutation tests point this at a scratch copy)
MAXL=${GUARD_MAX_LIMIT:-16000000}
MINIMA=${GUARD_MINIMA:-deploy/gas-minima.json}
[ -s "$MINIMA" ] || { echo "REFUSE: minima file $MINIMA missing or empty" >&2; exit 1; }
BPS=${GUARD_HEADROOM_BPS:-$(jq -r '.headroomBps' "$MINIMA")}
[[ "$BPS" =~ ^[0-9]+$ ]] || { echo "REFUSE: bad headroom bps" >&2; exit 1; }
OUT=${GUARD_OUT:-${TMPDIR:-/tmp}/outguardx-guarded.$$}; mkdir -p "$OUT"
REPORT=${REPORT:-$OUT/deploy-report.json}
DEPLOYER=$(cast wallet address --private-key "$PK") || exit 1

# ---- step 0: chain / mainnet gate (read-only RPC calls only)
CID=$(cast chain-id --rpc-url "$RPC") || { echo "REFUSE: cannot read chain id" >&2; exit 1; }
[ "$CID" = "196" ] || { echo "REFUSE: chain id $CID, this stack deploys to X Layer (196) only" >&2; exit 1; }
LOCAL=0   # a local anvil fork of 196: loopback RPC host AND the anvil-only RPC method answers
case "$RPC" in http://127.0.0.1:*|http://localhost:*) cast rpc --rpc-url "$RPC" anvil_nodeInfo >/dev/null 2>&1 && LOCAL=1;; esac
[ "${GUARD_ASSUME_NOT_FORK:-0}" = "1" ] && LOCAL=0
if [ "$LOCAL" = 1 ]; then export FORK=1; echo "chain 196 = LOCAL anvil fork ($RPC): FORK=1"
else
  unset FORK   # a caller-supplied FORK=1 must never reach a real chain
  [ "$MAINNET_OK" = 1 ] || { echo "REFUSE: chain id 196 on a non-local RPC ($RPC) is mainnet; pass --i-really-mean-mainnet (and CONFIRM_MAINNET=1) to deploy there" >&2; exit 1; }
  echo "MAINNET deploy acknowledged by --i-really-mean-mainnet"
fi
export PK
FLAGS=(--rpc-url "$RPC" --private-key "$PK" --threads 2 --slow --gas-estimate-multiplier 110 ${GUARD_FORGE_FLAGS:-})
export FOUNDRY_BROADCAST="$OUT/broadcast"   # private broadcast dir: never read a stale run-latest.json from an older deploy
rm -rf "$OUT/broadcast"
DRY="$OUT/broadcast/DeployStack.s.sol/196/dry-run/run-latest.json"
BC="$OUT/broadcast/DeployStack.s.sol/196/run-latest.json"

# ---- step 1: dry run, no --broadcast
echo "== step 1: dry run (no broadcast) against $RPC block $(cast block-number --rpc-url "$RPC")"
N0=$(cast nonce --rpc-url "$RPC" "$DEPLOYER")
forge script script/DeployStack.s.sol:DeployStack "${FLAGS[@]}" > "$OUT/dry.log" 2>&1 || { echo "REFUSE: dry run failed, see $OUT/dry.log" >&2; tail -5 "$OUT/dry.log" >&2; exit 1; }
[ -s "$DRY" ] || { echo "REFUSE: no dry-run plan file $DRY" >&2; exit 1; }

# ---- step 2: plan check BEFORE any broadcast
echo "== step 2: plan check (limit < $MAXL, <= block gasLimit, >= measured minimum + $BPS bps)"
BGL=$(cast block latest --field gasLimit --rpc-url "$RPC") || { echo "REFUSE: cannot read block gas limit" >&2; exit 1; }
python3 -I "$GUARD_PY" plan "$DRY" "$MINIMA" "$MAXL" "$BGL" "$BPS" || { echo "REFUSED before broadcast: nothing was sent (deployer nonce $N0)" >&2; exit 1; }
[ "$PLAN_ONLY" = 1 ] && { echo "plan-only: OK, nothing broadcast"; exit 0; }

# ---- step 3: broadcast the identical plan
N1=$(cast nonce --rpc-url "$RPC" "$DEPLOYER")
[ "$N1" = "$N0" ] || { echo "REFUSE: deployer nonce moved $N0 -> $N1 since the dry run; re-run the procedure" >&2; exit 1; }
echo "== step 3: broadcast (identical flags)"
forge script script/DeployStack.s.sol:DeployStack "${FLAGS[@]}" --broadcast > "$OUT/broadcast.log" 2>&1 || { echo "BROADCAST FAILED, see $OUT/broadcast.log" >&2; tail -5 "$OUT/broadcast.log" >&2; exit 1; }
[ -s "$BC" ] || { echo "no broadcast file $BC" >&2; exit 1; }

# ---- step 4: post-checks + report
echo "== step 4: post-check (plan identical, receipts status 1, gasUsed < limit)"
python3 -I "$GUARD_PY" compare "$DRY" "$BC" || exit 1
python3 -I "$GUARD_PY" receipts "$BC" "$RPC" "$REPORT" "$DRY" || exit 1
echo "GUARDED DEPLOY OK; report $REPORT"
