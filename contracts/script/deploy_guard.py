#!/usr/bin/env python3
"""deploy_guard.py: plan / receipt checks for deploy-guarded.sh (no network except `cast receipt` in `receipts`).
  plan     <dry-run.json> <minima.json> <max_limit> <block_gas_limit> <headroom_bps>   exit 1 on ANY refusal; prints one line per tx
  compare  <dry-run.json> <broadcast.json>                                             exit 1 if the broadcast plan differs from the dry run
  receipts <broadcast.json> <rpc> <report.json> <dry-run.json>                         exit 1 unless every receipt status 1 and gasUsed < limit
Fail closed: any missing / unparsable input is a failure."""
import json, subprocess, sys, hashlib

def load_txs(p):
    d = json.load(open(p))
    t = d["transactions"]
    assert isinstance(t, list) and t, "no transactions"
    return t

def limit(t):
    g = t["transaction"].get("gas")
    assert g not in (None, ""), "tx without gas limit"
    return int(g, 0)

def key(t):
    to = t["transaction"].get("to")
    if not to:
        return "create:" + str(t.get("contractName"))
    if t.get("function"):
        return "call:" + t["function"]
    return "call:selector:" + (t["transaction"].get("input") or t["transaction"].get("data") or "")[:10]

def plan(dry, minima, max_limit, block_gl, bps):
    txs = load_txs(dry)
    m = json.load(open(minima))["minima"]
    bad = []
    if len(m) != len(txs):
        bad.append("plan has %d txs but the measured-minima file has %d (re-measure: script/measure-gas-minima.sh)" % (len(txs), len(m)))
    print("%-3s %-44s %12s %12s %12s" % ("#", "tx", "limit", "min+headroom", "max(16M/block)"))
    for i, t in enumerate(txs):
        k, L = key(t), limit(t)
        mn = None
        if i < len(m):
            if m[i]["tx"] != k: bad.append("tx %d is %s but the measured entry is %s (plan shape changed, re-measure)" % (i, k, m[i]["tx"]))
            else: mn = m[i]["min"]
        need = None if mn is None else -(-mn * (10000 + bps) // 10000)
        print("%-3d %-44s %12d %12s %12d" % (i, k, L, need, min(max_limit - 1, block_gl)))
        if L >= max_limit: bad.append("tx %d %s: limit %d >= %d" % (i, k, L, max_limit))
        if L > block_gl: bad.append("tx %d %s: limit %d > block gas limit %d" % (i, k, L, block_gl))
        if need is None: bad.append("tx %d %s: no measured minimum for this tx (fail closed)" % (i, k))
        elif L < need: bad.append("tx %d %s: limit %d < measured minimum %d + %d bps headroom = %d" % (i, k, L, mn, bps, need))
    for b in bad: print("REFUSE:", b)
    return 1 if bad else 0

def sig(t):
    x = t["transaction"]
    return (t.get("contractName"), t.get("function"), x.get("to"), limit(t), x.get("value"),
            hashlib.sha256((x.get("input") or x.get("data") or "").encode()).hexdigest())

def compare(dry, bc):
    a, b = load_txs(dry), load_txs(bc)
    if len(a) != len(b):
        print("PLAN MISMATCH: %d dry-run txs vs %d broadcast txs" % (len(a), len(b))); return 1
    bad = [i for i in range(len(a)) if sig(a[i]) != sig(b[i])]
    for i in bad: print("PLAN MISMATCH at tx %d: dry %s vs broadcast %s" % (i, sig(a[i])[:4], sig(b[i])[:4]))
    return 1 if bad else 0

def receipts(bc, rpc, report, dry):
    txs = load_txs(bc)
    out, bad = [], []
    for i, t in enumerate(txs):
        h, L = t.get("hash"), limit(t)
        if not h: bad.append("tx %d has no hash" % i); continue
        r = json.loads(subprocess.check_output(["cast", "receipt", "--rpc-url", rpc, "--json", h]))
        used, st = int(r["gasUsed"], 0), int(r["status"], 0)
        out.append({"i": i, "tx": key(t), "hash": h, "gasLimit": L, "gasUsed": used, "status": st, "block": int(r["blockNumber"], 0)})
        if st != 1: bad.append("tx %d %s status %d" % (i, key(t), st))
        if used >= L: bad.append("tx %d %s gasUsed %d >= limit %d" % (i, key(t), used, L))
    json.dump({"plan": [{"i": i, "tx": key(t), "gasLimit": limit(t), "to": t["transaction"].get("to")} for i, t in enumerate(load_txs(dry))],
               "receipts": out, "failures": bad}, open(report, "w"), indent=1)
    for b in bad: print("POST-CHECK FAIL:", b)
    print("receipts: %d txs, max gasUsed %d, failures %d; report %s" % (len(out), max([o["gasUsed"] for o in out] or [0]), len(bad), report))
    return 1 if bad else 0

if __name__ == "__main__":
    try:
        c, a = sys.argv[1], sys.argv[2:]
        if c == "plan": r = plan(a[0], a[1], int(a[2]), int(a[3]), int(a[4]))
        elif c == "compare": r = compare(*a)
        elif c == "receipts": r = receipts(*a)
        else: r = 1
    except Exception as e:
        print("GUARD CHECK ERROR (fail closed): %r" % (e,)); r = 1
    sys.exit(r)
