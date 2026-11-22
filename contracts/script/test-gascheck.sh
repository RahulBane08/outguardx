#!/bin/bash
# test-gascheck.sh: unit test of the fail-closed check_tx_limits (script/lib-gascheck.sh), used by stack.sh. No network.
cd "$(dirname "$0")/.." || exit 1
source "${GASCHECK_LIB:-script/lib-gascheck.sh}"
T=$(mktemp -d); fails=0
echo '{"transactions":[{"transaction":{"gas":"0xe00000"}},{"transaction":{"gas":"0x100"}}]}' > $T/ok.json      # 14,680,064
echo '{"transactions":[{"transaction":{"gas":"0xf42400"}}]}' > $T/eq.json                                    # exactly 16,000,000
echo '{"transactions":[{"transaction":{"gas":"0xf423ff"}}]}' > $T/just.json                                  # 15,999,999
echo '{"transactions":[]}' > $T/none.json; : > $T/empty.json; echo '{"transactions":[{"transaction":{}}]}' > $T/nogas.json
echo 'not json' > $T/junk.json
t() { check_tx_limits "$T/$1.json" 16000000 >/dev/null 2>&1; rc=$?; if [ "$rc" = "$2" ]; then echo "PASS $1 rc=$rc"; else echo "FAIL $1 rc=$rc expected $2"; fails=$((fails+1)); fi; }
t ok 0; t just 0; t eq 1; t none 1; t empty 1; t nogas 1; t junk 1; t missing 1
rm -rf $T; echo "failures $fails"; [ $fails = 0 ]
