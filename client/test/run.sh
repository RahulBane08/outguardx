#!/bin/bash
# client/test/run.sh [node test files...]   (default: every file in client/test/stack)
# Boots the local anvil fork stack (contracts/script/stack.sh), deploys the game, then runs the node tests against it (AFTER_DEPLOY hook).
# ALWAYS through the guard, one heavy job at a time:
#   runs/s21/tools/safe-run.sh <log in runs/s23/work/> bash client/test/run.sh
# Fork = read-only public RPC. Anvil public test keys only, no mainnet, no funds.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
export CLIENT_DIR="$(cd "$HERE/.." && pwd)"
export TEST_FILES="${*:-}"
export CONTRACTS_DIR="${REPO:-$CLIENT_DIR/..}/contracts"
export AFTER_DEPLOY="$HERE/after.sh"
cd "${REPO:-$CLIENT_DIR/..}" || exit 1
exec bash contracts/script/stack.sh
