#!/bin/bash
# Runs with anvil UP and the stack deployed (called by stack.sh through AFTER_DEPLOY, cwd = contracts/).
set -uo pipefail
export RPC=${RPC:-http://127.0.0.1:8545}
export STACK_JSON="$(pwd)/deploy/local-stack.json"
cd "$CLIENT_DIR" || exit 1
FILES=${TEST_FILES:-$(ls test/stack/*.test.mjs)}
node --test --test-concurrency=1 --test-timeout=2400000 $FILES
