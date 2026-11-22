#!/bin/bash
# lib-fork.sh: sourced by the deploy-guarded test / minima scripts. LOCAL anvil fork of X Layer (read-only public RPC) with anvil
# test accounts only. Functions: fork_up (needs WORK, PORT, FORK_BLOCK, GAS_LIMIT), fork_down. NEVER used against a real network.
FORK_URL=${FORK_URL:-https://rpc.xlayer.tech}
FORK_BLOCK=${FORK_BLOCK:-76447400}
GAS_LIMIT=${GAS_LIMIT:-210000000}
# PUBLIC anvil test account #2 (deployer/player, clean of EIP-7702 code on X Layer) - holds no real funds.
ANVIL_PK=0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a
ANVIL_ADDR=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
ANVIL_PID=
fork_down() { [ -n "$ANVIL_PID" ] && kill "$ANVIL_PID" 2>/dev/null && wait "$ANVIL_PID" 2>/dev/null; ANVIL_PID=; }
fork_up() {
  mkdir -p "$WORK"; RPC=http://127.0.0.1:$PORT
  if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then echo "port $PORT busy" >&2; return 1; fi
  anvil --fork-url "$FORK_URL" --fork-block-number "$FORK_BLOCK" --port "$PORT" --gas-limit "$GAS_LIMIT" \
    --base-fee 20000000 --gas-price 50000000 --accounts 4 --balance 100000 > "$WORK/anvil.log" 2>&1 &
  ANVIL_PID=$!
  for i in $(seq 1 90); do cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break; kill -0 "$ANVIL_PID" 2>/dev/null || { echo "anvil died" >&2; return 1; }; sleep 1; done
  local PROC=0x0f096F9669b082Df098Db16157Aeb848BD59d504 TR BEM slot old b found= AMT=1000000000000000000000000 base
  TR=$(cast call --rpc-url "$RPC" "$PROC" "transistors()(address)"); BEM=$(cast call --rpc-url "$RPC" "$TR" "BEM()(address)")
  cast rpc --rpc-url "$RPC" anvil_setBalance "$ANVIL_ADDR" 0x84595161401484a000000 >/dev/null
  for base in $(seq 0 20) 0x52c63247e1f47db19d5ce0460030c497f067ca4cebf71ba98eeadabe20bace00; do
    slot=$(cast index address "$ANVIL_ADDR" "$base"); old=$(cast storage --rpc-url "$RPC" "$BEM" "$slot")
    cast rpc --rpc-url "$RPC" anvil_setStorageAt "$BEM" "$slot" "$(cast to-uint256 $AMT)" >/dev/null
    b=$(cast call --rpc-url "$RPC" "$BEM" "balanceOf(address)(uint256)" "$ANVIL_ADDR" | awk '{print $1}')
    if [ "$b" = "$AMT" ]; then found=$base; break; fi
    cast rpc --rpc-url "$RPC" anvil_setStorageAt "$BEM" "$slot" "$old" >/dev/null
  done
  [ -n "$found" ] || { echo "could not find BEM balance slot" >&2; return 1; }
  cast rpc --rpc-url "$RPC" anvil_setBlockTimestampInterval 12 >/dev/null || return 1
}
