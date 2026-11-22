#!/bin/bash
# measure-gas-minima.sh [out.json]: writes deploy/gas-minima.json = the MEASURED minimum successful gas LIMIT of every deploy tx type.
# Local anvil fork only. Takes the dry-run plan of DeployStack, replays it tx by tx in order and bisects each tx's smallest successful
# limit with evm_snapshot / evm_revert (tolerance 64 gas, the upper end is recorded), then sends it for real so the next tx sees the right state.
# Run through safe-run.sh:  safe-run.sh <log> bash contracts/script/measure-gas-minima.sh
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
OUTJSON=${1:-deploy/gas-minima.json}
export WORK=${WORK:-${TMPDIR:-/tmp}/outguardx-minima} PORT=${PORT:-8547}
source script/lib-fork.sh; trap fork_down EXIT
fork_up || exit 1
# only the dry-run file is wanted (--dry-only needs no minima file)
rm -rf "$WORK/g"; GUARD_OUT="$WORK/g" PK=$ANVIL_PK bash script/deploy-guarded.sh --rpc "$RPC" --dry-only >/dev/null 2>&1
# binding: hashes of every input the minima depend on (src, DeployStack, stack-config, foundry.toml, chip files, forge + solc versions, forkBlock)
python3 -I script/deploy_guard.py binding > "$WORK/binding.json" || { echo "cannot compute the binding"; exit 1; }
[ "$(jq -r .forkBlock "$WORK/binding.json")" = "$FORK_BLOCK" ] || { echo "FORK_BLOCK $FORK_BLOCK differs from the pinned default in lib-fork.sh: refusing to write minima"; exit 1; }
DRY="$WORK/g/broadcast/DeployStack.s.sol/196/dry-run/run-latest.json"; [ -s "$DRY" ] || { echo "no dry-run plan"; exit 1; }
python3 -I - "$DRY" "$RPC" "$OUTJSON" "$ANVIL_ADDR" "$WORK/binding.json" <<'PY'
import json, subprocess, sys, time
dry, rpc, outp, frm, bindp = sys.argv[1:6]
binding = json.load(open(bindp))
def rpcc(m, *p): 
    r = subprocess.run(["cast", "rpc", "--rpc-url", rpc, m] + [json.dumps(x) for x in p], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return json.loads(r.stdout)
def send(t, gas):
    x = t["transaction"]; tx = {"from": frm, "gas": hex(gas), "value": x.get("value") or "0x0", "data": x.get("input") or x.get("data")}
    if x.get("to"): tx["to"] = x["to"]
    h = rpcc("eth_sendTransaction", tx)
    r = None
    for _ in range(200):   # anvil mines asynchronously: poll for the receipt
        r = rpcc("eth_getTransactionReceipt", h)
        if r is not None: break
        time.sleep(0.05)
    assert r is not None, "no receipt for %s" % h
    return int(r["status"], 16) == 1
txs = json.load(open(dry))["transactions"]; minima = []
for i, t in enumerate(txs):
    k = ("create:" + str(t.get("contractName"))) if not t["transaction"].get("to") else ("call:" + t["function"] if t.get("function") else "call:selector:" + (t["transaction"].get("input") or t["transaction"].get("data"))[:10])
    hi = int(t["transaction"]["gas"], 16) ; lo = 21000
    sid = rpcc("evm_snapshot"); ok = send(t, hi); rpcc("evm_revert", sid)
    assert ok, "tx %d %s fails at its dry-run limit %d" % (i, k, hi)
    while hi - lo > 64:
        mid = (lo + hi) // 2; sid = rpcc("evm_snapshot")
        if send(t, mid): hi = mid
        else: lo = mid
        rpcc("evm_revert", sid)
    assert send(t, int(t["transaction"]["gas"], 16)), "real send failed"
    minima.append({"i": i, "tx": k, "min": hi})
    print(i, k, "min successful limit <=", hi, "dry-run limit", int(t["transaction"]["gas"], 16), flush=True)
json.dump({"headroomBps": 150, "method": "anvil fork replay of the DeployStack dry-run plan, bisection per tx with evm_snapshot/evm_revert, tolerance 64 gas (upper end recorded); one entry per planned tx, in plan order",
           "forkBlock": binding["forkBlock"], "foundry": binding["forge --version"].splitlines()[0],
           "binding": binding, "minima": minima}, open(outp, "w"), indent=1)
print("wrote", outp)
PY
