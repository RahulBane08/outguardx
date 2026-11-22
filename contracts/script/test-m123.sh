#!/bin/bash
# test-m123.sh: tests the S27 deploy-tooling fixes on a PLAIN local anvil (chain id 196, no fork, anvil public test key only, no network):
#   M1 per-tx limit rule (tiny txs fixed 100,000, min <= 60,000 else REFUSE; large txs min + bps unchanged)
#   M2 the guard sends EXACTLY the reviewed plan.json (tamper / nonce moved / create address / receipt failure -> STOP)
#   M3 gas minima bound to source / config / tool hashes
# deploy-guarded.sh runs end to end with a FAKE forge on PATH that only drops a synthetic dry-run file (the real forge path is covered by
# test-deploy-guarded.sh on the fork). GUARD_PY / GUARD_SH: run a (mutated) scratch copy instead. Run through safe-run.sh.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD
export WORK=${WORK:-${TMPDIR:-/tmp}/outguardx-m123} PORT=${PORT:-8551}
GPY=${GUARD_PY:-script/deploy_guard.py}; GSH=${GUARD_SH:-script/deploy-guarded.sh}
case "$GPY" in /*) ;; *) GPY=$ROOT/$GPY;; esac; case "$GSH" in /*) ;; *) GSH=$ROOT/$GSH;; esac
source script/lib-fork.sh   # constants only (ANVIL_PK / ANVIL_ADDR); fork_up is NOT used
rm -rf "$WORK"; mkdir -p "$WORK"; RPC=http://127.0.0.1:$PORT; export PK=$ANVIL_PK GUARD_PY=$GPY
fails=0; ok() { echo "PASS $*"; }; bad() { echo "FAIL $*"; fails=$((fails+1)); }
ANVIL_PID=; down() { [ -n "$ANVIL_PID" ] && kill "$ANVIL_PID" 2>/dev/null && wait "$ANVIL_PID" 2>/dev/null; ANVIL_PID=; }; trap down EXIT
lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1 && { echo "port $PORT busy"; exit 1; }
anvil --chain-id 196 --port "$PORT" --base-fee 20000000 --gas-price 50000000 --accounts 4 --balance 100000 > "$WORK/anvil.log" 2>&1 & ANVIL_PID=$!
for i in $(seq 1 30); do cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break; sleep 1; done
cast block-number --rpc-url "$RPC" >/dev/null 2>&1 || { echo "anvil did not start"; exit 1; }
nonce() { cast nonce --rpc-url "$RPC" "$ANVIL_ADDR"; }
SNAP=; fresh() { rm -f "$WORK"/sent*.json "$WORK/kc"; [ -n "$SNAP" ] && cast rpc --rpc-url "$RPC" evm_revert "$SNAP" >/dev/null; SNAP=$(cast rpc --rpc-url "$RPC" evm_snapshot | tr -d '"'); }
fresh

# synthetic dry-run + minima generator. 4 txs: 0 create (large), 1 call (tiny), 2 create (large), 3 call (tiny). key=value overrides.
cat > "$WORK/gen.py" <<'PY'
import json, subprocess, sys
dry, mini, dep = sys.argv[1:4]; o = dict(a.split("=") for a in sys.argv[4:])
A0 = subprocess.check_output(["cast", "compute-address", dep, "--nonce", "0"], text=True).split()[-1]
A2 = subprocess.check_output(["cast", "compute-address", dep, "--nonce", "2"], text=True).split()[-1]
init = "0x600060005360016000f3"
def tx(i, to, data, gas, name=None, fn=None, addr=None):
    return {"hash": None, "transactionType": "CREATE" if to is None else "CALL", "contractName": name, "contractAddress": o.get("addr%d" % i, addr), "function": fn,
            "transaction": {"from": dep.lower(), "to": to, "gas": hex(int(o.get("g%d" % i, gas))), "value": "0x0", "nonce": hex(i), "chainId": "0xc4", "input": data}}
txs = [tx(0, None, init, 200000, "Syn", None, A0), tx(1, A0, "0x12345678", 60000), tx(2, None, init, 200000, "Syn2", None, A2), tx(3, A0, "0xaabbccdd", 90000)]
json.dump({"transactions": txs}, open(dry, "w"))
ks = ["create:Syn", "call:selector:0x12345678", "create:Syn2", "call:selector:0xaabbccdd"]; dm = [150000, 30000, 150000, 50000]
json.dump({"headroomBps": 150, "minima": [{"i": i, "tx": ks[i], "min": int(o.get("min%d" % i, dm[i]))} for i in range(4)]}, open(mini, "w"))
PY
# fake forge: --version string (binding input) and a dry run that just copies the synthetic dry-run file
export REAL_FORGE=$(command -v forge) REAL_CAST=$(command -v cast); mkdir -p "$WORK/fakebin"; cat > "$WORK/fakebin/forge" <<'SH'
#!/bin/bash
if [ "$1" = "--version" ]; then echo "forge Version: fake-${FAKE_FORGE_VER:-1}"; exit 0; fi
if [ "$1" = "config" ]; then exec "$REAL_FORGE" "$@"; fi   # the REAL effective config (FOUNDRY_* env overrides show up in it)
echo "$*" >> "$WORK/forge.called"
[ -n "${FAKE_ADVANCE:-}" ] && "$REAL_CAST" rpc --rpc-url "$RPC" anvil_mine 0x2 >/dev/null   # the head moves while forge runs
[ -n "${FAKE_REORG:-}" ] && { "$REAL_CAST" rpc --rpc-url "$RPC" evm_revert "$FAKE_REORG" >/dev/null; "$REAL_CAST" rpc --rpc-url "$RPC" evm_increaseTime 100 >/dev/null; "$REAL_CAST" rpc --rpc-url "$RPC" anvil_mine 0x1 >/dev/null; }
d="$FOUNDRY_BROADCAST/DeployStack.s.sol/196/dry-run"; mkdir -p "$d"; cp "$SYN_DRY" "$d/run-latest.json"
# stamp this run's artifact with the block forge ran at (tx 1 value), so a plan paired with another run's artifact is detectable
jq --arg v "$(printf '0x%x' "$("$REAL_CAST" block-number --rpc-url "$RPC")")" '.transactions[1].transaction.value=$v' "$d/run-latest.json" > "$d/x" && mv "$d/x" "$d/run-latest.json"
[ -n "${FAKE_PAUSE:-}" ] && { touch "$FAKE_PAUSE.started"; while [ ! -e "$FAKE_PAUSE.go" ]; do sleep 0.2; done; }   # hold this dry run open
exit 0
SH
chmod +x "$WORK/fakebin/forge"
DRY=$WORK/dry.json; MIN=$WORK/minima.json; export SYN_DRY=$DRY
gen() { python3 -I "$WORK/gen.py" "$DRY" "$MIN" "$ANVIL_ADDR" "$@"; }
bind() { PATH="$WORK/fakebin:$PATH" python3 -I "$GPY" binding > "$WORK/b.json" && jq --slurpfile b "$WORK/b.json" '.binding=$b[0]' "$MIN" > "$MIN.x" && mv "$MIN.x" "$MIN"; }
simargs() { local b; b=$(cast block-number --rpc-url "$RPC"); echo "local-fork $b $(cast block "$b" --field hash --rpc-url "$RPC")"; }
planf() { python3 -I "$GPY" plan "$DRY" "$MIN" 16000000 210000000 "${BPS:-150}" "$1" "$ANVIL_ADDR" 0 50000000 1000000 $(simargs); }
reviewed() { jq -r .planHash "$1"; }

echo "== M1 limit rule"
gen; planf "$WORK/p1.json" > "$WORK/p1.out"; rc=$?
{ [ "$rc" = 0 ] && [ "$(jq -c '[.txs[].gas]' "$WORK/p1.json")" = "[200000,100000,200000,100000]" ] && [ "$(jq -c '[.txs[].rule]' "$WORK/p1.json")" = '["min+bps","fixed-100k","min+bps","fixed-100k"]' ] \
  && grep -c "fixed-100k" "$WORK/p1.out" | grep -q '^2$'; } && ok "tiny txs planned at 100,000 (rule fixed-100k printed), large txs keep the dry-run limit (min+bps)" || { bad "tiny limit rule rc=$rc"; cat "$WORK/p1.out" | tail -6; }
expect() { # name text rc args... : plan refused/accepted with text
  local n=$1 want=$2 erc=$3; shift 3; gen "$@"; planf "$WORK/$n.json" > "$WORK/$n.out" 2>&1; local r=$?
  if [ "$r" = "$erc" ] && { [ -z "$want" ] || grep -q -- "$want" "$WORK/$n.out"; }; then ok "$n: rc $r ${want:+text '$want'}"; else bad "$n: rc=$r (want $erc) text '$want'"; tail -3 "$WORK/$n.out"; fi; }
expect tiny70k "tiny tx (fixed-100k rule) has measured minimum 70000 > 60000" 1 min1=70000
expect tiny60k "" 0 min1=60000
expect tiny60001 "tiny tx (fixed-100k rule)" 1 min1=60001
expect tiny99999 "tiny tx (fixed-100k rule)" 1 min3=99999
expect min100k "measured minimum" 1 min1=100000 g1=60000     # min 100000 is NOT tiny: min+bps rule, dry limit 60000 < 101500
expect largeEdgeOK "" 0 min0=197000                           # need 197000*1.015 = 199955 <= 200000
expect largeEdgeBad "limit 200000 < measured minimum 197100 + 150 bps headroom = 200057" 1 min0=197100
gen; BPS=170 planf "$WORK/bps170.json" >/dev/null 2>&1 && ok "bps 170: tiny txs no longer carry the bps rule (only large txs are checked against it)" || bad "bps 170 refused"
BPS=100000 planf "$WORK/bps1e5.json" > "$WORK/bps1e5.out" 2>&1; { [ $? = 1 ] && grep -q "measured minimum" "$WORK/bps1e5.out"; } && ok "huge bps still refuses the large txs" || bad "huge bps"
expect badAddr "dry-run contract address" 1 addr2=0x000000000000000000000000000000000000dEaD

echo "== M2 send exactly plan.json (python level)"
gen; bind; planf "$WORK/base.json" >/dev/null; RV=$(reviewed "$WORK/base.json")
SENT=$WORK/sent.json
sendp() { # plan reviewed: env passes hooks
  python3 -I "$GPY" send "$1" "$2" "$RPC" "$SENT" "$MIN" local-fork 0 2>&1; }
fresh; cp "$WORK/base.json" "$WORK/p.json"; out=$(sendp "$WORK/p.json" "$RV"); rc=$?; n=$(nonce)
{ [ "$rc" = 0 ] && [ "$n" = 4 ] && [ "$(jq '.transactions|length' "$SENT")" = 4 ]; } && ok "happy: 4 planned txs sent, nonce 0 -> 4" || { bad "happy send rc=$rc nonce $n"; echo "$out" | tail -4; }
python3 -I "$GPY" onchain "$WORK/p.json" "$RPC" "$SENT" && ok "on-chain txs equal plan.json" || bad "onchain"
python3 -I "$GPY" receipts "$SENT" "$RPC" "$WORK/rep.json" "$DRY" >/dev/null && [ "$(jq '.failures|length' "$WORK/rep.json")" = 0 ] && ok "receipts: status 1, gasUsed < limit" || bad "receipts happy"
python3 -I "$GPY" compare "$DRY" "$SENT" "$WORK/p.json" && ok "compare dry vs sent (limits differ only on fixed-100k txs): ok" || bad "compare happy"
# second-line gaps: compare mismatch, receipt failure
jq '.transactions[1].transaction.input="0x12345679"' "$SENT" > "$WORK/s-mis.json"
out=$(python3 -I "$GPY" compare "$DRY" "$WORK/s-mis.json" "$WORK/p.json" 2>&1); [ $? = 1 ] && grep -q "PLAN MISMATCH at tx 1" <<<"$out" && ok "compare: changed calldata -> PLAN MISMATCH at tx 1, exit 1" || bad "compare mismatch: $out"
jq 'del(.transactions[3])' "$SENT" > "$WORK/s-short.json"
out=$(python3 -I "$GPY" compare "$DRY" "$WORK/s-short.json" "$WORK/p.json" 2>&1); [ $? = 1 ] && grep -q "PLAN MISMATCH: 4 dry-run txs vs 3" <<<"$out" && ok "compare: missing tx -> PLAN MISMATCH, exit 1" || bad "compare count: $out"
jq '.transactions[0].transaction.gas="0x5208"' "$SENT" > "$WORK/s-gas.json"
out=$(python3 -I "$GPY" receipts "$WORK/s-gas.json" "$RPC" "$WORK/rep2.json" "$DRY" 2>&1); [ $? = 1 ] && grep -q "POST-CHECK FAIL: tx 0 .* gasUsed .* >= limit" <<<"$out" && ok "receipts: gasUsed >= limit -> POST-CHECK FAIL, exit 1" || bad "receipts gasUsed: $out"

tamper() { # name jq-filter-on-tx1-or-plan : edits plan.json WITHOUT fixing the hashes
  fresh; cp "$WORK/base.json" "$WORK/t.json"; jq "$2" "$WORK/t.json" > "$WORK/t2.json" && mv "$WORK/t2.json" "$WORK/t.json"
  out=$(sendp "$WORK/t.json" "$RV"); rc=$?; n=$(nonce)
  { [ "$rc" = 1 ] && [ "$n" = 0 ] && grep -q "plan.json changed since review" <<<"$out"; } && ok "$1: REFUSED before any send, nonce still 0" || { bad "$1: rc=$rc nonce $n"; echo "$out" | tail -3; }; }
tamper tamperData '.txs[1].data="0x12345679"'
tamper tamperValue '.txs[1].value="0x1"'
tamper tamperNonce '.txs[2].nonce=7'
tamper tamperLimit '.txs[1].gas=100001'
# an attacker who also recomputes every sha256 and the plan hash is still caught by the REVIEWED hash
fresh; cp "$WORK/base.json" "$WORK/t.json"
python3 -I - "$WORK/t.json" "$GPY" <<'PY'
import json, sys, importlib.util
sp = importlib.util.spec_from_file_location("g", sys.argv[2]); g = importlib.util.module_from_spec(sp); sp.loader.exec_module(g)
p = json.load(open(sys.argv[1])); p["txs"][1]["data"] = "0x12345679"
for t in p["txs"]: t["sha256"] = g.tx_sha(t)
p["planHash"] = g.plan_sha(p); json.dump(p, open(sys.argv[1], "w"))
PY
out=$(sendp "$WORK/t.json" "$RV"); rc=$?; n=$(nonce)
{ [ "$rc" = 1 ] && [ "$n" = 0 ] && grep -q "!= the reviewed plan hash" <<<"$out"; } && ok "self-consistent forged plan.json: REFUSED (reviewed plan hash differs), nonce 0" || { bad "forged plan rc=$rc nonce $n"; echo "$out" | tail -3; }
# tamper BETWEEN sends (hook before tx 2 edits plan.json)
cat > "$WORK/hook-tamper.sh" <<'SH'
#!/bin/bash
[ "$1" = "before-send" ] && [ "$2" = "2" ] && jq '.txs[3].data="0xaabbccde"' "$HOOK_PLAN" > "$HOOK_PLAN.x" && mv "$HOOK_PLAN.x" "$HOOK_PLAN"; exit 0
SH
cat > "$WORK/hook-bump.sh" <<'SH'
#!/bin/bash
# before-send of tx $BUMP_AT: the deployer sends one tx of its own (the nonce moves under the plan)
[ "$1" = "$BUMP_STAGE" ] && [ "$2" = "$BUMP_AT" ] && cast send --rpc-url "$RPC" --private-key "$PK" --nonce "$(cast nonce --rpc-url "$RPC" "$ANVIL_ADDR")" --gas-limit 21000 --gas-price 50000000 --priority-gas-price 1000000 --value 1 0x000000000000000000000000000000000000dEaD >/dev/null; exit 0
SH
chmod +x "$WORK"/hook-*.sh; export RPC ANVIL_ADDR HOOK_PLAN="$WORK/t3.json"
fresh; cp "$WORK/base.json" "$HOOK_PLAN"
out=$(GUARD_ALLOW_HOOK=1 GUARD_TEST_HOOK="$WORK/hook-tamper.sh" sendp "$HOOK_PLAN" "$RV"); rc=$?; n=$(nonce)
{ [ "$rc" = 0 ] && [ "$n" = 4 ] && [ "$(jq -r '.txs[3].data' "$HOOK_PLAN")" = 0xaabbccde ] && python3 -I "$GPY" onchain "$WORK/base.json" "$RPC" "$SENT"; } && ok "H1: plan.json swapped AFTER verify (before tx 2): the verified in-memory plan is what was signed (all 4 mined txs == the reviewed plan, file never re-read)" || { bad "H1 re-read rc=$rc nonce $n"; echo "$out" | tail -4; }
# nonce moved mid plan
fresh; cp "$WORK/base.json" "$WORK/p.json"
out=$(BUMP_STAGE=before-send BUMP_AT=2 GUARD_ALLOW_HOOK=1 GUARD_TEST_HOOK="$WORK/hook-bump.sh" sendp "$WORK/p.json" "$RV"); rc=$?; n=$(nonce)
{ [ "$rc" = 1 ] && [ "$n" = 3 ] && grep -q "tx 2 .*chain nonce 3 != planned nonce 2" <<<"$out" && grep -q "txs confirmed so far: 2" <<<"$out" && [ "$(jq '.transactions|length' "$SENT")" = 2 ]; } && ok "nonce moved before tx 2: STOP, only 2 planned txs sent (chain nonce 3 = 2 + the foreign tx)" || { bad "nonce moved rc=$rc nonce $n"; echo "$out" | tail -4; }
# hooks are ignored without GUARD_ALLOW_HOOK (the sh sets it on a local fork only)
fresh; cp "$WORK/base.json" "$WORK/p.json"
out=$(BUMP_STAGE=before-send BUMP_AT=2 GUARD_TEST_HOOK="$WORK/hook-bump.sh" sendp "$WORK/p.json" "$RV"); [ $? = 0 ] && [ "$(nonce)" = 4 ] && ok "GUARD_TEST_HOOK ignored without GUARD_ALLOW_HOOK" || bad "hook honoured without allow flag"
# create lands elsewhere than planned (a consistent plan whose expectAddr is wrong) and a reverting tx: crafted reviewed plans
craft() { python3 -I - "$WORK/base.json" "$1" "$2" "$GPY" <<'PY'
import json, sys, importlib.util
sp = importlib.util.spec_from_file_location("g", sys.argv[4]); g = importlib.util.module_from_spec(sp); sp.loader.exec_module(g)
p = json.load(open(sys.argv[1])); m = sys.argv[2]
if m == "addr": p["txs"][2]["expectAddr"] = "0x000000000000000000000000000000000000dead"
if m == "revert": p["txs"][2]["data"] = "0xfd"
for t in p["txs"]: t["sha256"] = g.tx_sha(t)
p["planHash"] = g.plan_sha(p); json.dump(p, open(sys.argv[3], "w"))
PY
}
fresh; craft addr "$WORK/c1.json"; out=$(sendp "$WORK/c1.json" "$(reviewed "$WORK/c1.json")"); rc=$?; n=$(nonce)
{ [ "$rc" = 1 ] && [ "$n" = 3 ] && grep -q "tx 2 .*contractAddress .* != planned 0x0*dead" <<<"$out" && grep -q "txs confirmed so far: 3" <<<"$out"; } && ok "create at another address than planned: STOP right after that tx (3 sent)" || { bad "address mismatch rc=$rc nonce $n"; echo "$out" | tail -4; }
fresh; craft revert "$WORK/c2.json"; out=$(sendp "$WORK/c2.json" "$(reviewed "$WORK/c2.json")"); rc=$?; n=$(nonce)
{ [ "$rc" = 1 ] && [ "$n" = 3 ] && grep -q "tx 2 .*receipt status .*reverted" <<<"$out" && grep -q "txs confirmed so far: 3" <<<"$out"; } && ok "receipt status 0: STOP after that tx (3 sent)" || { bad "revert rc=$rc nonce $n"; echo "$out" | tail -4; }
python3 -I "$GPY" receipts "$SENT" "$RPC" "$WORK/rep3.json" "$DRY" >/dev/null 2>&1; [ $? = 1 ] && jq -e '.failures|map(select(test("status")))|length>0' "$WORK/rep3.json" >/dev/null && ok "receipts post-check also flags the reverted tx (status failure)" || bad "receipts status failure"

echo "== M2 deploy-guarded.sh end to end (fake forge, plain anvil)"
export PATH="$WORK/fakebin:$PATH"; gen; bind
shrun() { # name args... ; env from caller
  local n=$1; shift; env GUARD_OUT="$WORK/$n" GUARD_MINIMA="${GUARD_MINIMA:-$MIN}" bash "$GSH" --rpc "$RPC" "$@" 2>&1; }
fresh; out=$(shrun planonly --plan-only); rc=$?
{ [ "$rc" = 0 ] && [ "$(nonce)" = 0 ] && grep -q "plan-only: OK" <<<"$out" && [ "$(jq '.txs|length' "$WORK/planonly/plan.json")" = 4 ] && grep -q "fixed-100k" <<<"$out"; } && ok "--plan-only: exit 0, plan.json (4 txs) written, nothing sent (nonce 0)" || { bad "plan-only rc=$rc"; echo "$out" | tail -4; }
fresh; out=$(GUARD_MINIMA=/nonexistent/minima.json bash "$GSH" --rpc "$RPC" --dry-only 2>&1); [ $? = 0 ] && ok "--dry-only: exit 0 with a NONEXISTENT minima path (no minima needed)" || bad "dry-only"
cat > "$WORK/hook-sh-tamper.sh" <<'SH'
#!/bin/bash
PP=$(ls "$GUARD_OUT"/run.*/plan.json | head -1)   # the PRIVATE plan the send reads
[ "$1" = "after-review" ] && jq '.txs[1].data="0x12345679"' "$PP" > "$PP.x" && mv "$PP.x" "$PP"; exit 0
SH
chmod +x "$WORK/hook-sh-tamper.sh"
fresh; out=$(GUARD_OUT="$WORK/shtamper" GUARD_TEST_HOOK="$WORK/hook-sh-tamper.sh" shrun shtamper); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q "plan.json changed since review" <<<"$out"; } && ok "plan.json tampered after review (sh): REFUSED before any send, nonce 0" || { bad "sh tamper rc=$rc nonce $(nonce)"; echo "$out" | tail -4; }
fresh; out=$(BUMP_STAGE=after-review BUMP_AT=0 GUARD_TEST_HOOK="$WORK/hook-bump.sh" shrun shnonce); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 1 ] && grep -q "deployer nonce moved 0 -> 1" <<<"$out"; } && ok "nonce moved between review and send (sh): REFUSED, nothing of the plan sent (nonce 1 = the foreign tx)" || { bad "sh nonce rc=$rc nonce $(nonce)"; echo "$out" | tail -4; }
fresh; out=$(shrun shhappy --report "$WORK/shhappy-report.json"); rc=$?
{ [ "$rc" = 0 ] && [ "$(nonce)" = 4 ] && grep -q "GUARDED DEPLOY OK" <<<"$out" && [ "$(jq '.failures|length' "$WORK/shhappy-report.json")" = 0 ] && [ "$(jq '.receipts|length' "$WORK/shhappy-report.json")" = 4 ]; } && ok "sh happy path: sent from plan.json, compare + on-chain + receipts ok, report 4 receipts" || { bad "sh happy rc=$rc"; echo "$out" | tail -6; }

echo "== M123b fix pass (H1-H3, M4-M6, chain-id gap)"
fresh; gen; bind; planf "$WORK/base.json" >/dev/null; RV=$(reviewed "$WORK/base.json")   # fresh plan: minima now carry the (fake-forge) binding, sh tests changed MIN
PKB=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d   # public anvil account #1
# gap: the send step against an RPC whose chain id is not 196 must STOP before any publish (second anvil, chain id 1)
RPC1=http://127.0.0.1:$((PORT+1)); anvil --chain-id 1 --port $((PORT+1)) --base-fee 20000000 --accounts 4 --balance 100000 > "$WORK/anvil2.log" 2>&1 & ANVIL2=$!
trap 'down; kill $ANVIL2 2>/dev/null' EXIT
for i in $(seq 1 30); do cast block-number --rpc-url "$RPC1" >/dev/null 2>&1 && break; sleep 1; done
fresh; cp "$WORK/base.json" "$WORK/p.json"; out=$(python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC1" "$WORK/sent1.json" "$MIN" local-fork 0 2>&1); rc=$?; n1=$(cast nonce --rpc-url "$RPC1" "$ANVIL_ADDR")
{ [ "$rc" = 1 ] && [ "$n1" = 0 ] && grep -q "tx 0: chain id 1 (plan 196, required 196)" <<<"$out" && grep -q "txs confirmed so far: 0" <<<"$out" && ! grep -q "RECOVERY" <<<"$out"; } && ok "chain id 1 RPC: STOP before any publish (nothing signed, nonce 0 on that chain)" || { bad "chain-id gap rc=$rc nonce $n1"; echo "$out" | tail -4; }
# M4 signer must equal plan.deployer
fresh; out=$(PK=$PKB python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && [ "$(cast nonce --rpc-url "$RPC" 0x70997970C51812dc3A010C7d01b50e0d17dc79C8)" = 0 ] && grep -q "signer .* != plan deployer" <<<"$out"; } && ok "M4: PK of another account: STOP before any send (signer != plan deployer)" || { bad "signer check rc=$rc"; echo "$out" | tail -3; }
# M4 decoded envelope compared before publish (a cast wrapper that signs gas+1)
mkdir -p "$WORK/castbin"; cat > "$WORK/castbin/cast" <<'SH'
#!/bin/bash
case "${CAST_MODE:-}:$1" in
  tamper-gas:mktx) args=(); prev=; for a in "$@"; do o=$a; [ "$prev" = --gas-limit ] && a=$((a+1)); args+=("$a"); prev=$o; done; exec "$REAL_CAST" "${args[@]}";;
  publish-then-fail:publish) "$REAL_CAST" "$@" >/dev/null; echo "simulated timeout after the node accepted the tx" >&2; exit 1;;
  *) exec "$REAL_CAST" "$@";;
esac
SH
chmod +x "$WORK/castbin/cast"
fresh; out=$(CAST_MODE=tamper-gas PATH="$WORK/castbin:$PATH" python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q "signed envelope differs from the plan in \['gas'\] (not published)" <<<"$out"; } && ok "M4: signed envelope with another gas limit: STOP before publish, nonce 0" || { bad "envelope check rc=$rc nonce $(nonce)"; echo "$out" | tail -3; }
# M5 ambiguous publish: the node took the tx, the client saw an error
fresh; out=$(CAST_MODE=publish-then-fail PATH="$WORK/castbin:$PATH" python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" local-fork 0 2>&1); rc=$?
AH=$(jq -r '.attempted[0].hash' "$SENT")
{ [ "$rc" = 1 ] && [ "$(nonce)" = 1 ] && grep -q "RECOVERY: 1 attempted tx" <<<"$out" && grep -q "$AH" <<<"$out" && [ "$(jq -r '.attempted[0].state' "$SENT")" != confirmed ] && [ "$(jq '.transactions|length' "$SENT")" = 0 ] && cast tx --rpc-url "$RPC" "$AH" >/dev/null 2>&1; } && ok "M5: publish raised after the node accepted it: STOP with a recovery record naming the signed hash (it IS on chain), not confirmed" || { bad "M5 ambiguous rc=$rc"; echo "$out" | tail -4; }
# M4 on-chain compare includes chainId and both fees
fresh; python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" local-fork 0 >/dev/null 2>&1
jq '.fees.gasPrice=60000000' "$WORK/base.json" > "$WORK/pf.json"; out=$(python3 -I "$GPY" onchain "$WORK/pf.json" "$RPC" "$SENT" 2>&1); { [ $? = 1 ] && grep -q "on-chain maxFeePerGas differs" <<<"$out"; } && ok "onchain: a different max fee is a MISMATCH" || bad "onchain fee"
jq '.fees.priorityGasPrice=2' "$WORK/base.json" > "$WORK/pf.json"; out=$(python3 -I "$GPY" onchain "$WORK/pf.json" "$RPC" "$SENT" 2>&1); { [ $? = 1 ] && grep -q "on-chain maxPriorityFeePerGas differs" <<<"$out"; } && ok "onchain: a different priority fee is a MISMATCH" || bad "onchain prio fee"
jq '.txs[0].chainId=1' "$WORK/base.json" > "$WORK/pf.json"; out=$(python3 -I "$GPY" onchain "$WORK/pf.json" "$RPC" "$SENT" 2>&1); { [ $? = 1 ] && grep -q "on-chain chainId differs" <<<"$out"; } && ok "onchain: a different chainId is a MISMATCH" || bad "onchain chainId"
# M6 hard clamps (python level, defence in depth) and invalid minima
gen; out=$(python3 -I "$GPY" plan "$DRY" "$MIN" 16000000 210000000 100 2>&1); { [ $? = 1 ] && grep -q "headroom 100 bps < the hard minimum 150" <<<"$out"; } && ok "M6: headroom 100 bps REFUSED" || bad "M6 bps"
out=$(python3 -I "$GPY" plan "$DRY" "$MIN" 17000000 210000000 150 2>&1); { [ $? = 1 ] && grep -q "max limit 17000000 > the hard cap 16000000" <<<"$out"; } && ok "M6: max limit 17,000,000 REFUSED" || bad "M6 max"
expect negMin "minima entry 1 has an invalid min -5" 1 min1=-5
expect zeroMin "invalid min 0" 1 min3=0
gen; bind   # restore the clean synthetic plan + bound minima
# M6 clamps in the shell, before any forge run
for kv in "GUARD_HEADROOM_BPS=0:< 150" "GUARD_HEADROOM_BPS=149:< 150" "GUARD_MAX_LIMIT=20000000:<= 16000000" "GUARD_MAX_LIMIT=abc:<= 16000000"; do
  rm -f "$WORK/forge.called"; fresh; out=$(env "${kv%%:*}" GUARD_OUT="$WORK/clamp" GUARD_MINIMA="$MIN" bash "$GSH" --rpc "$RPC" --plan-only 2>&1); rc=$?
  { [ "$rc" = 1 ] && grep -qF -- "${kv#*:}" <<<"$out" && [ ! -e "$WORK/forge.called" ] && [ "$(nonce)" = 0 ]; } && ok "M6 sh: ${kv%%:*} REFUSED before the dry run" || { bad "M6 sh ${kv%%:*} rc=$rc"; echo "$out" | tail -2; }
done
# H2 GUARD_FORGE_FLAGS allowlist: nothing but simulation flags reaches forge
for fl in "--broadcast" "--resume" "--unlocked" "-vv --broadcast" "--private-key 0x01" "--rpc-url http://x" "--threads" "--threads x" "--optimizer-runs 7"; do
  rm -f "$WORK/forge.called"; fresh; out=$(GUARD_FORGE_FLAGS="$fl" shrun ff --plan-only); rc=$?
  { [ "$rc" = 1 ] && grep -q "REFUSE: GUARD_FORGE_FLAGS" <<<"$out" && [ ! -e "$WORK/forge.called" ] && [ "$(nonce)" = 0 ]; } && ok "H2: GUARD_FORGE_FLAGS='$fl' REFUSED, forge never ran" || { bad "H2 flags '$fl' rc=$rc"; echo "$out" | tail -2; }
done
rm -f "$WORK/forge.called"; fresh; out=$(GUARD_FORGE_FLAGS="-vv --slow --threads 3" shrun ffok --plan-only); { [ $? = 0 ] && [ -e "$WORK/forge.called" ]; } && ok "H2: simulation flags (-vv --slow --threads 3) allowed" || bad "H2 allowed flags"
# H2 one-shot cannot self-approve on a real chain (loopback anvil treated as mainnet by GUARD_ASSUME_NOT_FORK), two-step works
rm -f "$WORK/forge.called"; fresh; out=$(GUARD_ASSUME_NOT_FORK=1 shrun oneshot --i-really-mean-mainnet); rc=$?
{ [ "$rc" = 1 ] && grep -q "cannot approve its own plan" <<<"$out" && [ ! -e "$WORK/forge.called" ] && [ "$(nonce)" = 0 ]; } && ok "H2: one-shot run on a non-local chain REFUSED (no dry run, nothing sent)" || { bad "H2 oneshot rc=$rc"; echo "$out" | tail -3; }
out=$(GUARD_ASSUME_NOT_FORK=1 shrun ts1 --i-really-mean-mainnet --plan-only); PH=$(awk '$1=="PLANHASH"{print $2}' <<<"$out"); PF=$WORK/ts1/plan.json
{ [ -n "$PH" ] && [ "$(nonce)" = 0 ] && [ -s "$PF" ]; } && ok "H2: --plan-only on a non-local chain writes plan.json and prints PLANHASH" || bad "H2 plan-only mainnet"
out=$(GUARD_ASSUME_NOT_FORK=1 shrun ts2 --i-really-mean-mainnet --send-plan "$PF" --approved 0000000000000000000000000000000000000000000000000000000000000000); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q "!= the reviewed plan hash" <<<"$out"; } && ok "H2: --send-plan with a wrong approved hash REFUSED, nothing sent" || { bad "H2 wrong hash rc=$rc"; echo "$out" | tail -3; }
jq '.txs[1].value="0x1"' "$PF" > "$WORK/ts-tampered.json"; out=$(GUARD_ASSUME_NOT_FORK=1 shrun ts3 --i-really-mean-mainnet --send-plan "$WORK/ts-tampered.json" --approved "$PH"); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q "plan.json changed since review" <<<"$out"; } && ok "H2: --send-plan of an edited plan under the original approved hash REFUSED" || { bad "H2 tampered send-plan rc=$rc"; echo "$out" | tail -3; }
out=$(GUARD_ASSUME_NOT_FORK=1 shrun ts4 --i-really-mean-mainnet --send-plan "$PF" --approved "$PH" --report "$WORK/ts4-report.json"); rc=$?
{ [ "$rc" = 0 ] && [ "$(nonce)" = 4 ] && grep -q "GUARDED DEPLOY OK" <<<"$out" && [ "$(jq '.failures|length' "$WORK/ts4-report.json")" = 0 ] && [ "$(jq '.receipts|length' "$WORK/ts4-report.json")" = 4 ]; } && ok "H2: two-step (--plan-only, then --send-plan --approved <hash>) sends the reviewed plan: nonce 4, receipts ok" || { bad "H2 two-step rc=$rc"; echo "$out" | tail -4; }

echo "== M123c provenance, snapshot post-check, atomic journal"
fresh; cp "$WORK/base.json" "$WORK/p.json"
# 1  plan provenance: minima digest, binding digest, simulation kind, freshness, ancestry, gas ceilings
jq '.minima[0].min+=1' "$MIN" > "$WORK/min-changed.json"
out=$(python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$WORK/min-changed.json" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q "gas minima file .* changed since the plan was made" <<<"$out"; } && ok "provenance: minima file regenerated after the plan: REFUSED at send, nothing sent" || { bad "minima digest rc=$rc"; echo "$out" | tail -3; }
out=$(python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" live 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q "simulated on a LOCAL fork; refused on a live chain unless --accept-fork-plan" <<<"$out"; } && ok "provenance: plan simulated on a local fork, live chain, no flag: REFUSED" || { bad "fork plan on live rc=$rc"; echo "$out" | tail -3; }
craftp() { python3 -I - "$WORK/base.json" "$1" "$2" "$GPY" "${3:-}" <<'PY'
import json, sys, importlib.util
sp = importlib.util.spec_from_file_location("g", sys.argv[4]); g = importlib.util.module_from_spec(sp); sp.loader.exec_module(g)
p = json.load(open(sys.argv[1])); m = sys.argv[2]
if m == "bind": p["provenance"]["bindingDigest"] = "0" * 64
if m == "forkof": p["provenance"]["simForkOf"] = 1
if m == "hash": p["provenance"]["simBlockHash"] = "0x" + "11" * 32
if m == "ahead": p["provenance"]["simBlock"] = 10**6
if m == "gas16m": p["txs"][0]["gas"] = 16000000
if m == "rpc3": p["provenance"]["simBlockHash"] = sys.argv[5]; p["txs"][0]["gas"] = 200000
for t in p["txs"]: t["sha256"] = g.tx_sha(t)
p["planHash"] = g.plan_sha(p); json.dump(p, open(sys.argv[3], "w"))
PY
}
cexpect() { local n=$1 want=$2 kind=${3:-local-fork} acc=${4:-0}; craftp "$n" "$WORK/cp-$n.json"; fresh; out=$(python3 -I "$GPY" send "$WORK/cp-$n.json" "$(reviewed "$WORK/cp-$n.json")" "$RPC" "$SENT" "$MIN" "$kind" "$acc" 2>&1); rc=$?
  { [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q -- "$want" <<<"$out"; } && ok "provenance $n: REFUSED, nothing sent ($want)" || { bad "provenance $n rc=$rc"; echo "$out" | tail -3; }; }
cexpect bind "binding digest differs"
cexpect forkof "not a fork of 196" live 1
cexpect hash "not an ancestor of this chain"
cexpect ahead "stale or ahead"
cexpect gas16m "is not in (0, 16000000)"
fresh; cast rpc --rpc-url "$RPC" anvil_mine 0x4b1 >/dev/null; out=$(python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q "stale or ahead (head 1201, max age 1200 blocks)" <<<"$out"; } && ok "provenance: plan 1201 blocks old (max 1200): REFUSED as stale, nothing sent" || { bad "stale rc=$rc"; echo "$out" | tail -3; }
fresh; out=$(python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" live 1 2>&1); rc=$?
{ [ "$rc" = 0 ] && [ "$(nonce)" = 4 ]; } && ok "provenance: local-fork plan on a live chain WITH the explicit accept flag: sent (fresh, ancestor ok)" || { bad "accept fork rc=$rc"; echo "$out" | tail -3; }
# block gas limit < a planned limit (third anvil, chain 196, block gas limit 150,000): ceiling re-enforced on the snapshot
RPC3=http://127.0.0.1:$((PORT+2)); anvil --chain-id 196 --port $((PORT+2)) --gas-limit 150000 --base-fee 20000000 --accounts 4 --balance 100000 > "$WORK/anvil3.log" 2>&1 & ANVIL3=$!
trap 'down; kill $ANVIL2 $ANVIL3 2>/dev/null' EXIT
for i in $(seq 1 30); do cast block-number --rpc-url "$RPC3" >/dev/null 2>&1 && break; sleep 1; done
craftp rpc3 "$WORK/cp-rpc3.json" "$(cast block 0 --field hash --rpc-url "$RPC3")"
out=$(python3 -I "$GPY" send "$WORK/cp-rpc3.json" "$(reviewed "$WORK/cp-rpc3.json")" "$RPC3" "$WORK/sent3.json" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && [ "$(cast nonce --rpc-url "$RPC3" "$ANVIL_ADDR")" = 0 ] && grep -q "gas limit 200000 > current block gas limit 150000" <<<"$out"; } && ok "provenance: tx limit above the live block gas limit: REFUSED on the snapshot, nothing sent" || { bad "block gl rc=$rc"; echo "$out" | tail -3; }
# sh level: regenerated minima between plan-only and --send-plan; fork plan on a "live" chain
fresh; out=$(shrun pv1 --plan-only); PH=$(awk '$1=="PLANHASH"{print $2}' <<<"$out"); PF=$WORK/pv1/plan.json
out=$(GUARD_MINIMA="$WORK/min-changed.json" GUARD_ASSUME_NOT_FORK=0 shrun pv2 --send-plan "$PF" --approved "$PH"); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q "gas minima file .* changed since the plan was made" <<<"$out"; } && ok "sh: --send-plan with regenerated minima (binding still valid) REFUSED, nothing sent" || { bad "sh minima digest rc=$rc"; echo "$out" | tail -3; }
out=$(GUARD_ASSUME_NOT_FORK=1 shrun pv3 --i-really-mean-mainnet --send-plan "$PF" --approved "$PH"); rc=$?
{ [ "$rc" = 1 ] && [ "$(nonce)" = 0 ] && grep -q "unless --accept-fork-plan is given" <<<"$out"; } && ok "sh: fork plan under live mode without --accept-fork-plan REFUSED" || { bad "sh fork plan rc=$rc"; echo "$out" | tail -3; }
out=$(GUARD_ASSUME_NOT_FORK=1 shrun pv4 --i-really-mean-mainnet --send-plan "$PF" --approved "$PH" --accept-fork-plan --report "$WORK/pv4-report.json"); rc=$?
{ [ "$rc" = 0 ] && [ "$(nonce)" = 4 ] && [ "$(jq -r .approvedPlanHash "$WORK/pv4-report.json")" = "$PH" ] && [ "$(jq -r .provenance.simKind "$WORK/pv4-report.json")" = local-fork ]; } && ok "sh: with --accept-fork-plan the plan is sent; report carries approved hash + provenance" || { bad "sh accept fork rc=$rc"; echo "$out" | tail -3; }
# 2  post-check from the verified snapshot: plan.json swapped after the sends (hook after-send) changes nothing
cat > "$WORK/hook-swap.sh" <<'SH'
#!/bin/bash
[ "$1" = "after-send" ] && jq '.fees.gasPrice=1 | .txs[0].gas=1' "$HOOK_PLAN" > "$HOOK_PLAN.x" && mv "$HOOK_PLAN.x" "$HOOK_PLAN"; exit 0
SH
chmod +x "$WORK/hook-swap.sh"; fresh; cp "$WORK/base.json" "$HOOK_PLAN"
out=$(GUARD_ALLOW_HOOK=1 GUARD_TEST_HOOK="$WORK/hook-swap.sh" python3 -I "$GPY" run "$HOOK_PLAN" "$RV" "$RPC" "$SENT" "$WORK/swap-report.json" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 0 ] && [ "$(jq -r .approvedPlanHash "$WORK/swap-report.json")" = "$RV" ] && [ "$(jq -c '[.plan[].gasLimit]' "$WORK/swap-report.json")" = "[200000,100000,200000,100000]" ] && [ "$(jq -r '.txs[0].gas' "$HOOK_PLAN")" = 1 ]; } && ok "post-check + report use the verified snapshot: plan.json replaced after the sends changes neither the check nor the report" || { bad "snapshot post-check rc=$rc"; echo "$out" | tail -4; }
# 3  atomic journal: kill the process half way through the 3rd journal write (the post-receipt rewrite of tx 0)
fresh; rm -f "$WORK/kc"; out=$(GUARD_ALLOW_HOOK=1 GUARD_TEST_KILL_AT_WRITE=3 GUARD_KILL_COUNTER_FILE="$WORK/kc" python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" local-fork 0 2>&1); rc=$?
KH=$(jq -r '.attempted[0].hash' "$SENT" 2>/dev/null)
{ [ "$rc" = 137 ] && [ -n "$KH" ] && [ "$KH" != null ] && [ "$(jq -r '.attempted[0].state' "$SENT")" = publishing ] && cast tx --rpc-url "$RPC" "$KH" >/dev/null 2>&1; } && ok "journal killed mid-write (rc 137): sent.json is still valid JSON and names the published hash (state publishing)" || { bad "atomic journal rc=$rc hash '$KH'"; echo "$out" | tail -2; }

echo "== M123d (Codex r79): simulation anchor, journal retention, labels in the hash"
# 1  anchor: head N + hash captured BEFORE the dry run, forge pinned to N, plan records exactly N
fresh; cast rpc --rpc-url "$RPC" anvil_mine 0x3 >/dev/null; HN=$(cast block-number --rpc-url "$RPC"); HNH=$(cast block "$HN" --field hash --rpc-url "$RPC"); rm -f "$WORK/forge.called"
out=$(FAKE_ADVANCE=1 GUARD_ASSUME_NOT_FORK=1 shrun anchor --i-really-mean-mainnet --plan-only); rc=$?; AP=$WORK/anchor/plan.json
{ [ "$rc" = 0 ] && [ "$(cast block-number --rpc-url "$RPC")" = $((HN+2)) ] && [ "$(jq -r .provenance.simBlock "$AP")" = "$HN" ] && [ "$(jq -r .provenance.simBlockHash "$AP")" = "$HNH" ] && /usr/bin/grep -q -- "--fork-block-number $HN" "$WORK/forge.called"; } && ok "anchor: head advanced during forge (+2): plan records block $HN + its hash, forge was pinned with --fork-block-number $HN" || { bad "anchor rc=$rc"; echo "$out" | tail -3; jq .provenance "$AP" 2>/dev/null | head -8; }
# 2  the hash at N changes during the dry run (reorg): REFUSED, no plan written
fresh; cast rpc --rpc-url "$RPC" anvil_mine 0x2 >/dev/null; RS=$(cast rpc --rpc-url "$RPC" evm_snapshot | tr -d '"'); cast rpc --rpc-url "$RPC" anvil_mine 0x1 >/dev/null
mkdir -p "$WORK/reorg"; echo stale > "$WORK/reorg/plan.json"
out=$(FAKE_REORG="$RS" GUARD_ASSUME_NOT_FORK=1 shrun reorg --i-really-mean-mainnet --plan-only); rc=$?
{ [ "$rc" = 1 ] && /usr/bin/grep -q "hash changed during the dry run" <<<"$out" && [ ! -e "$WORK/reorg/plan.json" ]; } && ok "anchor: hash of the pinned block changed during the dry run: REFUSED, no plan.json (a stale plan.json in that dir is gone too)" || { bad "reorg rc=$rc"; echo "$out" | tail -3; }
# 3  journal retention: an earlier journal is never truncated or replaced
fresh; cp "$WORK/base.json" "$WORK/p.json"; echo '{"transactions":[],"attempted":[{"i":0,"hash":"0xabc","state":"publishing"}]}' > "$SENT"; cp "$SENT" "$WORK/j.keep"
out=$(python3 -I "$GPY" send "$WORK/p.json" "0000000000000000000000000000000000000000000000000000000000000000" "$RPC" "$SENT" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && cmp -s "$SENT" "$WORK/j.keep" && [ "$(nonce)" = 0 ]; } && ok "journal: refusal (wrong approved hash) leaves an existing journal byte-identical" || { bad "journal wrong hash rc=$rc"; echo "$out" | tail -2; }
out=$(python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && cmp -s "$SENT" "$WORK/j.keep" && [ "$(nonce)" = 0 ] && /usr/bin/grep -q "already exists" <<<"$out"; } && ok "journal: a valid send into an existing journal path is refused, journal intact, nothing sent" || { bad "journal exists rc=$rc"; echo "$out" | tail -2; }
fresh; out=$(shrun jr1 --plan-only); PHJ=$(awk '$1=="PLANHASH"{print $2}' <<<"$out")
out=$(shrun jr2 --send-plan "$WORK/jr1/plan.json" --approved 1111111111111111111111111111111111111111111111111111111111111111); rc=$?
{ [ "$rc" = 1 ] && ! ls "$WORK"/jr2/sent-*.json >/dev/null 2>&1; } && ok "journal: a refused --send-plan writes no journal at all" || bad "refusal wrote a journal"
out=$(shrun jr3 --send-plan "$WORK/jr1/plan.json" --approved "$PHJ"); rc=$?; out2=$(GUARD_OUT="$WORK/jr3" true)
{ [ "$rc" = 0 ] && [ "$(ls "$WORK"/jr3/sent-*.json | wc -l | tr -d ' ')" = 1 ]; } && ok "journal: a real send writes its own sent-<timestamp>-<pid>.json" || { bad "journal name rc=$rc"; echo "$out" | tail -2; }
# 4  labels (contractName / function) are inside the hashed tx fields
tamper tamperLabel '.txs[2].contractName="Evil"'
tamper tamperFunction '.txs[1].function="transfer(address,uint256)"'

echo "== M123e (Codex r81): private working dir per invocation, report never aliases a journal"
# 1  two invocations share GUARD_OUT; A is held open after forge wrote its dry artifact, B runs completely, then A resumes
fresh; rm -f "$WORK"/pz.*; D=$WORK/shared; rm -rf "$D"
( FAKE_PAUSE="$WORK/pz" GUARD_ASSUME_NOT_FORK=1 GUARD_OUT="$D" GUARD_MINIMA="$MIN" bash "$GSH" --rpc "$RPC" --i-really-mean-mainnet --plan-only > "$WORK/A.out" 2>&1; echo $? > "$WORK/A.rc" ) &
APID=$!; for i in $(seq 1 100); do [ -e "$WORK/pz.started" ] && break; sleep 0.3; done
BA=$(sed -n 's/.*pinned to block \([0-9]*\) .*/\1/p' "$WORK/A.out" | head -1); cast rpc --rpc-url "$RPC" anvil_mine 0x1 >/dev/null
outB=$(GUARD_ASSUME_NOT_FORK=1 GUARD_OUT="$D" GUARD_MINIMA="$MIN" bash "$GSH" --rpc "$RPC" --i-really-mean-mainnet --plan-only 2>&1); rcB=$?
touch "$WORK/pz.go"; wait $APID; rcA=$(cat "$WORK/A.rc")
PHA=$(awk '$1=="PLANHASH"{print $2}' "$WORK/A.out"); PHB=$(awk '$1=="PLANHASH"{print $2}' <<<"$outB"); BB=$(sed -n 's/.*pinned to block \([0-9]*\) .*/\1/p' <<<"$outB" | head -1)
PA=; for f in "$D"/run.*/plan.json; do [ -f "$f" ] && [ "$(jq -r .planHash "$f")" = "$PHA" ] && PA=$f; done
{ [ "$rcB" = 0 ] && [ "$rcA" = 1 ] && /usr/bin/grep -q "cannot publish" "$WORK/A.out" && [ -n "$PHA" ] && [ "$PHA" != "$PHB" ] && [ "$BB" = $((BA+1)) ] && [ "$(jq -r .planHash "$D/plan.json")" = "$PHB" ] && [ -n "$PA" ] && [ "$(jq -r .provenance.simBlock "$PA")" = "$BA" ] && [ "$(jq -r '.txs[1].value' "$PA")" = "$(printf '0x%x' "$BA")" ] && [ "$(jq -r .provenance.simBlock "$D/plan.json")" = "$BB" ] && [ "$(jq -r '.txs[1].value' "$D/plan.json")" = "$(printf '0x%x' "$BB")" ]; } && ok "two invocations sharing GUARD_OUT (interleaved): each plan carries its OWN block + artifact (A=$BA in its private dir, B=$BB published); the late publisher A is refused instead of overwriting B" || { bad "interleaved rcA=$rcA rcB=$rcB BA=$BA BB=$BB"; tail -2 "$WORK/A.out"; }
# 2  --report must never alias a journal or any existing file
fresh; echo '{"keep":"journal"}' > "$WORK/jrnl.json"; cp "$WORK/jrnl.json" "$WORK/jrnl.keep"; cp "$WORK/base.json" "$WORK/p.json"
out=$(python3 -I "$GPY" run "$WORK/p.json" "$RV" "$RPC" "$SENT" "$WORK/jrnl.json" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && cmp -s "$WORK/jrnl.json" "$WORK/jrnl.keep" && [ "$(nonce)" = 0 ] && /usr/bin/grep -q "already exists or aliases the journal" <<<"$out"; } && ok "report path = an existing journal: REFUSED before sending, journal byte-identical, nothing sent" || { bad "report alias (py) rc=$rc"; echo "$out" | tail -2; }
fresh; out=$(shrun ra --plan-only); PHR=$(awk '$1=="PLANHASH"{print $2}' <<<"$out"); JF=$(ls "$WORK"/jr3/sent-*.json | head -1); cp "$JF" "$WORK/jf.keep"
out=$(shrun ra2 --send-plan "$WORK/ra/plan.json" --approved "$PHR" --report "$JF"); rc=$?
{ [ "$rc" = 1 ] && cmp -s "$JF" "$WORK/jf.keep" && [ "$(nonce)" = 0 ] && /usr/bin/grep -q "a report must not overwrite a journal or any earlier file" <<<"$out"; } && ok "sh: --report = an earlier sent-*.json: REFUSED before sending, journal intact" || { bad "report alias (sh) rc=$rc"; echo "$out" | tail -2; }
out=$(shrun ra3 --send-plan "$WORK/ra/plan.json" --approved "$PHR" --report "$WORK/ra3-report.json"); rc=$?
{ [ "$rc" = 0 ] && [ "$(jq -r .approvedPlanHash "$WORK/ra3-report.json")" = "$PHR" ] && [ ! -e "$WORK/ra3-report.json.tmp" ]; } && ok "report to a new path: written (atomically), carries the approved hash" || { bad "new report rc=$rc"; echo "$out" | tail -2; }

echo "== M123f (Codex r83): no-replace publish, unique staging, plan publish, shell report check"
# 1  unique staging name: an existing <report>.tmp is never touched
fresh; cp "$WORK/base.json" "$WORK/p.json"; echo keep > "$WORK/pe.json.tmp"
out=$(python3 -I "$GPY" run "$WORK/p.json" "$RV" "$RPC" "$SENT" "$WORK/pe.json" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 0 ] && [ "$(cat "$WORK/pe.json.tmp")" = keep ] && [ -s "$WORK/pe.json" ]; } && ok "report: a pre-existing <report>.tmp survives (unique staging name), report written" || { bad "staging name rc=$rc"; echo "$out" | tail -2; }
# 2  no-replace publish: a file created at the final path between the check and the publish is refused, left intact
cat > "$WORK/hook-intruder.sh" <<'SH'
#!/bin/bash
[ "$1" = "before-publish" ] && [ "$2" = "$TARGET" ] && echo intruder > "$2"; exit 0
SH
chmod +x "$WORK/hook-intruder.sh"; fresh; rm -f "$WORK/race.json"
out=$(TARGET="$WORK/race.json" GUARD_ALLOW_HOOK=1 GUARD_TEST_HOOK="$WORK/hook-intruder.sh" python3 -I "$GPY" run "$WORK/p.json" "$RV" "$RPC" "$SENT" "$WORK/race.json" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && [ "$(cat "$WORK/race.json")" = intruder ] && /usr/bin/grep -q "appeared meanwhile" <<<"$out" && ! ls "$WORK"/race.json.*.stage >/dev/null 2>&1; } && ok "report: a file created at the final path after the existence check is REFUSED and left intact (no staging leftovers)" || { bad "no-replace report rc=$rc"; echo "$out" | tail -2; }
fresh; rm -f "$WORK/jr-race.json"
out=$(TARGET="$SENT" GUARD_ALLOW_HOOK=1 GUARD_TEST_HOOK="$WORK/hook-intruder.sh" python3 -I "$GPY" send "$WORK/p.json" "$RV" "$RPC" "$SENT" "$MIN" local-fork 0 2>&1); rc=$?
{ [ "$rc" = 1 ] && [ "$(cat "$SENT")" = intruder ] && [ "$(nonce)" = 0 ]; } && ok "journal: its first write is no-replace too: a file appearing at the journal path is never overwritten, and since the journal could not be created nothing was published (nonce 0)" || { bad "no-replace journal rc=$rc nonce $(nonce)"; echo "$out" | tail -3; }
# 3  plan publish: dir / symlink at GUARD_OUT/plan.json refused; a tampered PUBLISHED plan does not affect the send (it reads its private copy)
fresh; rm -rf "$WORK/pubdir"; mkdir -p "$WORK/pubdir/plan.json"; rm -f "$WORK/forge.called"
out=$(shrun pubdir --plan-only); rc=$?
{ [ "$rc" = 1 ] && /usr/bin/grep -q "is not a regular file" <<<"$out" && [ ! -e "$WORK/forge.called" ] && [ -d "$WORK/pubdir/plan.json" ]; } && ok "plan publish: a directory at GUARD_OUT/plan.json is REFUSED (before the dry run)" || { bad "plan dir rc=$rc"; echo "$out" | tail -2; }
rm -rf "$WORK/pubsym"; mkdir -p "$WORK/pubsym"; echo orig > "$WORK/pubsym.target"; ln -s "$WORK/pubsym.target" "$WORK/pubsym/plan.json"
out=$(shrun pubsym --plan-only); rc=$?
{ [ "$rc" = 1 ] && /usr/bin/grep -q "is not a regular file" <<<"$out" && [ "$(cat "$WORK/pubsym.target")" = orig ]; } && ok "plan publish: a symlink at GUARD_OUT/plan.json is REFUSED, its target untouched" || { bad "plan symlink rc=$rc"; echo "$out" | tail -2; }
cat > "$WORK/hook-pub-tamper.sh" <<'SH'
#!/bin/bash
[ "$1" = "after-review" ] && jq '.txs[1].value="0x1"' "$GUARD_OUT/plan.json" > "$GUARD_OUT/plan.x" && mv "$GUARD_OUT/plan.x" "$GUARD_OUT/plan.json"; exit 0
SH
chmod +x "$WORK/hook-pub-tamper.sh"; fresh
out=$(GUARD_TEST_HOOK="$WORK/hook-pub-tamper.sh" shrun pubtamper); rc=$?
{ [ "$rc" = 0 ] && [ "$(nonce)" = 4 ] && [ "$(jq -r '.txs[1].value' "$WORK/pubtamper/plan.json")" = 0x1 ]; } && ok "local send reads its private plan: tampering the PUBLISHED plan.json changes nothing (4 txs sent as reviewed)" || { bad "published tamper rc=$rc"; echo "$out" | tail -2; }
# 4  shell-only report check (assert the SHELL's message, no forge run, no run dir)
fresh; rm -f "$WORK/forge.called"; echo x > "$WORK/exists.json"; rm -rf "$WORK/rs"
out=$(shrun rs --plan-only --report "$WORK/exists.json"); rc=$?
{ [ "$rc" = 1 ] && /usr/bin/grep -q "a report must not overwrite a journal or any earlier file" <<<"$out" && [ ! -e "$WORK/forge.called" ] && ! ls -d "$WORK"/rs/run.* >/dev/null 2>&1; } && ok "shell: --report = an existing file REFUSED by the shell itself (its own message, before any dry run)" || { bad "shell report check rc=$rc"; echo "$out" | tail -2; }

echo "== M3 binding"
fresh; out=$(shrun bindok --plan-only); [ $? = 0 ] && ok "binding clean: passes" || { bad "binding clean refused"; echo "$out" | tail -3; }
# scratch copy of the tree so real files can be touched (src / script / deploy / foundry.toml / chip vector files copied)
C=$WORK/tree; rm -rf "$C"; mkdir -p "$C"; cp -R src script deploy foundry.toml "$C"/; mkdir -p "$C/test/vectors"; for f in $(jq -r '.chipFiles[]' deploy/stack-config.json); do cp "$f" "$C/$f"; done
mkdir -p "$C/lib"; for d in "$ROOT"/lib/*; do [ "$(basename "$d")" = forge-std ] || ln -s "$d" "$C/lib/$(basename "$d")"; done; cp -RL "$ROOT/lib/forge-std" "$C/lib/forge-std"   # forge-std copied so it can be touched
CMIN=$C/deploy/gas-minima.json; cp "$MIN" "$CMIN"
crun() { local n=$1; shift; env "$@" GUARD_PY="$GPY" GUARD_OUT="$WORK/$n" GUARD_MINIMA="$CMIN" bash "$C/script/deploy-guarded.sh" --rpc "$RPC" --plan-only 2>&1; }
cbind() { (cd "$C" && PATH="$WORK/fakebin:$PATH" python3 -I "$GPY" binding > "$WORK/cb.json") && jq --slurpfile b "$WORK/cb.json" '.binding=$b[0]' "$CMIN" > "$CMIN.x" && mv "$CMIN.x" "$CMIN"; }
cbind; fresh; out=$(crun cclean); [ $? = 0 ] && ok "binding on the scratch tree, clean: passes" || { bad "scratch clean"; echo "$out" | tail -3; }
refb() { local n=$1 key=$2; shift 2; out=$(crun "$n" "$@"); local rc=$?
  { [ "$rc" = 1 ] && grep -qF "REFUSE: binding key differs: $key" <<<"$out" && [ ! -e "$WORK/$n/dry.log" ] && [ "$(nonce)" = 0 ]; } && ok "$n: REFUSED naming '$key', before the dry run, nonce 0" || { bad "$n rc=$rc key $key"; echo "$out" | tail -3; }; }
SRCF=$(cd "$C" && ls src/*.sol | head -1)
printf '\n// touched\n' >> "$C/$SRCF"; refb srcTouched "$SRCF"; cp "$ROOT/$SRCF" "$C/$SRCF"; out=$(crun cagain); [ $? = 0 ] && ok "src restored: passes again" || bad "src restore"
cp "$C/deploy/stack-config.json" "$WORK/sc.bak"; sed -i.b 's/"settleReserve": 700000/"settleReserve": 700001/' "$C/deploy/stack-config.json"; refb cfgTouched deploy/stack-config.json; cp "$WORK/sc.bak" "$C/deploy/stack-config.json"
printf '# x\n' >> "$C/foundry.toml"; refb tomlTouched foundry.toml; cp "$ROOT/foundry.toml" "$C/foundry.toml"
printf ' ' >> "$C/script/DeployStack.s.sol"; refb scriptTouched script/DeployStack.s.sol; cp "$ROOT/script/DeployStack.s.sol" "$C/script/DeployStack.s.sol"
CHIP=$(jq -r '.chipFiles[0]' "$ROOT/deploy/stack-config.json"); echo "fake chip file: $CHIP"
printf ' ' >> "$C/$CHIP"; refb vectorTouched "$CHIP"; cp "$ROOT/$CHIP" "$C/$CHIP"
FSTD=$(cd "$C" && ls lib/forge-std/src/*.sol | head -1); printf '\n// t\n' >> "$C/$FSTD"; refb libTouched "dep forge-std/"; cp "$ROOT/$FSTD" "$C/$FSTD"
fresh; out=$(crun optRuns FOUNDRY_OPTIMIZER_RUNS=7); { [ $? = 1 ] && grep -qF "REFUSE: binding key differs: forge config.optimizer_runs" <<<"$out" && [ ! -e "$WORK/optRuns/dry.log" ] && [ "$(nonce)" = 0 ]; } && ok "H3: FOUNDRY_OPTIMIZER_RUNS=7 (env override of the effective build): REFUSED naming forge config.optimizer_runs" || { bad "H3 optimizer env"; echo "$out" | tail -3; }
fresh; out=$(crun fakeforge FAKE_FORGE_VER=2); { [ $? = 1 ] && grep -qF "REFUSE: binding key differs: forge --version" <<<"$out" && [ ! -e "$WORK/fakeforge/dry.log" ]; } && ok "different forge version: REFUSED naming 'forge --version'" || { bad "fake forge"; echo "$out" | tail -3; }
jq '.binding.forkBlock=1' "$CMIN" > "$CMIN.x" && mv "$CMIN.x" "$CMIN"; refb forkTouched forkBlock; cbind
jq 'del(.binding)' "$CMIN" > "$CMIN.x" && mv "$CMIN.x" "$CMIN"; out=$(crun nobinding); { [ $? = 1 ] && grep -q "minima file has no binding" <<<"$out"; } && ok "minima without binding: REFUSED" || bad "no binding"
echo "failures $fails"; [ "$fails" = 0 ]
