#!/bin/bash
# smoke.sh: play full runs against the local stack (see stack.sh). Needs anvil up + deploy/local-stack.json.
# Run 1 on set 0 (must be caught 3 times and bribed at least once; at most MAX_BRIBES=3 bribes per run, then the next offer is declined), then one run on set 1.
# Player = anvil account 2, session key = anvil account 3 (the key commits / thinks / reveals; key or player pays bribes).
# Policy: deterministic, among the legal moves take the one that ends nearest a guard (BFS DIST), ties to the lower move.
# Output: lines on stdout, gas per tx in $GASLOG (tsv: type<TAB>gasUsed), per-run results in $RESLOG.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
RPC=${RPC:-http://127.0.0.1:8545}
WORK=${WORK:-/Users/router/work/router/prep/7-hackathons/2026-11-dec-sprint/okx-xlayer-tapeout/runs/s21/work/stack}
GASLOG=${GASLOG:-$WORK/smoke-gas.tsv}
RESLOG=${RESLOG:-$WORK/smoke-results.tsv}
: > "$GASLOG"; : > "$RESLOG"
PK0=0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a
PK1=0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6
P0=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
P1=0x90F79bf6EB2c4f870365E785982E1f101E93b906
CHIPS=$(jq -r .outguardChips deploy/local-stack.json)
BRIBES=$(jq -r .outguardBribes deploy/local-stack.json)
MOVES_HEX=5495387365275161042032f1
DIST_HEX=00010102020303030404010001010202020303040101000201020302040302010200020101020203020201020001020103020302020101000101020203020301020100020103030302020101020003010403040203020103000404040303020203010400
SALTN=0
MAX_BRIBES=${MAX_BRIBES:-3}   # pay at most this many bribes per run, then decline the next offer (price doubles each time)

die() { echo "SMOKE FAIL: $*" >&2; exit 1; }

# send <type> <key> <gaslimit> <to> <sig> [args...] [-- extra cast flags]; logs gas, dies on revert
send() {
  local type=$1 key=$2 gl=$3 to=$4; shift 4
  local out st gu
  out=$(cast send --json --rpc-url "$RPC" --private-key "$key" --gas-limit "$gl" "$to" "$@" 2>&1) || die "$type send failed: $out"
  st=$(echo "$out" | jq -r .status); gu=$(echo "$out" | jq -r .gasUsed)
  [ "$st" = "0x1" ] || die "$type reverted: $out"
  printf '%s\t%d\n' "$type" "$((gu))" >> "$GASLOG"
  LAST_GAS=$((gu))
}

# run_fields: fills R[0..20] from getRun(P0)
read_run() {
  local s; s=$(cast call --rpc-url "$RPC" "$CHIPS" "getRun(address)((uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,bool,bool,uint40,uint32,uint16))" "$P0") || die "getRun"
  s=$(echo "$s" | tr -d '()' | sed 's/ \[[^]]*\]//g')
  IFS=',' read -r -a R <<< "$(echo "$s" | tr -d ' ')"
}
# R: 0 room 1 hist 2 turn 3 catches 4 alert 5 lock 6 stun 7 pos1 8 pos2 9 pos3 10 w1 11 w3 12 status 13 opening 14 last4Len 15 last4 16 started 17 committed 18 commitBlock 19 runId 20 set

nib() { local i=$((23-$1)); echo $((16#${MOVES_HEX:$i:1})); }
dist() { local i=$((2*$1)); echo $((16#${DIST_HEX:$i:2})); }

pick_move() {
  local mask room=${R[0]} opening=${R[13]} best=99 bm=-1 m d sc g p
  mask=$(cast call --rpc-url "$RPC" "$CHIPS" "legalMoves(address)(uint8)" "$P0" | awk '{print $1}')
  for m in 0 1 2 3; do
    [ $(( (mask >> m) & 1 )) -eq 1 ] || continue
    if [ $m -eq 3 ]; then d=$room
    elif [ $m -eq 0 ] && { [ "$room" -eq 6 ] || [ "$room" -eq 7 ]; } && [ "$opening" -eq 0 ]; then d=$room
    else d=$(nib $((room*3+m))); fi
    sc=99
    for p in "${R[7]}" "${R[8]}" "${R[9]}"; do
      [ "$p" -le 9 ] 2>/dev/null || continue
      g=$(dist $((p*10+d))); [ "$g" -lt "$sc" ] && sc=$g
    done
    if [ "$sc" -lt "$best" ]; then best=$sc; bm=$m; fi
  done
  [ "$bm" -ge 0 ] || die "no legal move (mask $mask)"
  MOVE=$bm
}

# play_run <set> <label>: starts a run and plays to its end. Sets globals RUN_*.
play_run() {
  local set=$1 label=$2 exp turn_n=0 catches=0 bribes=0 paid=0 last_price=0 i salt h cb before_c before_s price
  exp=$(( $(cast block-number --rpc-url "$RPC") + 100000 ))
  send startRun "$PK0" 1500000 "$CHIPS" "startRun(address,uint40,uint16)" "$P1" "$exp" "$set"
  read_run
  local runid=${R[19]}
  echo "RUN $label set=$set runId=$runid start gas=$LAST_GAS"
  for i in $(seq 1 200); do
    read_run
    case "${R[12]}" in
      0) ;;
      4) if [ "$bribes" -ge "$MAX_BRIBES" ]; then
           send decline "$PK1" 500000 "$CHIPS" "declineRescue(address)" "$P0"
           echo "  DECLINE offer (already paid $bribes bribes) gas=$LAST_GAS"; continue
         fi
         price=$(cast call --rpc-url "$RPC" "$BRIBES" "price(address)(uint256)" "$P0" | awk '{print $1}')
         if [ $((bribes % 2)) -eq 0 ]; then payer=key; pk=$PK1; else payer=player; pk=$PK0; fi
         send bribe "$pk" 1000000 "$BRIBES" "pay(address)" "$P0" --value "$price"
         bribes=$((bribes+1)); paid=$((paid+price)); last_price=$price
         echo "  BRIBE #$bribes price=$price wei payer=$payer gas=$LAST_GAS"; continue ;;
      *) break ;;
    esac
    pick_move
    SALTN=$((SALTN+1)); salt=$(cast keccak "salt-$SALTN")
    h=$(cast keccak "$(cast abi-encode 'f(address,uint32,uint8,uint8,bytes32)' "$P0" "${R[19]}" "${R[2]}" "$MOVE" "$salt")")
    before_c=${R[3]}; local t=${R[2]} room=${R[0]}
    send commit "$PK1" 500000 "$CHIPS" "commit(address,bytes32)" "$P0" "$h"
    cast rpc --rpc-url "$RPC" evm_mine > /dev/null || die "evm_mine"
    for g in 0 1 2; do send think "$PK1" 20000000 "$CHIPS" "think(address,uint8)" "$P0" "$g"; done
    send reveal "$PK1" 3000000 "$CHIPS" "reveal(address,uint8,bytes32)" "$P0" "$MOVE" "$salt"
    read_run
    turn_n=$((turn_n+1))
    if [ "${R[3]}" -gt "$before_c" ] || { [ "${R[12]}" = 4 ] && [ "${R[3]}" = "$before_c" ]; }; then catches=$((catches+1)); mark=CAUGHT; else mark=; fi
    echo "  turn $t room $room move $MOVE -> room ${R[0]} catches ${R[3]} status ${R[12]} $mark (reveal gas $LAST_GAS)"
  done
  read_run
  [ "${R[12]}" != 0 ] && [ "${R[12]}" != 4 ] || die "run $label did not end"
  RUN_TURNS=$turn_n; RUN_CATCHES=$catches; RUN_BRIBES=$bribes; RUN_PAID=$paid; RUN_LASTPRICE=$last_price; RUN_STATUS=${R[12]}
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$set" "$turn_n" "$catches" "$bribes" "$paid" "$RUN_STATUS" >> "$RESLOG"
  echo "RUN $label done: turns=$turn_n catches=$catches bribes=$bribes paid=${paid}wei finalStatus=$RUN_STATUS (1 escaped 2 caught 3 timeout)"
}

echo "STAND-IN CHIP: every guard slot of every set is the M3-L chip (not trained FULL/JOINT)"
ok=0
for attempt in 1 2 3 4 5 6; do
  play_run 0 "set0-try$attempt"
  if [ "$RUN_BRIBES" -ge 1 ] && [ "$RUN_CATCHES" -ge 3 ]; then ok=1; break; fi
  echo "run had no bribe (catches=$RUN_CATCHES); trying again"
done
[ $ok -eq 1 ] || die "no run on set 0 reached a bribe"
play_run 1 "set1"
echo "SMOKE OK"
