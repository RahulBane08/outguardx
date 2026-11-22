#!/bin/bash
# test-deploy-guarded.sh: tests deploy-guarded.sh on a LOCAL anvil fork (anvil test key only; the public RPC is read-only).
# Refusal cases must exit 1 BEFORE any broadcast: the deployer nonce and the block number are unchanged. Happy path last.
# GUARD_SH / GUARD_PY: run a (mutated) scratch copy instead.  Run through safe-run.sh.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
export WORK=${WORK:-${TMPDIR:-/tmp}/outguardx-gtest} PORT=${PORT:-8549}
GSH=${GUARD_SH:-script/deploy-guarded.sh}
rm -rf "$WORK"   # reports/journals are never overwritten, so start clean
source script/lib-fork.sh; trap fork_down EXIT
fails=0; ok() { echo "PASS $*"; }; bad() { echo "FAIL $*"; fails=$((fails+1)); }
fork_up || exit 1
export PK=$ANVIL_PK
state() { echo "$(cast nonce --rpc-url "$RPC" "$ANVIL_ADDR") $(cast block-number --rpc-url "$RPC")"; }
refuse() { # name, expected-text, env... : must exit 1, print the text, and leave nonce + block untouched
  local name=$1 want=$2; shift 2; local s0 s1 out rc
  s0=$(state); out=$(env "$@" GUARD_OUT="$WORK/$name" bash "$GSH" --rpc "$RPC" 2>&1); rc=$?; s1=$(state)
  if [ "$rc" = 1 ] && [ "$s0" = "$s1" ] && grep -q -- "$want" <<<"$out"; then ok "$name: exit 1, text '$want', nonce/block unchanged ($s0)"
  else bad "$name: rc=$rc state $s0 -> $s1 expected text '$want'"; echo "$out" | tail -4; fi
}
# 1  16M threshold made tiny by env: the dry-run plan has limits above it
refuse tiny16M "limit .* >= 1000000" GUARD_MAX_LIMIT=1000000
# 2  headroom so large that every limit is below measured minimum + headroom
refuse belowMin "measured minimum" GUARD_HEADROOM_BPS=100000
# 2b (S27 M1) the small txs (min < 100,000) no longer carry the bps rule: they get a fixed 100,000 limit (checked in test-m123.sh); the bps knob only touches large txs
# 3  chain 196 not recognised as a local fork, no mainnet flag: refused before the dry run
refuse mainnetGate "REFUSE: chain id 196 on a non-local RPC" GUARD_ASSUME_NOT_FORK=1
[ ! -e "$WORK/mainnetGate/dry.log" ] && ok "mainnetGate: refused before the dry run (no dry.log)" || bad "mainnetGate: dry run ran"
# 4  minima file missing: fail closed
refuse noMinima "minima file" GUARD_MINIMA=/nonexistent.json
# 5  same refusals against the REAL public RPC (read-only: chain-id only), no flag: must stop at the mainnet gate
if [ "${SKIP_REAL:-0}" = 1 ]; then echo "SKIP real-RPC gate (mutation runs never touch the real RPC)"; else
s=$(env GUARD_OUT="$WORK/realrpc" bash "$GSH" --rpc https://rpc.xlayer.tech 2>&1); rc=$?
{ [ "$rc" = 1 ] && grep -q "mainnet" <<<"$s" && [ ! -e "$WORK/realrpc/dry.log" ]; } && ok "real RPC chain 196 without the flag: exit 1 at the gate, no dry run" || { bad "real RPC gate rc=$rc"; echo "$s" | tail -3; }
fi
# 6  block gas limit and below-limit plan checks at plan level (synthetic block gas limit 13M < the 14M tape-out limits)
python3 -I "${GUARD_PY:-script/deploy_guard.py}" plan "$WORK/tiny16M/dry-run.json" deploy/gas-minima.json 16000000 13000000 150 > "$WORK/bgl.out" 2>&1; rc=$?
{ [ "$rc" = 1 ] && grep -q "block gas limit" "$WORK/bgl.out"; } && ok "block gasLimit 13M: plan refused" || { bad "block gasLimit check rc=$rc"; tail -3 "$WORK/bgl.out"; }
python3 -I "${GUARD_PY:-script/deploy_guard.py}" plan "$WORK/tiny16M/dry-run.json" deploy/gas-minima.json 16000000 210000000 150 > "$WORK/okplan.out" 2>&1 && ok "plan check passes on the real plan (block gasLimit 210M)" || { bad "plan check should pass"; tail -3 "$WORK/okplan.out"; }
# 6b --plan-only: plan.json is written, exit 0, nothing sent (S27: was uncovered)
s0=$(state); out=$(GUARD_OUT="$WORK/planonly" bash "$GSH" --rpc "$RPC" --plan-only 2>&1); rc=$?
{ [ "$rc" = 0 ] && [ "$s0" = "$(state)" ] && grep -q "plan-only: OK" <<<"$out" && [ "$(jq '.txs|length' "$WORK/planonly/plan.json")" = 28 ] && [ "$(jq '[.txs[]|select(.rule=="fixed-100k")]|length' "$WORK/planonly/plan.json")" = 13 ] && [ "$(jq '[.txs[]|select(.rule=="fixed-100k" and .gas!=100000)]|length' "$WORK/planonly/plan.json")" = 0 ]; } && ok "--plan-only: exit 0, plan.json 28 txs (13 fixed-100k at exactly 100000), nothing sent" || { bad "plan-only rc=$rc"; echo "$out" | tail -4; }
# 6c plan.json edited after review (test hook, local fork only): REFUSED before any send
cat > "$WORK/hook-tamper.sh" <<'SH'
#!/bin/bash
PP=$(ls "$GUARD_OUT"/run.*/plan.json | head -1)   # the private plan the send reads
[ "$1" = "after-review" ] && jq '.txs[1].value="0x1"' "$PP" > "$PP.x" && mv "$PP.x" "$PP"; exit 0
SH
chmod +x "$WORK/hook-tamper.sh"; s0=$(state)
out=$(GUARD_OUT="$WORK/tamper" GUARD_TEST_HOOK="$WORK/hook-tamper.sh" bash "$GSH" --rpc "$RPC" 2>&1); rc=$?
{ [ "$rc" = 1 ] && [ "$s0" = "$(state)" ] && grep -q "plan.json changed since review" <<<"$out"; } && ok "plan.json tampered after review: exit 1, nothing sent" || { bad "tamper rc=$rc"; echo "$out" | tail -3; }
# 7  no refusal in the state so far
n0=$(cast nonce --rpc-url "$RPC" "$ANVIL_ADDR"); [ "$n0" = 0 ] && ok "no tx sent by any refusal (nonce 0)" || bad "nonce $n0 after refusals"
# 8  happy path
out=$(env GUARD_OUT="$WORK/happy" bash "$GSH" --rpc "$RPC" --report "$WORK/happy-report.json" 2>&1); rc=$?
n1=$(cast nonce --rpc-url "$RPC" "$ANVIL_ADDR")
echo "$out" | grep -E "^(GUARDED|receipts|REFUSE)|^max|MISMATCH|FAIL" 
{ [ "$rc" = 0 ] && [ "$n1" = 28 ] && [ "$(jq '.failures|length' "$WORK/happy-report.json")" = 0 ] && [ "$(jq '.receipts|length' "$WORK/happy-report.json")" = 28 ] && [ "$(jq '.transactions|length' "$(ls "$WORK"/happy/sent-*.json | head -1)")" = 28 ]; } && ok "happy path: exit 0, 28 txs sent from plan.json (no new forge run), nonce 0 -> $n1, 28 receipts status 1, report written" || { bad "happy path rc=$rc nonce $n1"; echo "$out" | tail -8; }
# 9  the game opens: the Kernel deployed from plan.json is open (setOpen(true) was the last planned tx)
KERN=$(jq -r .kernel deploy/stack-pending.json); [ "$(cast call --rpc-url "$RPC" "$KERN" "isOpen()(bool)")" = true ] && ok "game opens: kernel $KERN isOpen() == true" || bad "kernel not open"
echo "failures $fails"; [ "$fails" = 0 ]
