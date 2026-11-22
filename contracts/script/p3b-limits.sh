#!/bin/bash
echo "SUPERSEDED by script/s6f-limits.sh (the PIN_* constants moved to test/fork/S6fPins.sol)"; exit 2
# p3b-limits.sh: P3b L3. Proves the claimed COMPLETE tx gas limits with REAL signed transactions on an anvil fork (never a live chain):
#   think (worst guard per set): at the claimed limit -> success; at limit - 1 -> the named InsufficientGas
#   reveal (worst outcome per set, found by the P3 sweep): at the claimed limit and at the client limit -> success; the real
#   minimum of the state it reaches is found by bisection (real txs) and the failure one gas below it is decoded.
# Run through the memory guard (ONE heavy job; no nested safe-run):
#   WORK=<runs/s22/work/stackp3b> <runs/s21/tools>/safe-run.sh <log> bash contracts/script/p3b-limits.sh
# Needs test/fork/out/p3-reveal-{full,joint}.txt (run test_revealPerOutcome_* first) and the PIN_* constants of P3Fork.t.sol.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
export WORK=${WORK:?set WORK to a scratch dir}
mkdir -p "$WORK"
OUT=test/fork/out
# a player address with NO zero byte (worst-case calldata: 16 gas per byte), key made here, never reused
while :; do
  J=$(cast wallet new --json); A=$(echo "$J" | jq -r '.[0].address'); K=$(echo "$J" | jq -r '.[0].private_key')
  ok=1; for i in $(seq 0 19); do [ "${A:$((2+2*i)):2}" = "00" ] && ok=0; done
  [ $ok = 1 ] && break
done
echo "player $A (no zero byte)"
export P3B_DUMP=true P3B_PLAYER=$A
pin() { sed -n "s/.*PIN_$1 = \([0-9_]*\);.*/\1/p" test/fork/P3Fork.t.sol | tr -d _; }
rec() { sed -n "s/.*REC_$1 = \([0-9]*\);.*/\1/p" test/fork/P3Fork.t.sol; }
# worst think per set = guard 0 in both sets (the largest B of its set); complete tx limit = B + 21,000 + 12 (zero g byte)
export TL_1=$(( $(pin F0) + 21012 )) TREC_1=$(rec F0) TL_2=$(( $(pin J0) + 21012 )) TREC_2=$(rec J0)
for set in 1 2; do
  tag=$([ $set = 1 ] && echo full || echo joint)
  # worst reveal outcome of the set from the sweep file: k, setup, variant, move, tx limit
  read -r K_$set SI_$set V_$set MV_$set RL_$set < <(python3 - "$OUT/p3-reveal-$tag.txt" <<'P'
import sys
names=["normal move","escape","terminal catch","catch with rescue offer","lockdown","timeout","catch, run goes on"]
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
  eval "echo set $set think limit \$TL_$set rec \$TREC_$set  reveal k \$K_$set setup \$SI_$set variant \$V_$set move \$MV_$set limit \$RL_$set"
  eval "export P3B_SET=$set P3B_REC=\$TREC_$set"
  forge test --isolate --threads 1 --match-path test/fork/P3bFixture.t.sol --match-test test_dumpThink > "$WORK/dump-think-$set.log" 2>&1 || { echo "dump think failed"; tail -20 "$WORK/dump-think-$set.log"; exit 1; }
  cp $OUT/p3b-fixture-think.txt "$WORK/fx-think-$set.txt"
  eval "export P3B_K=\$K_$set P3B_SI=\$SI_$set P3B_V=\$V_$set"
  forge test --isolate --threads 1 --match-path test/fork/P3bFixture.t.sol --match-test test_dumpReveal > "$WORK/dump-reveal-$set.log" 2>&1 || { echo "dump reveal failed"; tail -20 "$WORK/dump-reveal-$set.log"; exit 1; }
  cp $OUT/p3b-fixture-reveal.txt "$WORK/fx-reveal-$set.txt"
done
unset P3B_DUMP
export P3B_PK=$K P3B_ADDR=$A
export P3B_PARAMS="TL_1=$TL_1 TL_2=$TL_2 K_1=$K_1 K_2=$K_2 MV_1=$MV_1 MV_2=$MV_2 RL_1=$RL_1 RL_2=$RL_2"
export ANVIL_EXTRA="--hardfork cancun"   # X Layer runs Cancun (foundry.toml evm_version); anvil's default would be the latest fork
AFTER_DEPLOY="$PWD/script/p3b-prove.sh" bash script/stack.sh
