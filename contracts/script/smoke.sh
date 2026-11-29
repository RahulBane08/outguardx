#!/bin/bash
# smoke.sh: play full runs against the local stack (see stack.sh). Needs anvil up + deploy/local-stack.json.
# ACCEPTANCE TEST: every claim is asserted from CONTRACT state (getRun / pendingUntil / OutguardBribes), never inferred from logs.
# One run per chips edition (edition = set id: 1 then 2, both RULES v2 editions played here in Easy with the 3-arg startRun; edition 0 = the legacy v1 house game, not played here), no retries: each run must show 6 catches = 4 offers, 3 payments (price = base x1/x2/x4), then a
# decline ending CAUGHT. Determinism comes from stack.sh (fixed block timestamps -> same blockhash seeds) + the fixed policy below.
# Player = anvil account 2, session key = anvil account 3 (the key commits / thinks / reveals; key or player pays bribes).
# Policy: deterministic, among the legal moves take the one that ends nearest a guard (BFS DIST), ties to the lower move.
# Output: lines on stdout, gas per tx in $GASLOG (tsv: type<TAB>gasUsed), per-run results in $RESLOG.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
RPC=${RPC:-http://127.0.0.1:8545}
WORK=${WORK:-${TMPDIR:-/tmp}/outguardx-stack}
GASLOG=${GASLOG:-$WORK/smoke-gas.tsv}
RESLOG=${RESLOG:-$WORK/smoke-results.tsv}
: > "$GASLOG"; : > "$RESLOG"
# PUBLIC anvil test accounts #2 and #3 (Foundry defaults, same for everyone): local fork only, hold no real funds.
PK0=0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a
PK1=0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6
P0=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
P1=0x90F79bf6EB2c4f870365E785982E1f101E93b906
CHIPS=$(jq -r .kernel deploy/local-stack.json)      # the Kernel PROXY (name kept: every game call goes here)
BRIBES=$(jq -r .bribes deploy/local-stack.json)     # the Bribes PROXY
BRAINS=$(jq -r .brains deploy/local-stack.json)     # the Brains PROXY (think)
ENGINE=$(jq -r .engine deploy/local-stack.json)
LENS=$(jq -r .lens deploy/local-stack.json)
MOVES_HEX=5495387365275161042032f1
DIST_HEX=00010102020303030404010001010202020303040101000201020302040302010200020101020203020201020001020103020302020101000101020203020301020100020103030302020101020003010403040203020103000404040303020203010400
SALTN=0
CHAIN=$(cast chain-id --rpc-url "$RPC")
MAX_BRIBES=3   # pay exactly this many bribes per run, then decline the next offer (price doubles each time); fixed, part of the acceptance spec
REVEAL_GAS=$(jq -r .clientRevealGasLimit deploy/stack-config.json)   # the client reveal tx gas limit (S6f: sweep maximum 422,364 over all play modes, limit 500,000)
EXPECT_OFFERS=4; EXPECT_CATCHES=6; WINDOW=200; THINK_MARGIN=700000   # tx gas LIMIT = floor + margin: through the proxy the limit must be ~floor*64/63 + the ~250k the think spends before the chip call
ASSERTS=0

die() { echo "SMOKE FAIL: $*" >&2; exit 1; }
# expect <what> <actual> <expected>: exit non-zero with a clear message when they differ
expect() { [ "$2" = "$3" ] || die "ASSERT $1: got '$2', expected '$3'"; ASSERTS=$((ASSERTS+1)); }
u() { cast call --rpc-url "$RPC" "$@" | awk '{print $1}'; }   # first word of a cast call result (strips "[1e14]")

# send <type> <key> <gaslimit> <to> <sig> [args...] [-- extra cast flags]; logs gas, dies on revert
send() {
  local type=$1 key=$2 gl=$3 to=$4; shift 4
  local out st gu
  out=$(cast send --json --rpc-url "$RPC" --private-key "$key" --gas-limit "$gl" --gas-price 50000000 --priority-gas-price 1000000 "$to" "$@" 2>&1) || die "$type send failed: $out"
  st=$(echo "$out" | jq -r .status); gu=$(echo "$out" | jq -r .gasUsed)
  [ "$st" = "0x1" ] || die "$type reverted: $out"
  LAST_JSON=$out
  printf '%s\t%d\n' "$type" "$((gu))" >> "$GASLOG"
  LAST_GAS=$((gu)); LAST_BLOCK=$((16#$(echo "$out" | jq -r .blockNumber | sed 's/^0x//')))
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

# contract-state snapshot for the bribe module: sets SNAP_BAL SNAP_SEASON SNAP_SET SNAP_USED
snap_money() {
  local season; season=$(u "$BRIBES" "season()(uint32)")
  SNAP_BAL=$(cast balance --rpc-url "$RPC" "$BRIBES")
  SNAP_SEASON=$(u "$BRIBES" "seasonTotal(uint32)(uint256)" "$season")
  SNAP_SET=$(u "$BRIBES" "setTotal(uint32,uint16)(uint256)" "$season" "$1")
  SNAP_USED=$(u "$BRIBES" "used(address,uint32)(uint8)" "$P0" "$2")
}

nbs() { local m r=; for m in 0 1 2; do r="$r|$(cast call --rpc-url "$RPC" "$CHIPS" "getNotebooks(address,uint8)(uint256,uint256,uint256)" "$P0" $m | tr '\n' ' ')"; done; echo "$r"; }
T_DETAIL=$(cast keccak "TurnDetail(address,uint32,uint256)")
BRIEF_SIG="briefing(address)((uint8[3],uint8,uint8,uint8,bool,uint8,uint8,uint8,uint8[3],uint8[3],uint8[3],uint8[3],bool[3],(bool,uint8,uint8,uint16,uint64,uint64)[4]))"
# play_run <set> <label> <prevRunId> [playMode 0..2, default 0 = Easy, started with the 3-arg overload]: starts a run and plays to its end, asserting contract state at every step.
play_run() {
  local set=$1 label=$2 prev=$3 mode=${4:-0} turn_n=0 bribes=0 offers=0 paid=0 i salt h cb t room before_c before_s price pu runid base brains
  base=$(u "$BRIBES" "basePrice()(uint256)")
  brains=$BRAINS
  exp=$(( $(cast block-number --rpc-url "$RPC") + 100000 ))
  local NB0; NB0=$(nbs)
  if [ "$mode" = 0 ]; then send startRun "$PK0" 1500000 "$CHIPS" "startRun(address,uint40,uint16,uint32)" "$P1" "$exp" "$set" "$prev"
  else send startRun "$PK0" 1500000 "$CHIPS" "startRun(address,uint40,uint16,uint8,uint32)" "$P1" "$exp" "$set" "$mode" "$prev"; fi
  expect "$label start: RunMode event / engine playMode" "$(u "$ENGINE" "playMode(address)(uint8)" "$P0")" "$mode"
  read_run
  runid=${R[19]}
  expect "$label start: status ACTIVE" "${R[12]}" 0
  expect "$label start: brainsSet" "${R[20]}" "$set"
  expect "$label start: runId incremented" "$runid" $((prev+1))
  expect "$label start: turn" "${R[2]}" 0
  expect "$label start: catches" "${R[3]}" 0
  expect "$label start: pendingUntil" "$(u "$CHIPS" "pendingUntil(address)(uint40)" "$P0")" 0
  echo "RUN $label set=$set runId=$runid start gas=$LAST_GAS"
  for i in $(seq 1 200); do
    read_run
    case "${R[12]}" in
      0) ;;
      4) # an offer is open: contract must say PENDING with a valid deadline; price must be base << paid-so-far
         pu=$(u "$CHIPS" "pendingUntil(address)(uint40)" "$P0")
         before_c=${R[3]}
         price=$(u "$BRIBES" "price(address)(uint256)" "$P0")
         expect "$label offer$offers: price = base x 2^$bribes" "$price" $((base << bribes))
         expect "$label offer$offers: used before" "$(u "$BRIBES" "used(address,uint32)(uint8)" "$P0" "$runid")" "$bribes"
         if [ "$bribes" -ge "$MAX_BRIBES" ]; then
           send decline "$PK1" 500000 "$CHIPS" "declineRescue(address,uint32,uint40)" "$P0" "$runid" "$pu"
           read_run
           expect "$label decline: status CAUGHT" "${R[12]}" 2
           expect "$label decline: catches unchanged" "${R[3]}" "$before_c"
           expect "$label decline: pendingUntil cleared" "$(u "$CHIPS" "pendingUntil(address)(uint40)" "$P0")" 0
           expect "$label decline: used unchanged" "$(u "$BRIBES" "used(address,uint32)(uint8)" "$P0" "$runid")" "$bribes"
           echo "  DECLINE offer #$offers (paid $bribes bribes) gas=$LAST_GAS -> CAUGHT"; continue
         fi
         # a payment that names another run (a stale quote) is refused with WrongRun and changes nothing
         out=$(cast call --rpc-url "$RPC" --from "$P0" --value "$price" "$BRIBES" "pay(address,uint32,uint8)" "$P0" $((runid+1)) "$bribes" 2>&1)
         case "$out" in *"$(cast sig 'WrongRun(uint32,uint32)')"*|*"WrongRun"*) ok=WrongRun;; *) ok="other: $out";; esac
         expect "$label offer$offers: pay for another run reverts WrongRun" "$ok" WrongRun
         snap_money "$set" "$runid"; local b0=$SNAP_BAL s0=$SNAP_SEASON t0=$SNAP_SET
         if [ $((bribes % 2)) -eq 0 ]; then payer=key; pk=$PK1; else payer=player; pk=$PK0; fi
         send bribe "$pk" 1000000 "$BRIBES" "pay(address,uint32,uint8)" "$P0" "$runid" "$bribes" --value "$price"
         read_run
         expect "$label pay$((bribes+1)): status ACTIVE" "${R[12]}" 0
         expect "$label pay$((bribes+1)): room back in the Cell" "${R[0]}" 0
         expect "$label pay$((bribes+1)): catches unchanged" "${R[3]}" "$before_c"
         expect "$label pay$((bribes+1)): pendingUntil cleared" "$(u "$CHIPS" "pendingUntil(address)(uint40)" "$P0")" 0
         snap_money "$set" "$runid"
         expect "$label pay$((bribes+1)): used++" "$SNAP_USED" $((bribes+1))
         expect "$label pay$((bribes+1)): module balance += price" "$SNAP_BAL" $((b0+price))
         expect "$label pay$((bribes+1)): seasonTotal += price" "$SNAP_SEASON" $((s0+price))
         expect "$label pay$((bribes+1)): setTotal += price" "$SNAP_SET" $((t0+price))
         bribes=$((bribes+1)); paid=$((paid+price))
         echo "  BRIBE #$bribes price=$price wei payer=$payer gas=$LAST_GAS"; continue ;;
      *) break ;;
    esac
    pick_move
    SALTN=$((SALTN+1)); salt=$(cast keccak "salt-$SALTN")
    h=$(cast keccak "$(cast abi-encode 'f(address,uint32,uint8,uint8,bytes32,uint256,address,uint16)' "$P0" "${R[19]}" "${R[2]}" "$MOVE" "$salt" "$CHAIN" "$CHIPS" "$set")")  # domain: + chainid + kernel + editionId
    before_c=${R[3]}; t=${R[2]}; room=${R[0]}
    send commit "$PK1" 500000 "$CHIPS" "commit(address,bytes32,uint32,uint8)" "$P0" "$h" "${R[19]}" "${R[2]}"
    cast rpc --rpc-url "$RPC" evm_mine > /dev/null || die "evm_mine"
    # briefing readiness: before the three forecasts the Lens says NotReady (a normal loading state), never a partial briefing
    nr=$(cast call --rpc-url "$RPC" "$LENS" "briefing(address)" "$P0" 2>&1)
    case "$nr" in *"$(cast sig 'NotReady(uint8)')"*|*NotReady*) ok=NotReady;; *) ok="other: ${nr:0:100}";; esac
    expect "$label turn $t: briefing before the forecasts reverts NotReady" "$ok" NotReady
    for g in 0 1 2; do
      # realistic limit: the brains' own gas floor for guard g + a small margin (send dies on revert, so success is asserted)
      local fl; fl=$(u "$brains" "gasFloor(uint16,uint8)(uint256)" "$set" "$g")
      send think "$PK1" $((fl+THINK_MARGIN)) "$BRAINS" "think(address,uint8,uint32,uint8)" "$P0" "$g" "$runid" "$t"
    done
    bj=$(cast call --json --rpc-url "$RPC" "$LENS" "$BRIEF_SIG" "$P0") || die "briefing after the forecasts"
    bc=$(python3 -I script/s6f_check.py briefing "$mode" "$bj"); expect "$label turn $t: briefing hidden fields / odds ($bc)" "${bc%% *}" OK
    arrows=$(echo "$bc" | awk '{print $2}')
    send reveal "$PK1" "$REVEAL_GAS" "$CHIPS" "reveal(address,uint8,bytes32)" "$P0" "$MOVE" "$salt"
    dc=$(python3 -I script/s6f_check.py detail "$mode" "$LAST_JSON" "$T_DETAIL" "$arrows"); expect "$label turn $t: TurnDetail count + briefing arrows match the reveal's pass-1 plan ($dc)" "${dc%% *}" OK
    local rb=$LAST_BLOCK
    read_run
    turn_n=$((turn_n+1))
    expect "$label turn $t: contract turn advanced" "${R[2]}" $((t+1))
    pu=$(u "$CHIPS" "pendingUntil(address)(uint40)" "$P0")
    if [ "${R[3]}" -gt "$before_c" ]; then
      expect "$label turn $t: catches +1" "${R[3]}" $((before_c+1))
      mark=CAUGHT
      if [ "${R[12]}" = 4 ]; then
        offers=$((offers+1))
        expect "$label catch ${R[3]}: offer only from the 3rd catch" "$([ "${R[3]}" -ge 3 ] && echo y)" y
        expect "$label catch ${R[3]}: pendingUntil = reveal block + $WINDOW" "$pu" $((rb+WINDOW))
        [ "$pu" -ge "$(cast block-number --rpc-url "$RPC")" ] || die "ASSERT $label: pendingUntil $pu is already in the past"; ASSERTS=$((ASSERTS+1))
      else
        expect "$label catch ${R[3]}: no offer before the 3rd catch (status ACTIVE)" "$(echo "${R[3]}:${R[12]}" | awk -F: '$1<3 && $2==0{print "ok"}')" ok
        expect "$label catch ${R[3]}: pendingUntil 0" "$pu" 0
      fi
    else
      mark=; expect "$label turn $t: no catch, pendingUntil 0" "$pu" 0
    fi
    echo "  turn $t room $room move $MOVE -> room ${R[0]} catches ${R[3]} status ${R[12]} $mark (reveal gas $LAST_GAS)"
  done
  read_run
  expect "$label end: status CAUGHT" "${R[12]}" 2
  expect "$label end: offers" "$offers" "$EXPECT_OFFERS"
  expect "$label end: payments (contract used)" "$(u "$BRIBES" "used(address,uint32)(uint8)" "$P0" "$runid")" "$MAX_BRIBES"
  expect "$label end: catches (contract)" "${R[3]}" "$EXPECT_CATCHES"
  expect "$label end: pendingUntil cleared" "$(u "$CHIPS" "pendingUntil(address)(uint40)" "$P0")" 0
  expect "$label end: paid = base x (1+2+4)" "$paid" $((base*7))
  RUN_ID=$runid
  local NB1; NB1=$(nbs); IFS='|' read -r -a A0 <<< "$NB0"; IFS='|' read -r -a A1 <<< "$NB1"
  for m in 0 1 2; do
    if [ "$m" = "$mode" ]; then [ "${A0[$((m+1))]}" != "${A1[$((m+1))]}" ] || die "ASSERT $label: notebooks of play mode $m did not change"
    else expect "$label: notebooks of play mode $m untouched by a mode-$mode run (separate shared notebooks per mode)" "${A1[$((m+1))]}" "${A0[$((m+1))]}"; fi
  done; ASSERTS=$((ASSERTS+1))
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$set" "$turn_n" "${R[3]}" "$bribes" "$paid" "${R[12]}" >> "$RESLOG"
  echo "RUN $label done: turns=$turn_n catches=${R[3]} offers=$offers bribes=$bribes paid=${paid}wei finalStatus=${R[12]} (2 = caught)"
}

echo "REAL CHIPS: set 1 = FULL (C2_G1, C3_G2, C2_G3), set 2 = JOINT (C0_J x3), both with Encoder219"
lc() { echo "$1" | tr A-F a-f; }
OWNER_ADDR=$(lc "$P0")
# the deployed wiring itself is part of the acceptance: every reciprocal binding, read back from the four proxies
expect "rescue module is the bribes proxy" "$(lc "$(u "$CHIPS" "rescueModule()(address)")")" "$(lc "$BRIBES")"
expect "bribes.kernel is the kernel proxy" "$(lc "$(u "$BRIBES" "kernel()(address)")")" "$(lc "$CHIPS")"
expect "kernel.engine" "$(lc "$(u "$CHIPS" "engine()(address)")")" "$(lc "$ENGINE")"
expect "engine.kernel" "$(lc "$(u "$ENGINE" "kernel()(address)")")" "$(lc "$CHIPS")"
expect "kernel.brains" "$(lc "$(u "$CHIPS" "brains()(address)")")" "$(lc "$BRAINS")"
expect "brains.kernel" "$(lc "$(u "$BRAINS" "kernel()(address)")")" "$(lc "$CHIPS")"
expect "brains.engine" "$(lc "$(u "$BRAINS" "engine()(address)")")" "$(lc "$ENGINE")"
expect "lens.kernel" "$(lc "$(u "$LENS" "kernel()(address)")")" "$(lc "$CHIPS")"
expect "lens.bribes" "$(lc "$(u "$LENS" "bribes()(address)")")" "$(lc "$BRIBES")"
for pair in "kernel:$CHIPS" "engine:$ENGINE" "brains:$BRAINS" "bribes:$BRIBES"; do
  nm=${pair%%:*}; ad=${pair#*:}
  expect "$nm owner is the final owner (nomination accepted)" "$(lc "$(u "$ad" "owner()(address)")")" "$OWNER_ADDR"
  expect "$nm pendingOwner cleared" "$(u "$ad" "pendingOwner()(address)")" 0x0000000000000000000000000000000000000000
  impl=$(jq -r ".impl$(echo ${nm:0:1} | tr a-z A-Z)${nm:1}" deploy/local-stack.json)
  slot=$(cast storage --rpc-url "$RPC" "$ad" 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)
  expect "$nm proxy points at its implementation (EIP-1967 slot)" "$(lc "0x${slot: -40}")" "$(lc "$impl")"
  expect "$nm implementation cannot be initialised (has code, owner() empty)" "$(cast call --rpc-url "$RPC" "$impl" "owner()(address)")" 0x0000000000000000000000000000000000000000
done
expect "game is open (opened by the owner only after all four nominations were accepted)" "$(u "$CHIPS" "isOpen()(bool)")" true
expect "kernel closedAt is cleared by the opening" "$(u "$CHIPS" "closedAt()(uint40)")" 0
expect "game is not drained" "$(u "$CHIPS" "drained()(bool)")" false
expect "edition count (legacy house + 2 rules-v2 chips editions)" "$(u "$CHIPS" "editionCount()(uint256)")" 3
expect "brains set count (reserved 0 + 2 sets)" "$(u "$BRAINS" "setCount()(uint256)")" 3
expect "set 1 open" "$(u "$BRAINS" "isSetOpen(uint16)(bool)" 1)" true
expect "set 2 open" "$(u "$BRAINS" "isSetOpen(uint16)(bool)" 2)" true
expect "bribes base price" "$(u "$BRIBES" "basePrice()(uint256)")" "$(jq -r .bribeBase deploy/local-stack.json)"
# upgrade authority: even the owner cannot upgrade while the game is open (NotDrained); the revert data names the error
NOTDRAINED=$(cast sig "NotDrained()")
for pair in "kernel:$CHIPS" "engine:$ENGINE" "brains:$BRAINS" "bribes:$BRIBES"; do
  nm=${pair%%:*}; ad=${pair#*:}
  impl=$(jq -r ".impl$(echo ${nm:0:1} | tr a-z A-Z)${nm:1}" deploy/local-stack.json)
  out=$(cast call --rpc-url "$RPC" --from "$P0" "$ad" "upgradeToAndCall(address,bytes)" "$impl" 0x 2>&1)
  case "$out" in *"$NOTDRAINED"*|*"NotDrained"*) ok=NotDrained;; *) ok="other: $out";; esac
  expect "$nm: owner upgrade while open reverts NotDrained" "$ok" NotDrained
done
read_run; prev=${R[19]}
play_run 1 "set1" "$prev"
play_run 2 "set2" "$RUN_ID"
n=0
for sm in "1 1" "1 2" "2 1" "2 2"; do
  set=${sm% *}; md=${sm#* }; n=$((n+1))
  play_run "$set" "set${set}-$([ $md = 1 ] && echo Medium || echo Hard)" "$RUN_ID" "$md"
done
bal=$(cast balance --rpc-url "$RPC" "$BRIBES")
expect "module balance = all payments of all six runs" "$bal" $(( $(u "$BRIBES" "basePrice()(uint256)") * 7 * 6 ))
echo "SMOKE OK ($ASSERTS contract-state assertions passed)"
echo "$ASSERTS" > "$WORK/smoke-asserts.txt"
