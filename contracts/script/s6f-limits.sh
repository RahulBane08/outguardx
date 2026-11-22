#!/bin/bash
# s6f-limits.sh: S6f item 4. REAL signed txs on an anvil fork (never a live chain), every set x play mode:
#   THINK, every guard, worst record: at the claimed complete tx limit -> success (exactly one Thought); real boundary by bisection; boundary-1 -> FAILED tx
#   (status 0, ZERO logs, commitments/notebooks/forecast cache unchanged), then the retry succeeds (exactly one Thought).
#   REVEAL, worst outcome of the sweep: at the sweep limit and at the client limit -> success (Medium / Hard: exactly one TurnDetail, Easy none);
#   real minimum by bisection; minimum-1 -> failed tx (zero logs, commit + notebooks + cache unchanged); retry at the client limit succeeds.
# Run through the memory guard (ONE heavy job; no nested safe-run):
#   WORK=<runs/s23/work/s6f/stack> <runs/s21/tools>/safe-run.sh <log> bash contracts/script/s6f-limits.sh
# Needs test/fork/out/p3-reveal-{full,joint}-m{0,1,2}.txt (S6fReveal* sweeps) and the pins in test/fork/S6fPins.sol.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
export WORK=${WORK:?set WORK to a scratch dir}
mkdir -p "$WORK"; : > "$WORK/params.txt"
OUT=test/fork/out
while :; do
  J=$(cast wallet new --json); A=$(echo "$J" | jq -r '.[0].address'); K=$(echo "$J" | jq -r '.[0].private_key')
  ok=1; for i in $(seq 0 19); do [ "${A:$((2+2*i)):2}" = "00" ] && ok=0; done
  [ $ok = 1 ] && break
done
echo "player $A (no zero byte)"
export P3B_DUMP=true P3B_PLAYER=$A
# pins from S6fPins.sol: "if (m == X) return [uint256(a), b, ...]" (b = call-gas boundary, rec = worst record); the last mode is the fall-through
arr() { python3 - "$1" "$2" <<'P'
import re,sys
fn,m=sys.argv[1],int(sys.argv[2])
s=open('test/fork/S6fPins.sol').read()
body=s[s.index('function %s('%fn):]
body=body[:body.index('}\n')+1] if fn!='ctx' else body
rows=re.findall(r'return \[uint256\(([\d_]+)\),([^\]]*)\]',body)
v=[[int(x.replace('_','')) for x in (a+','+b).split(',')] for a,b in rows]
print(' '.join(map(str,v[m])))
P
}
for set in 1 2; do for m in 0 1 2; do
  read -r -a B <<< "$(arr b $m)"; read -r -a RC <<< "$(arr rec $m)"
  for g in 0 1 2; do
    i=$(( (set-1)*3 + g ))
    echo "TL_${set}_${m}_${g}=$(( ${B[$i]} + 21000 + (g==0 ? 12 : 0) ))" >> "$WORK/params.txt"
    export P3B_SET=$set P3B_MODE=$m P3B_REC=${RC[$i]} P3B_GUARD=$g
    forge test --isolate --threads 1 --match-path test/fork/S6fFixture.t.sol --match-test test_dumpThink > "$WORK/dump-think.log" 2>&1 || { echo "dump think failed"; tail -20 "$WORK/dump-think.log"; exit 1; }
    cp $OUT/s6f-fixture-think.txt "$WORK/fx-think-$set-$m-$g.txt"
  done
  tag=$([ $set = 1 ] && echo full || echo joint)
  read -r KK SI VV MV RL < <(python3 - "$OUT/p3-reveal-$tag-m$m.txt" <<'P'
import sys
names=["normal move","escape","terminal catch","catch with rescue offer","lockdown entry","timeout","catch, run goes on","lockdown expiry","stairs opening"]
best=None
for l in open(sys.argv[1]):
    if ' | ' not in l or l.startswith('reveal'): continue
    head,rest=l.split(': ',1)
    f=rest.split(' | ')
    tx=int(f[2]); t=f[4].split(')')[0].lstrip('(').split(', ')
    if best is None or tx>best[0]: best=(tx,names.index(head),t)
print(best[1],best[2][0],best[2][1],best[2][2],best[0])
P
)
  echo "RV_${set}_${m}=$KK:$MV:$RL" >> "$WORK/params.txt"
  export P3B_K=$KK P3B_SI=$SI P3B_V=$VV
  forge test --isolate --threads 1 --match-path test/fork/S6fFixture.t.sol --match-test test_dumpReveal > "$WORK/dump-reveal.log" 2>&1 || { echo "dump reveal failed"; tail -20 "$WORK/dump-reveal.log"; exit 1; }
  cp $OUT/s6f-fixture-reveal.txt "$WORK/fx-reveal-$set-$m.txt"
done; done
unset P3B_DUMP
export P3B_PK=$K P3B_ADDR=$A P3B_PARAMS_FILE="$WORK/params.txt"
export ANVIL_EXTRA="--hardfork cancun"
AFTER_DEPLOY="$PWD/script/s6f-prove.sh" bash script/stack.sh
