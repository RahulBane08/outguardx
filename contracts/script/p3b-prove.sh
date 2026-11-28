#!/bin/bash
# p3b-prove.sh: called by stack.sh (AFTER_DEPLOY) from p3b-limits.sh. anvil fork is up, the stack is deployed. See p3b-limits.sh.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
eval "export $P3B_PARAMS"
KERNEL=$(jq -r .kernel deploy/local-stack.json); BRAINS=$(jq -r .brains deploy/local-stack.json); ENGINE=$(jq -r .engine deploy/local-stack.json)
P=$P3B_ADDR; PK=$P3B_PK
CHAIN=$(cast chain-id --rpc-url "$RPC")
KERNEL_BASE=0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700
SALT=$(cast keccak "salt")
RES=$WORK/p3b-limits.txt; : > "$RES"
say() { echo "$*" | tee -a "$RES"; }
rpc() { cast rpc --rpc-url "$RPC" "$@"; }
SEL_INSUFF=$(cast sig "InsufficientGas(uint256,uint256)")
rpc anvil_setBalance "$P" 0x3635C9ADC5DEA00000 > /dev/null   # 1000 OKB (anvil only)
say "forge $(forge --version | head -1) | anvil $(anvil --version | head -1) | hardfork cancun | chain $CHAIN | player $P | kernel $KERNEL brains $BRAINS engine $ENGINE"

# tx <gaslimit> <to> <sig> args... : sends a REAL signed tx from the player; prints "status gasUsed"
tx() {
  local gl=$1 to=$2; shift 2
  local o; o=$(cast send --json --rpc-url "$RPC" --private-key "$PK" --gas-limit "$gl" --gas-price 50000000 --priority-gas-price 1000000 "$to" "$@" 2>&1)
  if echo "$o" | jq -e .status >/dev/null 2>&1; then echo "$(echo "$o" | jq -r .status) $(( $(echo "$o" | jq -r .gasUsed) ))"; else echo "0xerr ${o//$'\n'/ }" | cut -c1-300; fi
}
snap() { rpc evm_snapshot | tr -d '"'; }
back() { rpc evm_revert "$1" > /dev/null; }
read_run() {
  local s; s=$(cast call --rpc-url "$RPC" "$KERNEL" "getRun(address)((uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,bool,bool,uint40,uint32,uint16))" "$P") || { echo "getRun failed"; exit 1; }
  s=$(echo "$s" | tr -d '()' | sed 's/ \[[^]]*\]//g'); IFS=',' read -r -a R <<< "$(echo "$s" | tr -d ' ')"
}
# R: 0 room 2 turn 3 catches 4 alert 12 status 19 runId
apply_fixture() {   # <file>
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
decode_call() {   # <gaslimit> <to> <sig> args...: eth_call at that gas limit, returns the revert data (selector decoded if InsufficientGas)
  local gl=$1 to=$2; shift 2
  local o d; o=$(cast call --rpc-url "$RPC" --from "$P" --gas-limit "$gl" "$to" "$@" 2>&1)
  d=$(echo "$o" | grep -oE '0x[0-9a-fA-F]{8,}' | tail -1)
  if [ "${d:0:10}" = "$SEL_INSUFF" ]; then echo "revert InsufficientGas(need $(cast to-dec "0x${d:10:64}"), have $(cast to-dec "0x${d:74:64}"))"; else echo "${o//$'\n'/ }" | cut -c1-200; fi
}
FAILS=0
expect() { [ "$2" = "$3" ] || { say "FAIL $1: got '$2' expected '$3'"; FAILS=$((FAILS+1)); return; }; say "ok   $1: $2"; }

for set in 1 2; do
  eval "TL=\$TL_$set; K=\$K_$set; MV=\$MV_$set; RL=\$RL_$set"
  # negative control: P3B_CLAIM_DELTA=-100000 makes the claimed think limit too small; this script must then FAIL
  TL=$((TL + ${P3B_CLAIM_DELTA:-0}))
  [ $set = 1 ] && label=FULL || label=JOINT
  say "================ $label (set $set)"
  # ---------------- THINK: guard 0, worst record
  SPRE=$(snap)   # every set starts from the same clean chain state (no run of the previous set)
  su=$(tx 1500000 "$KERNEL" "startRun(address,uint40,uint16,uint32)" 0x0000000000000000000000000000000000000000 0 "$set" 0); expect "$label startRun" "${su%% *}" 0x1
  SBASE=$(snap)
  apply_fixture "$WORK/fx-think-$set.txt"
  read_run; TURN=${R[2]}; RUNID=${R[19]}
  say "think g0: claimed complete tx gas limit $TL (isolated-test B + 21,012)"
  expect "$label think limit under the 16,000,000 per-tx ceiling" "$([ "$TL" -le 16000000 ] && echo yes || echo no)" yes
  # at the claimed limit: success
  S=$(snap); r0=$(tx "$TL" "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" 0 "$RUNID" "$TURN"); back "$S"
  say "think g0 at the claimed limit $TL: $r0"
  expect "$label think at the claimed limit: status" "${r0%% *}" 0x1
  # the REAL boundary of this state: bisection with real txs (step down until a failing limit is found)
  lo=$((TL-50000))
  while :; do S=$(snap); r=$(tx "$lo" "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" 0 "$RUNID" "$TURN"); back "$S"; [ "${r%% *}" = 0x1 ] || break; lo=$((lo-50000)); done
  hi=$TL
  while [ $((hi-lo)) -gt 1 ]; do
    mid=$(( (lo+hi)/2 )); S=$(snap); r=$(tx "$mid" "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" 0 "$RUNID" "$TURN"); back "$S"
    [ "${r%% *}" = 0x1 ] && hi=$mid || lo=$mid
  done
  say "think g0 REAL boundary on anvil (cancun): $hi complete tx gas limit; claimed $TL; claimed - real = $((TL-hi))"
  expect "$label think real boundary <= claimed limit" "$([ "$hi" -le "$TL" ] && echo yes || echo no)" yes
  S=$(snap); r1=$(tx $((hi-1)) "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" 0 "$RUNID" "$TURN"); back "$S"
  say "think g0 at real boundary - 1 = $((hi-1)): $r1"
  expect "$label think at real boundary - 1: mined as a FAILED tx, status" "${r1%% *}" 0x0
  dc=$(decode_call $((hi-1)) "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" 0 "$RUNID" "$TURN")
  say "  eth_call at real boundary - 1 (same state): $dc"
  expect "$label think at real boundary - 1 reverts with the named error" "${dc%%(*}" "revert InsufficientGas"
  back "$SPRE"; SPRE=$(snap)
  # ---------------- REVEAL: worst outcome
  su=$(tx 1500000 "$KERNEL" "startRun(address,uint40,uint16,uint32)" 0x0000000000000000000000000000000000000000 0 "$set" 0); expect "$label startRun (reveal)" "${su%% *}" 0x1
  apply_fixture "$WORK/fx-reveal-$set.txt"
  ALERT0=$(awk '$1=="alert"{print $2}' "$WORK/fx-reveal-$set.txt"); CATCH0=$(awk '$1=="catches"{print $2}' "$WORK/fx-reveal-$set.txt")
  read_run; RUNID=${R[19]}; TURN=${R[2]}
  H=$(cast keccak "$(cast abi-encode 'f(address,uint32,uint8,uint8,bytes32,uint256,address,uint16)' "$P" "$RUNID" "$TURN" "$MV" "$SALT" "$CHAIN" "$KERNEL" "$set")")
  c=$(tx 500000 "$KERNEL" "commit(address,bytes32,uint32,uint8)" "$P" "$H" "$RUNID" "$TURN"); expect "$label commit" "${c%% *}" 0x1
  SC=$(snap); CB=$(cast block-number --rpc-url "$RPC"); TS0=$(cast block latest --field timestamp --rpc-url "$RPC")
  hit=0
  for t in $(seq 1 80); do
    back "$SC"; SC=$(snap)
    rpc evm_setNextBlockTimestamp $((TS0 + 7 + t)) > /dev/null
    for g in 0 1 2; do
      fl=$(cast call --rpc-url "$RPC" "$BRAINS" "gasFloor(uint16,uint8)(uint256)" "$set" "$g" | awk '{print $1}')
      th=$(tx $((fl + 700000)) "$BRAINS" "think(address,uint8,uint32,uint8)" "$P" "$g" "$RUNID" "$TURN"); [ "${th%% *}" = 0x1 ] || { say "FAIL think g$g in reveal setup: $th"; exit 1; }
    done
    S2=$(snap)
    rv=$(tx "$RL" "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT")
    if [ "${rv%% *}" = 0x1 ]; then
      read_run; st=${R[12]}; ca=${R[3]}; al=${R[4]}
      case $K in
        0) [ "$st" = 0 ] && [ "$ca" = 0 ] && [ "$al" = "$ALERT0" ] && hit=1 ;;
        1) [ "$st" = 1 ] && hit=1 ;; 2) [ "$st" = 2 ] && hit=1 ;; 3) [ "$st" = 4 ] && hit=1 ;;
        4) [ "$st" = 0 ] && [ "$al" = 3 ] && [ "$ALERT0" -lt 3 ] && hit=1 ;; 5) [ "$st" = 3 ] && hit=1 ;;
        6) [ "$st" = 0 ] && [ "$ca" = $((CATCH0+1)) ] && hit=1 ;;
      esac
    fi
    [ $hit = 1 ] && break
  done
  [ $hit = 1 ] || { say "FAIL $label: outcome k=$K not reached in 80 block-hash tries"; FAILS=$((FAILS+1)); continue; }
  say "reveal outcome k=$K reached on try $t (block timestamp varied to vary the hash): at the claimed sweep limit $RL: $rv"
  expect "$label reveal at the claimed limit $RL: outcome reached, status" "${rv%% *}" 0x1
  back "$S2"
  # client limit
  S2=$(snap); rc=$(tx 500000 "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT"); back "$S2"; S2=$(snap)
  say "reveal at the client limit 500000: $rc"
  expect "$label reveal at the client limit 500000: status" "${rc%% *}" 0x1
  # real minimum for THIS state: bisection with real txs
  lo=100000; hi=$RL; WEIRD=0
  while [ $((hi-lo)) -gt 1 ]; do
    mid=$(( (lo+hi)/2 )); s=$(snap); rm=$(tx "$mid" "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT")
    ok=0; if [ "${rm%% *}" = 0x1 ]; then read_run; case $K in 0) [ "${R[12]}" = 0 ] && [ "${R[3]}" = 0 ] && ok=1;; 1) [ "${R[12]}" = 1 ] && ok=1;; 2) [ "${R[12]}" = 2 ] && ok=1;; 3) [ "${R[12]}" = 4 ] && ok=1;; 4) [ "${R[12]}" = 0 ] && [ "${R[4]}" = 3 ] && ok=1;; 5) [ "${R[12]}" = 3 ] && ok=1;; 6) [ "${R[12]}" = 0 ] && [ "${R[3]}" = $((CATCH0+1)) ] && ok=1;; esac; fi
    back "$s"
    [ "${rm%% *}" = 0x1 ] && [ $ok = 0 ] && WEIRD=$((WEIRD+1))
    [ $ok = 1 ] && hi=$mid || lo=$mid
  done
  say "real minimum complete tx gas limit of this reveal state: $hi (same outcome); claimed (sweep maximum) $RL; client limit 500000"
  expect "$label real minimum <= claimed sweep maximum" "$([ $hi -le $RL ] && echo yes || echo no)" yes
  s=$(snap); rl=$(tx $((hi-1)) "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT"); back "$s"
  say "reveal at real minimum - 1 = $((hi-1)): $rl"
  expect "$label reveal at real minimum - 1: mined as a FAILED tx, status" "${rl%% *}" 0x0
  # the revert data below is only an observation (empty data = a failure inside the call, e.g. out of gas); it is NOT the OOG proof
  say "  eth_call at real minimum - 1 (observation only, not asserted): $(decode_call $((hi-1)) "$KERNEL" "reveal(address,uint8,bytes32)" "$P" "$MV" "$SALT")"
  say "  bisection probes that mined OK but with another outcome (silent degrade): $WEIRD"
  expect "$label no silent degrade below the minimum" "$WEIRD" 0
  back "$SPRE" 2>/dev/null || true
done
say "P3B LIMITS: failures $FAILS"
exit $FAILS
