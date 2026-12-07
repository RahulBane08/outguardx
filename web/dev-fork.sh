#!/bin/bash
# dev-fork.sh: play the web UI against a LOCAL anvil fork of X Layer. Nothing real is spent, nothing is sent to mainnet.
#   bash web/dev-fork.sh            then open  http://localhost:8080/web/?adapter=real&dev=1   (Ctrl-C stops everything)
# It starts the fork and deploys the whole game (contracts/script/stack.sh), mines a block every 2 s (a fork only mines when a
# transaction arrives, so a reveal would wait forever), and serves a COPY of the repo whose web/config.json points at the fork.
# The repo's own web/config.json (mainnet) is never touched. Needs: foundry (anvil, forge, cast), jq, python3, a funded public RPC read.
# Use ONE browser profile per fork: a run belongs to the browser that started it. After a stuck run, stop (Ctrl-C) and start again.
set -uo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
PORT=${SITE_PORT:-8080}
SELF="$REPO/web/dev-fork.sh"

if [ "${DEV_FORK_AFTER:-}" = "1" ]; then   # runs inside stack.sh, with the fork up and the game deployed
  SITE=$(mktemp -d "${TMPDIR:-/tmp}/outguardx-site.XXXXXX")
  cp -R "$REPO/web" "$SITE/web" && cp -R "$REPO/client" "$SITE/client" && rm -rf "$SITE/web/test"
  jq -n --slurpfile s "$REPO/contracts/deploy/local-stack.json" --arg rpc "$RPC" \
    '{rpcUrl:$rpc,chainId:196,kernel:$s[0].kernel,brains:$s[0].brains,lens:$s[0].lens,bribes:$s[0].bribes,editionId:1,deployBlock:76447400}' > "$SITE/web/config.json" || exit 1
  ( while true; do cast rpc anvil_mine 1 --rpc-url "$RPC" >/dev/null 2>&1; sleep 2; done ) & MINER=$!
  ( cd "$SITE" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) & HTTP=$!
  trap 'kill $MINER $HTTP 2>/dev/null; rm -rf "$SITE"' EXIT
  echo
  echo "READY. Open: http://localhost:$PORT/web/?adapter=real&dev=1"
  echo "Sound starts after your first click; the speaker button or M mutes. Ctrl-C stops the fork, the miner and the server."
  wait "$HTTP"
  exit 0
fi

for p in 8545 "$PORT"; do
  if lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1; then echo "port $p is busy: stop what is using it first" >&2; exit 1; fi
done
for t in anvil forge cast jq python3; do command -v "$t" >/dev/null || { echo "missing: $t" >&2; exit 1; }; done
export SITE_PORT="$PORT" AFTER_DEPLOY="$SELF" DEV_FORK_AFTER=1   # stack.sh runs `bash $AFTER_DEPLOY` once the game is deployed
exec bash "$REPO/contracts/script/stack.sh"
