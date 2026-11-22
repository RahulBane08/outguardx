#!/bin/bash
# lib-gascheck.sh: FAIL-CLOSED deploy gas-limit check, sourced by stack.sh and deploy-guarded.sh.
#   check_tx_limits <forge broadcast / dry-run json> <max-limit-exclusive>
# Returns non-zero (never skips) when: the file is missing or empty, it has no transactions, any transaction has no gas limit,
# or any gas limit is >= max. Prints the maximum limit found.
check_tx_limits() {
  local f="$1" max="$2" m
  [ -n "$f" ] && [ -s "$f" ] || { echo "GAS CHECK FAILED: broadcast file missing or empty: ${f:-<unset>}" >&2; return 1; }
  m=$(python3 -I - "$f" <<'PY'
import json, sys
try:
    t = json.load(open(sys.argv[1]))["transactions"]
    assert isinstance(t, list) and len(t) > 0
    print(max(int(x["transaction"]["gas"], 0) for x in t))
except Exception:
    print("BAD")
PY
)
  [[ "$m" =~ ^[0-9]+$ ]] || { echo "GAS CHECK FAILED: no transactions, or a transaction without a gas limit, in $f" >&2; return 1; }
  echo "max deploy tx gas LIMIT $m (must be < $max)"
  [ "$m" -lt "$max" ] || { echo "DEPLOY TX GAS LIMIT $m >= $max" >&2; return 1; }
}
