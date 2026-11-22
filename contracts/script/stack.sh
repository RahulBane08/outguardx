#!/bin/bash
# stack.sh: anvil fork of X Layer + whole game deployed + smoke runs + summary. Kills anvil on exit. Non-zero on failure.
# Run through the memory guard:  <runs/s21/tools>/safe-run.sh <log> bash contracts/script/stack.sh
# One heavy command at a time. Needs: foundry, jq. Chips: the real FULL + JOINT sets, see deploy/stack-config.json.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
export WORK=${WORK:-${TMPDIR:-/tmp}/outguardx-stack}
mkdir -p "$WORK"
PORT=${PORT:-8545}
export RPC=http://127.0.0.1:$PORT
FORK_URL=${FORK_URL:-https://rpc.xlayer.tech}
FORK_BLOCK=${FORK_BLOCK:-76447400}
export FORK=1   # tells DeployStack this is a local fork (owner/treasury default to the deployer). NEVER set this on mainnet.
# PUBLIC anvil test account #2 (Foundry default): local fork only, holds no real funds.
export PK=0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a
P0=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
P1=0x90F79bf6EB2c4f870365E785982E1f101E93b906
T0=$(date +%s)
ANVIL_PID=
cleanup() { [ -n "$ANVIL_PID" ] && kill "$ANVIL_PID" 2>/dev/null && wait "$ANVIL_PID" 2>/dev/null; }
trap cleanup EXIT

if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then echo "port $PORT busy" >&2; exit 1; fi
rm -f deploy/local-stack.json deploy/stack-pending.json
echo "== anvil fork $FORK_URL @ $FORK_BLOCK"
anvil --fork-url "$FORK_URL" --fork-block-number "$FORK_BLOCK" --port "$PORT" --gas-limit 210000000 \
  --base-fee 20000000 --gas-price 50000000 --accounts 4 --balance 100000 ${ANVIL_EXTRA:-} > "$WORK/anvil.log" 2>&1 &
ANVIL_PID=$!
for i in $(seq 1 90); do cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break; kill -0 "$ANVIL_PID" 2>/dev/null || { echo "anvil died"; tail "$WORK/anvil.log"; exit 1; }; sleep 1; done
cast block-number --rpc-url "$RPC" >/dev/null 2>&1 || { echo "anvil not ready"; exit 1; }
echo "chainid $(cast chain-id --rpc-url "$RPC") block $(cast block-number --rpc-url "$RPC")"

echo "== fund the deployer/player (anvil account 2) (OKB + BEM)"
# NOTE: anvil keys 0 and 1 carry EIP-7702 delegation code on X Layer mainnet (forge's script sim then reverts the ERC1155 mint
# to them), so the deployer/player is account 2 and the session key account 3 (both clean).
PROC=0x0f096F9669b082Df098Db16157Aeb848BD59d504
TR=$(cast call --rpc-url "$RPC" "$PROC" "transistors()(address)")
BEM=$(cast call --rpc-url "$RPC" "$TR" "BEM()(address)")
cast rpc --rpc-url "$RPC" anvil_setBalance "$P0" 0x84595161401484a000000 >/dev/null  # 1e24 wei OKB
AMT=1000000000000000000000000
found=
for base in $(seq 0 20) 0x52c63247e1f47db19d5ce0460030c497f067ca4cebf71ba98eeadabe20bace00; do
  slot=$(cast index address "$P0" "$base")
  old=$(cast storage --rpc-url "$RPC" "$BEM" "$slot")
  cast rpc --rpc-url "$RPC" anvil_setStorageAt "$BEM" "$slot" "$(cast to-uint256 $AMT)" >/dev/null
  b=$(cast call --rpc-url "$RPC" "$BEM" "balanceOf(address)(uint256)" "$P0" | awk '{print $1}')
  if [ "$b" = "$AMT" ]; then found=$base; break; fi
  cast rpc --rpc-url "$RPC" anvil_setStorageAt "$BEM" "$slot" "$old" >/dev/null   # failed probe: restore, leave no stray write
done
[ -n "$found" ] || { echo "could not find BEM balance slot"; exit 1; }
echo "BEM $BEM balance slot base $found, balance $(cast call --rpc-url "$RPC" "$BEM" "balanceOf(address)(uint256)" "$P0" | awk '{print $1}')"

# deterministic block timestamps (blockhash seeds the game, so identical txs + identical timestamps = identical run)
cast rpc --rpc-url "$RPC" anvil_setBlockTimestampInterval 12 >/dev/null || { echo "cannot fix block timestamp interval"; exit 1; }

echo "== DeployStack: 4 impls + ONE OutguardDeployer tx (Kernel left CLOSED), accept x4, owner() == OWNER asserted on all four, THEN kernel.setOpen(true) (real FULL + JOINT chips, Encoder219; config deploy/stack-config.json)"
forge script script/DeployStack.s.sol:DeployStack --rpc-url "$RPC" --broadcast --private-key "$PK" --threads 2 --slow --with-gas-price 50000000 --priority-gas-price 1000000 --gas-estimate-multiplier 110 2>&1 | tee "$WORK/deploy.log" | grep -E "chip |OutguardDeployer|Kernel|Engine|Brains|Bribes|Lens|Error|error|revert|ONCHAIN|Total Paid" 
[ "${PIPESTATUS[0]}" -eq 0 ] || { echo "deploy failed, see $WORK/deploy.log"; exit 1; }
[ -s deploy/stack-pending.json ] || { echo "no stack-pending.json"; exit 1; }
BC=broadcast/DeployStack.s.sol/196/run-latest.json
if [ -s "$BC" ]; then
  : > "$WORK/deploy-gas.tsv"
  for h in $(jq -r '.transactions[]|select(.hash!=null)|"\(.contractName // .function // "call"):\(.hash)"' "$BC"); do
    printf '%s\t%d\n' "${h%%:*}" "$(cast receipt --rpc-url "$RPC" "${h#*:}" gasUsed | awk '{print $1}')" >> "$WORK/deploy-gas.tsv"
  done
  echo "deploy gas by tx (name, gasUsed):"; cat "$WORK/deploy-gas.tsv"
  # S6f item 8: every deploy tx must carry a gas LIMIT under 16,000,000 (EIP-7825 caps a tx at 16,777,216 where adopted; forge's default 130% estimate multiplier put the
  # tape-out limits at 16.5M-17.4M, above the cap, hence --gas-estimate-multiplier 110 above)
  MAXGAS=$(python3 -c 'import json,sys; print(max(int(t["transaction"]["gas"],16) for t in json.load(open(sys.argv[1]))["transactions"] if t["transaction"].get("gas")))' "$BC")
  echo "max deploy tx gas LIMIT $MAXGAS (must be < 16,000,000)"
  [ "$MAXGAS" -lt 16000000 ] || { echo "DEPLOY TX GAS LIMIT $MAXGAS >= 16,000,000"; exit 1; }
fi

echo "== verify wiring from chain (no broadcast) -> writes local-stack.json only if it holds"
forge script script/DeployStack.s.sol:DeployStack --sig 'verify()' --rpc-url "$RPC" 2>&1 | tee "$WORK/verify.log" | grep -E "VERIFIED|Error|error|revert"
[ "${PIPESTATUS[0]}" -eq 0 ] || { echo "VERIFY FAILED, see $WORK/verify.log"; exit 1; }
[ -s deploy/local-stack.json ] || { echo "no local-stack.json (verify did not pass)"; exit 1; }

echo "fingerprint after deploy: block $(cast block-number --rpc-url "$RPC") hash $(cast block latest --field hash --rpc-url "$RPC") ts $(cast block latest --field timestamp --rpc-url "$RPC")"

# AFTER_DEPLOY=<script>: run that script against the freshly deployed stack (anvil still up) instead of the smoke runs (P3b: p3b-prove.sh)
if [ -n "${AFTER_DEPLOY:-}" ]; then echo "== AFTER_DEPLOY: $AFTER_DEPLOY"; bash "$AFTER_DEPLOY"; exit $?; fi

for b in $(seq -f %.0f $((FORK_BLOCK+1)) "$(cast block-number --rpc-url "$RPC")"); do cast block "$b" --rpc-url "$RPC" --json | jq -r '[.number,.timestamp,.gasUsed,.hash,(.transactions|join(","))]|@tsv'; done > "$WORK/chain-trace.tsv" 2> "$WORK/chain-trace.err"

echo "== smoke"
bash script/smoke.sh 2>&1 | tee "$WORK/smoke.log"
[ "${PIPESTATUS[0]}" -eq 0 ] || { echo "SMOKE FAILED, see $WORK/smoke.log"; exit 1; }

echo
echo "================ SUMMARY (real FULL + JOINT chips, 2 sets: $(jq -r '.setLabels|join(", ")' deploy/local-stack.json)) ================"
jq -r '"Kernel (proxy)  \(.kernel)\nEngine (proxy)  \(.engine)\nBrains (proxy)  \(.brains)\nBribes (proxy)  \(.bribes)\nLens            \(.lens)\nDeployer        \(.outguardDeployer)\nimpls           \(.implKernel) \(.implEngine) \(.implBrains) \(.implBribes)\nencoders        \(.encoders|join(" "))\ncircuit ids     \(.chipIds|map(tostring)|join(" "))\nbribe base      \(.bribeBase) wei"' deploy/local-stack.json
echo "-- runs (label set turns catches bribes paid_wei final_status)"
cat "$WORK/smoke-results.tsv"
awk -F'\t' '{t+=$3;c+=$4;b+=$5;p+=$6}END{print "TOTAL turns="t" catches="c" bribes="b" paid_wei="p}' "$WORK/smoke-results.tsv"
grep -E "BRIBE" "$WORK/smoke.log" | head -20
echo "-- gas by tx type (count, avg, max, sum)"
awk -F'\t' '{n[$1]++;s[$1]+=$2;if($2>m[$1])m[$1]=$2;T+=$2;N++}END{for(k in n)printf "%-8s n=%-3d avg=%-10d max=%-10d sum=%d\n",k,n[k],s[k]/n[k],m[k],s[k];print "TOTAL txs="N" gas="T}' "$WORK/smoke-gas.tsv"
echo "assertions $(cat "$WORK/smoke-asserts.txt")"
echo "fingerprint block $(cast block-number --rpc-url "$RPC") hash $(cast block latest --field hash --rpc-url "$RPC")"
echo "runtime $(( $(date +%s) - T0 )) s"
