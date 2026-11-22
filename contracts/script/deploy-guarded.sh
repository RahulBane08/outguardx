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
# Usage:  PK=<deployer key> [OWNER=.. TREASURY=..] script/deploy-guarded.sh --rpc <url> [--report <file>] [--plan-only] [--dry-only] [--i-really-mean-mainnet]
# Env knobs: GUARD_MAX_LIMIT (16000000), GUARD_HEADROOM_BPS (default from the minima file, 150; applies to min+bps txs only), GUARD_MINIMA (deploy/gas-minima.json),
#            GUARD_FORGE_FLAGS (extra forge flags for the dry run), GUARD_GAS_PRICE (50000000) / GUARD_PRIORITY_PRICE (1000000) fees recorded in the plan,
#            GUARD_TEST_HOOK (test only, honoured on a local anvil fork only), GUARD_ASSUME_NOT_FORK=1 (test hook: only makes the guard stricter).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
RPC=; REPORT=; PLAN_ONLY=0; DRY_ONLY=0; MAINNET_OK=0
while [ $# -gt 0 ]; do case "$1" in
  --rpc) RPC=${2:-}; shift 2;; --report) REPORT=${2:-}; shift 2;; --plan-only) PLAN_ONLY=1; shift;; --dry-only) DRY_ONLY=1; shift;;
  --i-really-mean-mainnet) MAINNET_OK=1; shift;; *) echo "unknown arg $1" >&2; exit 2;; esac; done
[ -n "$RPC" ] || { echo "--rpc required" >&2; exit 2; }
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
python3 -I "$GUARD_PY" checkbinding "$MINIMA" || exit 1   # minima bound to the src / config / tool hashes they were measured on
fi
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
  unset FORK GUARD_ALLOW_HOOK GUARD_TEST_HOOK   # a caller-supplied FORK=1 must never reach a real chain
  [ "$MAINNET_OK" = 1 ] || { echo "REFUSE: chain id 196 on a non-local RPC ($RPC) is mainnet; pass --i-really-mean-mainnet (and CONFIRM_MAINNET=1) to deploy there" >&2; exit 1; }
  echo "MAINNET deploy acknowledged by --i-really-mean-mainnet"
fi
export PK
FLAGS=(--rpc-url "$RPC" --private-key "$PK" --threads 2 --slow --gas-estimate-multiplier 110 --with-gas-price "$GP" --priority-gas-price "$PP" ${GUARD_FORGE_FLAGS:-})
export FOUNDRY_BROADCAST="$OUT/broadcast"   # private broadcast dir: never read a stale run-latest.json from an older deploy
rm -rf "$OUT/broadcast"
DRY="$OUT/broadcast/DeployStack.s.sol/196/dry-run/run-latest.json"
PLAN="$OUT/plan.json"; BC="$OUT/sent.json"

# ---- step 1: dry run, no --broadcast
echo "== step 1: dry run (no broadcast) against $RPC block $(cast block-number --rpc-url "$RPC")"
N0=$(cast nonce --rpc-url "$RPC" "$DEPLOYER")
forge script script/DeployStack.s.sol:DeployStack "${FLAGS[@]}" > "$OUT/dry.log" 2>&1 || { echo "REFUSE: dry run failed, see $OUT/dry.log" >&2; tail -5 "$OUT/dry.log" >&2; exit 1; }
[ -s "$DRY" ] || { echo "REFUSE: no dry-run plan file $DRY" >&2; exit 1; }

[ "$DRY_ONLY" = 1 ] && { echo "dry-only: OK, nothing broadcast"; exit 0; }

# ---- step 2: plan check BEFORE any broadcast; writes plan.json = the exact txs that will be sent
echo "== step 2: plan check (limit < $MAXL, <= block gasLimit, >= measured minimum + $BPS bps; tiny txs fixed 100000) -> $PLAN"
BGL=$(cast block latest --field gasLimit --rpc-url "$RPC") || { echo "REFUSE: cannot read block gas limit" >&2; exit 1; }
PO=$(python3 -I "$GUARD_PY" plan "$DRY" "$MINIMA" "$MAXL" "$BGL" "$BPS" "$PLAN" "$DEPLOYER" "$N0" "$GP" "$PP"); PRC=$?
echo "$PO"
[ "$PRC" = 0 ] || { echo "REFUSED before broadcast: nothing was sent (deployer nonce $N0)" >&2; exit 1; }
PLANHASH=$(awk '$1=="PLANHASH"{print $2}' <<<"$PO"); [[ "$PLANHASH" =~ ^[0-9a-f]{64}$ ]] || { echo "REFUSE: no plan hash" >&2; exit 1; }
echo "reviewed plan hash $PLANHASH"
[ "$PLAN_ONLY" = 1 ] && { echo "plan-only: OK, nothing broadcast"; exit 0; }
if [ "$LOCAL" = 1 ] && [ -n "${GUARD_TEST_HOOK:-}" ]; then export GUARD_ALLOW_HOOK=1; "$GUARD_TEST_HOOK" after-review 0; fi

# ---- step 3: send exactly plan.json (no new forge run)
N1=$(cast nonce --rpc-url "$RPC" "$DEPLOYER") || { echo "REFUSE: cannot read nonce" >&2; exit 1; }
[ "$N1" = "$N0" ] || { echo "REFUSE: deployer nonce moved $N0 -> $N1 since the dry run; re-run the procedure" >&2; exit 1; }
echo "== step 3: send the reviewed plan.json, tx by tx (nonce / chain id / plan hash checked before each)"
python3 -I "$GUARD_PY" send "$PLAN" "$PLANHASH" "$RPC" "$BC" || { echo "SEND STOPPED, see above; sent so far in $BC" >&2; exit 1; }

# ---- step 4: post-checks + report
echo "== step 4: post-check (sent plan == dry run, mined txs == plan.json, receipts status 1, gasUsed < limit)"
python3 -I "$GUARD_PY" compare "$DRY" "$BC" "$PLAN" || exit 1
python3 -I "$GUARD_PY" onchain "$PLAN" "$RPC" "$BC" || exit 1
python3 -I "$GUARD_PY" receipts "$BC" "$RPC" "$REPORT" "$DRY" || exit 1
echo "GUARDED DEPLOY OK; report $REPORT"
