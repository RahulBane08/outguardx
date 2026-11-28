#!/bin/bash
# s6f-prove.sh: called by stack.sh (AFTER_DEPLOY) from s6f-limits.sh. anvil fork is up, the stack is deployed. See s6f-limits.sh.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
set -a; . "$P3B_PARAMS_FILE"; set +a
KERNEL=$(jq -r .kernel deploy/local-stack.json); BRAINS=$(jq -r .brains deploy/local-stack.json); ENGINE=$(jq -r .engine deploy/local-stack.json)
P=$P3B_ADDR; PK=$P3B_PK
CHAIN=$(cast chain-id --rpc-url "$RPC")
KERNEL_BASE=0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700
SALT=$(cast keccak "salt")
RES=$WORK/s6f-limits.txt; : > "$RES"
say() { echo "$*" | tee -a "$RES"; }
rpc() { cast rpc --rpc-url "$RPC" "$@"; }
SEL_INSUFF=$(cast sig "InsufficientGas(uint256,uint256)")
T_DETAIL=$(cast keccak "TurnDetail(address,uint32,uint256)"); T_THOUGHT=$(cast keccak "Thought(address,uint32,uint8,uint8,uint8,uint8,uint8)")
CLIENT=$(jq -r .clientRevealGasLimit deploy/stack-config.json)
rpc anvil_setBalance "$P" 0x3635C9ADC5DEA00000 > /dev/null
say "forge $(forge --version | head -1) | anvil $(anvil --version | head -1) | hardfork cancun | chain $CHAIN | player $P | client reveal limit $CLIENT"

# tx <gaslimit> <to> <sig> args... : REAL signed tx; prints "status gasUsed nLogs nThought nDetail"
tx() {
  local gl=$1 to=$2; shift 2
  local o; o=$(cast send --json --rpc-url "$RPC" --private-key "$PK" --gas-limit "$gl" --gas-price 50000000 --priority-gas-price 1000000 "$to" "$@" 2>&1)
  if echo "$o" | jq -e .status >/dev/null 2>&1; then
    echo "$(echo "$o" | jq -r .status) $(( $(echo "$o" | jq -r .gasUsed) )) $(echo "$o" | jq -r --arg t "$T_THOUGHT" --arg d "$T_DETAIL" '[(.logs|length), ([.logs[]|select(.topics[0]==$t)]|length), ([.logs[]|select(.topics[0]==$d)]|length)]|join(" ")')"
  else echo "0xerr 0 -1 -1 -1 ${o//$'\n'/ }" | cut -c1-300; fi
}
snap() { rpc evm_snapshot | tr -d '"'; }
back() { rpc evm_revert "$1" > /dev/null; }
read_run() {
  local s; s=$(cast call --rpc-url "$RPC" "$KERNEL" "getRun(address)((uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,bool,bool,uint40,uint32,uint16))" "$P") || { echo "getRun failed"; exit 1; }
  s=$(echo "$s" | tr -d '()' | sed 's/ \[[^]]*\]//g'); IFS=',' read -r -a R <<< "$(echo "$s" | tr -d ' ')"
}
# digest of everything a failed tx must not change: run, commitment, the notebooks of all three modes (Kernel view), the forecast cache, the Engine playMode
digest() {
  { cast call --rpc-url "$RPC" "$KERNEL" "getRun(address)((uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,bool,bool,uint40,uint32,uint16))" "$P"
    cast call --rpc-url "$RPC" "$KERNEL" "getCommit(address)(bytes32,uint40)" "$P"
    for m in 0 1 2; do cast call --rpc-url "$RPC" "$KERNEL" "getNotebooks(address,uint8)(uint256,uint256,uint256)" "$P" $m; done
    cast call --rpc-url "$RPC" "$BRAINS" "forecasts(address)(uint8,(uint8[3],uint8[3],uint8[3]))" "$P"
  } 2>&1 | cast keccak
}
apply_fixture() {
  local f=$1 c a b
  while read -r c a b; do
    case $c in
      engine) rpc anvil_setStorageAt "$ENGINE" "$a" "$b" > /dev/null ;;
      brains) rpc anvil_setStorageAt "$BRAINS" "$a" "$b" > /dev/null ;;
      kernel_turn)
        local slot w; slot=$(cast index address "$P" "$(cast to-uint256 $((KERNEL_BASE + 2)))")
        w=$(cast storage --rpc-url "$RPC" "$KERNEL" "$slot")
        w=$(printf '0x%s%02x' "${w:2:62}" "$a")
        rpc anvil_setStorageAt "$KERNEL" "$slot" "$w" > /dev/null ;;
    esac
  done < "$f"
}
FAILS=0
BASE=$(snap)
expect() { [ "$2" = "$3" ] || { say "FAIL $1: got '$2' expected '$3'"; FAILS=$((FAILS+1)); return; }; say "ok   $1: $2"; }
MODES=(Easy Medium Hard)

for set in 1 2; do for mode in 0 1 2; do
  label="set$set/${MODES[$mode]}"
  say "================ $label"
  back "$BASE"; BASE=$(snap); SPRE=$(snap)
  # ---------------- THINK, every guard
  for g in 0 1 2; do
    eval "TL=\$TL_${set}_${mode}_${g}"; TL=$((TL + ${P3B_CLAIM_DELTA:-0}))
    back "$SPRE"; SPRE=$(snap)
    su=$(tx 1500000 "$KERNEL" "startRun(address,uint40,uint16,uint8,uint32)" 0x0000000000000000000000000000000000000000 0 "$set" "$mode" 0); expect "$label startRun(4-arg)" "${su%% *}" 0x1
    apply_fixture "$WORK/fx-think-$set-$mode-$g.txt"
    read_run; TURN=${R[2]}; RUNID=${R[19]}   # H7: think names the run and turn the fixture state is at
    expect "$label g$g claimed limit under 16,000,000" "$([ "$TL" -le 16000000 ] && echo yes || echo no)" yes
    D0=$(digest)
    S=$(snap); r0=$(tx "$TL" "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" $g "$RUNID" "$TURN"); back "$S"
    say "$label think g$g at the claimed limit (ENTRY BUDGET) $TL: status/gasUsed(receipt)/logs/thought/detail = $r0"
    read -r st gu nl nt nd _ <<< "$r0"
    expect "$label think g$g claimed limit: status" "$st" 0x1
    expect "$label think g$g claimed limit: exactly one Thought log" "$nl/$nt" "1/1"
    lo=$((TL-50000))
    while :; do S=$(snap); r=$(tx "$lo" "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" $g "$RUNID" "$TURN"); back "$S"; [ "${r%% *}" = 0x1 ] || break; lo=$((lo-50000)); done
    hi=$TL
    while [ $((hi-lo)) -gt 1 ]; do
      mid=$(( (lo+hi)/2 )); S=$(snap); r=$(tx "$mid" "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" $g "$RUNID" "$TURN"); back "$S"
      [ "${r%% *}" = 0x1 ] && hi=$mid || lo=$mid
    done
    say "$label think g$g REAL boundary $hi (complete tx limit); claimed $TL; claimed - real = $((TL-hi)); receipt gasUsed at the limit $gu"
    expect "$label think g$g real boundary <= claimed" "$([ "$hi" -le "$TL" ] && echo yes || echo no)" yes
    S=$(snap); r1=$(tx $((hi-1)) "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" $g "$RUNID" "$TURN")
    read -r st1 gu1 nl1 nt1 nd1 _ <<< "$r1"
    say "$label think g$g at real boundary - 1 = $((hi-1)): status $st1 gasUsed $gu1 logs $nl1"
    expect "$label think g$g boundary-1: FAILED tx status" "$st1" 0x0
    expect "$label think g$g boundary-1: ZERO logs" "$nl1" 0
    expect "$label think g$g boundary-1: commit / notebooks / cache / run unchanged" "$(digest)" "$D0"
    d=$(cast call --rpc-url "$RPC" --from "$P" --gas-limit $((hi-1)) "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" $g "$RUNID" "$TURN" 2>&1 | grep -oE '0x[0-9a-fA-F]{8,}' | tail -1)
    expect "$label think g$g boundary-1: named error" "${d:0:10}" "$SEL_INSUFF"
    # retry at the limit succeeds with exactly one Thought (state is the failed tx's: nothing changed)
    rr=$(tx "$TL" "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" $g "$RUNID" "$TURN"); read -r st2 gu2 nl2 nt2 nd2 _ <<< "$rr"
    expect "$label think g$g retry: status" "$st2" 0x1
    expect "$label think g$g retry: exactly one Thought" "$nl2/$nt2" "1/1"
    back "$S"
  done
  # ---------------- REVEAL: worst outcome of the sweep for this set + mode
  back "$SPRE"; SPRE=$(snap)
  eval "RV=\$RV_${set}_${mode}"; K=${RV%%:*}; r_=${RV#*:}; MV=${r_%%:*}; RL=${r_#*:}
  su=$(tx 1500000 "$KERNEL" "startRun(address,uint40,uint16,uint8,uint32)" 0x0000000000000000000000000000000000000000 0 "$set" "$mode" 0); expect "$label startRun (reveal)" "${su%% *}" 0x1
  apply_fixture "$WORK/fx-reveal-$set-$mode.txt"
  ALERT0=$(awk '$1=="alert"{print $2}' "$WORK/fx-reveal-$set-$mode.txt"); CATCH0=$(awk '$1=="catches"{print $2}' "$WORK/fx-reveal-$set-$mode.txt")
  read_run; RUNID=${R[19]}; TURN=${R[2]}
  H=$(cast keccak "$(cast abi-encode 'f(address,uint32,uint8,uint8,bytes32,uint256,address,uint16)' "$P" "$RUNID" "$TURN" "$MV" "$SALT" "$CHAIN" "$KERNEL" "$set")")
  c=$(tx 500000 "$KERNEL" "commit(address,bytes32,uint32,uint8)" "$P" "$H" "$RUNID" "$TURN"); expect "$label commit" "${c%% *}" 0x1
  SC=$(snap); TS0=$(cast block latest --field timestamp --rpc-url "$RPC")
  hit=0
  for t in $(seq 1 120); do
    back "$SC"; SC=$(snap)
    rpc evm_setNextBlockTimestamp $((TS0 + 7 + t)) > /dev/null
    for g in 0 1 2; do
      fl=$(cast call --rpc-url "$RPC" "$BRAINS" "gasFloor(uint16,uint8)(uint256)" "$set" "$g" | awk '{print $1}')
      th=$(tx $((fl + 700000)) "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" "$g" "$RUNID" "$TURN"); [ "${th%% *}" = 0x1 ] || { say "FAIL think g$g in reveal setup: $th"; exit 1; }
    done
    S2=$(snap)
    rv=$(tx "$RL" "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT")
    if [ "${rv%% *}" = 0x1 ]; then
      read_run; st=${R[12]}; ca=${R[3]}; al=${R[4]}; op=${R[13]}
      case $K in
        0) [ "$st" = 0 ] && [ "$ca" = 0 ] && [ "$al" = "$ALERT0" ] && hit=1 ;;
        1) [ "$st" = 1 ] && hit=1 ;; 2) [ "$st" = 2 ] && hit=1 ;; 3) [ "$st" = 4 ] && hit=1 ;;
        4) [ "$st" = 0 ] && [ "$al" = 3 ] && [ "$ALERT0" -lt 3 ] && hit=1 ;; 5) [ "$st" = 3 ] && hit=1 ;;
        6) [ "$st" = 0 ] && [ "$ca" = $((CATCH0+1)) ] && hit=1 ;;
        7) [ "$st" = 0 ] && [ "$ALERT0" = 3 ] && [ "$al" = 2 ] && hit=1 ;;
        8) [ "$st" = 0 ] && [ "$op" = 1 ] && hit=1 ;;
      esac
    fi
    [ $hit = 1 ] && break
  done
  [ $hit = 1 ] || { say "FAIL $label: outcome k=$K not reached in 120 block-hash tries"; FAILS=$((FAILS+1)); continue; }
  read -r st gu nl nt nd _ <<< "$rv"
  say "$label reveal outcome k=$K reached on try $t: at the sweep limit (ENTRY BUDGET) $RL: status $st receipt gasUsed $gu logs $nl TurnDetail $nd"
  expect "$label reveal at the sweep limit: status" "$st" 0x1
  expect "$label reveal TurnDetail count (Easy 0, Medium/Hard exactly 1)" "$nd" "$([ $mode = 0 ] && echo 0 || echo 1)"
  back "$S2"
  S2=$(snap); rc=$(tx "$CLIENT" "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT"); back "$S2"
  say "$label reveal at the client limit $CLIENT: $rc"
  expect "$label reveal at the client limit: status" "${rc%% *}" 0x1
  # real minimum for THIS state (same outcome), bisection with real txs
  okout() { case $K in 0) [ "${R[12]}" = 0 ] && [ "${R[3]}" = 0 ];; 1) [ "${R[12]}" = 1 ];; 2) [ "${R[12]}" = 2 ];; 3) [ "${R[12]}" = 4 ];; 4) [ "${R[12]}" = 0 ] && [ "${R[4]}" = 3 ];; 5) [ "${R[12]}" = 3 ];; 6) [ "${R[12]}" = 0 ] && [ "${R[3]}" = $((CATCH0+1)) ];; 7) [ "${R[12]}" = 0 ] && [ "${R[4]}" = 2 ];; 8) [ "${R[12]}" = 0 ] && [ "${R[13]}" = 1 ];; esac; }
  lo=100000; hi=$RL; WEIRD=0
  while [ $((hi-lo)) -gt 1 ]; do
    mid=$(( (lo+hi)/2 )); s=$(snap); rm=$(tx "$mid" "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT")
    ok=0; if [ "${rm%% *}" = 0x1 ]; then read_run; okout && ok=1; fi
    back "$s"
    [ "${rm%% *}" = 0x1 ] && [ $ok = 0 ] && WEIRD=$((WEIRD+1))
    [ $ok = 1 ] && hi=$mid || lo=$mid
  done
  say "$label real minimum complete tx limit of this reveal state: $hi; sweep limit $RL; client limit $CLIENT"
  expect "$label real minimum <= sweep limit" "$([ $hi -le $RL ] && echo yes || echo no)" yes
  expect "$label no silent degrade below the minimum" "$WEIRD" 0
  D0=$(digest)
  s=$(snap); rl=$(tx $((hi-1)) "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT")
  read -r st1 gu1 nl1 nt1 nd1 _ <<< "$rl"
  say "$label reveal at real minimum - 1 = $((hi-1)): status $st1 gasUsed $gu1 logs $nl1"
  expect "$label reveal minimum-1: FAILED tx status" "$st1" 0x0
  expect "$label reveal minimum-1: ZERO logs" "$nl1" 0
  expect "$label reveal minimum-1: commitment / notebooks / cache / run unchanged" "$(digest)" "$D0"
  rr=$(tx "$CLIENT" "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT"); read -r st2 gu2 nl2 nt2 nd2 _ <<< "$rr"
  say "$label reveal retry at the client limit: status $st2 gasUsed $gu2 logs $nl2 TurnDetail $nd2"
  expect "$label reveal retry: status" "$st2" 0x1
  expect "$label reveal retry: TurnDetail count" "$nd2" "$([ $mode = 0 ] && echo 0 || echo 1)"
  back "$s"
done; done
say "S6F LIMITS: failures $FAILS"
exit $FAILS
