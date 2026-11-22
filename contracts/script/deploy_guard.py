#!/usr/bin/env python3
"""deploy_guard.py: plan / receipt checks for deploy-guarded.sh (no network except `cast receipt` in `receipts`).
  plan     <dry-run.json> <minima.json> <max_limit> <block_gas_limit> <headroom_bps> [<plan.json> <deployer> <nonce0> <gasPrice> <priorityGasPrice>]
                                                       exit 1 on ANY refusal; prints one line per tx; with the optional tail also writes plan.json
                                                       (the exact txs to send: to/create, data, value, nonce, chainId, gas, sha256 each, plan hash) and prints PLANHASH <h>
  verify   <plan.json> <reviewed-plan-hash>             exit 1 unless every tx sha256 and the plan hash recompute and equal the reviewed hash
  send     <plan.json> <reviewed-plan-hash> <rpc> <sent.json>   signs + sends EXACTLY the plan txs one at a time (cast mktx + publish); STOPs on any mismatch
  onchain  <plan.json> <rpc> <sent.json>                 every mined tx equals the plan (from/to/input/value/nonce/gas)
  binding                                                prints the binding json (hashes of every input the minima depend on)
  checkbinding <minima.json>                             exit 1 (naming the keys) unless the minima file's "binding" equals the recomputed one
  compare  <dry-run.json> <broadcast.json> [<plan.json>] exit 1 if the sent plan differs from the dry run (limits may differ only for fixed-100k txs)
  receipts <broadcast.json> <rpc> <report.json> <dry-run.json>                         exit 1 unless every receipt status 1 and gasUsed < limit
Fail closed: any missing / unparsable input is a failure."""
import json, subprocess, sys, hashlib, os, re, glob, time

MIN_BPS = 150; MAX_LIMIT_CAP = 16000000   # hard clamps: env overrides may only be stricter
TINY_BELOW = 100000      # measured min below this = tiny tx: explicit fixed limit
TINY_LIMIT = 100000
TINY_MAX_MIN = 60000     # tiny tx must have min <= this, so the fixed limit is >= 1.66x the minimum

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

def canon(o): return json.dumps(o, sort_keys=True, separators=(",", ":"))
def sha(o): return hashlib.sha256(canon(o).encode()).hexdigest()
TXF = ("i", "key", "contractName", "function", "from", "to", "data", "value", "nonce", "gas", "chainId", "expectAddr")
def tx_sha(t): return sha({k: t.get(k) for k in TXF})
def plan_sha(p): return sha({"chainId": p["chainId"], "deployer": p["deployer"], "fees": p["fees"], "provenance": p["provenance"], "txs": [t["sha256"] for t in p["txs"]]})
MAX_PLAN_AGE = 1200   # blocks: a plan older than this (head - simulation block) is stale and refused; GUARD_MAX_PLAN_AGE may only lower it

def plan(dry, minima, max_limit, block_gl, bps, out=None, deployer=None, n0=None, gp=None, pp=None, kind=None, sb=None, shash=None):
    txs = load_txs(dry)
    m = json.load(open(minima))["minima"]
    bad, ptx = [], []
    if bps < MIN_BPS: bad.append("headroom %d bps < the hard minimum %d bps" % (bps, MIN_BPS))
    if max_limit > MAX_LIMIT_CAP: bad.append("max limit %d > the hard cap %d" % (max_limit, MAX_LIMIT_CAP))
    for e in m:
        if type(e.get("min")) is not int or e["min"] <= 0: bad.append("minima entry %s has an invalid min %r (must be a positive integer)" % (e.get("i"), e.get("min")))
    if len(m) != len(txs):
        bad.append("plan has %d txs but the measured-minima file has %d (re-measure: script/measure-gas-minima.sh)" % (len(txs), len(m)))
    print("%-3s %-44s %12s %12s %12s  %s" % ("#", "tx", "limit", "min+headroom", "max(16M/block)", "rule"))
    for i, t in enumerate(txs):
        k, L = key(t), limit(t)
        mn = None
        if i < len(m):
            if m[i]["tx"] != k: bad.append("tx %d is %s but the measured entry is %s (plan shape changed, re-measure)" % (i, k, m[i]["tx"]))
            else: mn = m[i]["min"]
        if type(mn) is not int or mn <= 0: mn = None
        tiny = mn is not None and mn < TINY_BELOW
        rule = "fixed-100k" if tiny else "min+bps"
        if tiny:
            L = TINY_LIMIT   # planned limit replaces forge's estimate for tiny txs
            need = TINY_LIMIT
            if mn > TINY_MAX_MIN: bad.append("tx %d %s: tiny tx (fixed-100k rule) has measured minimum %d > %d, so the fixed limit %d would be under 1.66x (REFUSE)" % (i, k, mn, TINY_MAX_MIN, TINY_LIMIT))
        else:
            need = None if mn is None else -(-mn * (10000 + bps) // 10000)
        print("%-3d %-44s %12d %12s %12d  %s" % (i, k, L, need, min(max_limit - 1, block_gl), rule if mn is not None else "none"))
        if L >= max_limit: bad.append("tx %d %s: limit %d >= %d" % (i, k, L, max_limit))
        if L > block_gl: bad.append("tx %d %s: limit %d > block gas limit %d" % (i, k, L, block_gl))
        if need is None: bad.append("tx %d %s: no measured minimum for this tx (fail closed)" % (i, k))
        elif L < need: bad.append("tx %d %s: limit %d < measured minimum %d + %d bps headroom = %d" % (i, k, L, mn, bps, need))
        if out:
            x = t["transaction"]
            nonce = int(x["nonce"], 0) if x.get("nonce") not in (None, "") else int(n0) + i
            if nonce != int(n0) + i: bad.append("tx %d %s: planned nonce %d != deployer nonce %s + %d" % (i, k, nonce, n0, i))
            if (x.get("from") or "").lower() != deployer.lower(): bad.append("tx %d %s: from %s is not the deployer %s" % (i, k, x.get("from"), deployer))
            if int(x.get("chainId") or "0x0", 0) != 196: bad.append("tx %d %s: chainId %s is not 196" % (i, k, x.get("chainId")))
            data = (x.get("input") or x.get("data") or "0x").lower()
            to = x.get("to")
            exp = None
            if not to:
                exp = subprocess.check_output(["cast", "compute-address", deployer, "--nonce", str(nonce)], text=True).split()[-1].lower()
                if t.get("contractAddress") and t["contractAddress"].lower() != exp: bad.append("tx %d %s: dry-run contract address %s != computed %s" % (i, k, t["contractAddress"], exp))
            ptx.append({"i": i, "key": k, "rule": rule, "contractName": t.get("contractName"), "function": t.get("function"),
                        "from": deployer.lower(), "to": to.lower() if to else None, "data": data, "value": hex(int(x.get("value") or "0x0", 0)),
                        "nonce": nonce, "gas": L, "chainId": 196, "expectAddr": exp})
    for b in bad: print("REFUSE:", b)
    if bad: return 1
    if out:
        for t in ptx: t["sha256"] = tx_sha(t)
        assert kind in ("local-fork", "live") and shash and sb is not None, "plan provenance needs <local-fork|live> <block> <blockhash>"
        prov = {"minimaSha256": sha_file(minima), "bindingDigest": sha(binding()), "chainId": 196, "simKind": kind,
                "simForkOf": 196 if kind == "local-fork" else None, "simBlock": int(sb), "simBlockHash": shash.lower()}
        p = {"version": 2, "provenance": prov, "chainId": 196, "deployer": deployer.lower(), "fees": {"gasPrice": int(gp), "priorityGasPrice": int(pp)}, "txs": ptx}
        p["planHash"] = plan_sha(p)
        json.dump(p, open(out, "w"), indent=1)
        print("plan file %s: %d txs, fees %s" % (out, len(ptx), p["fees"]))
        print("PLANHASH", p["planHash"])
    return 0

def verify_obj(p, reviewed):
    bad = []
    try:
        for t in p["txs"]:
            if tx_sha(t) != t.get("sha256"):
                bad.append("tx %s: fields do not match their sha256 (data/value/nonce/gas/to edited?)" % t.get("i"))
        if plan_sha(p) != p.get("planHash"): bad.append("plan hash does not recompute from the txs")
        if p.get("planHash") != reviewed: bad.append("plan hash %s != the reviewed plan hash %s" % (p.get("planHash"), reviewed))
    except Exception as e:
        bad.append("plan.json unreadable or malformed: %r" % (e,))
    for b in bad: print("REFUSE: plan.json changed since review:", b)
    return 1 if bad else 0

def verify(planp, reviewed):
    return verify_obj(json.load(open(planp)), reviewed)

def cast(*a):
    r = subprocess.run(["cast"] + list(a), capture_output=True, text=True)
    if r.returncode != 0: raise RuntimeError("cast %s failed: %s" % (a[0], (r.stderr or r.stdout).strip()[:300]))
    return r.stdout.strip()

def hook(stage, i):
    h = os.environ.get("GUARD_TEST_HOOK")
    if h and os.environ.get("GUARD_ALLOW_HOOK") == "1":   # test hook: only ever honoured against a local anvil fork
        subprocess.run([h, stage, str(i)], check=True)

def atomic_write(path, obj, create_only=False):
    """durable write: unique staging file (mkstemp in the target dir, so an existing <path>.tmp is never touched), fsync, publish, fsync the dir.
    create_only: NO-REPLACE publish (hard link then unlink the staging file): raises FileExistsError if anything exists at path, even if it appeared
    after the caller's own existence check. Otherwise os.replace (only for a file this run created itself, i.e. its own journal)."""
    import tempfile
    data = json.dumps(obj, indent=1).encode()
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=os.path.basename(path) + ".", suffix=".stage", dir=d)
    n = int(os.environ.get("GUARD_TEST_KILL_AT_WRITE", "0")) if os.environ.get("GUARD_ALLOW_HOOK") == "1" else 0
    try:
        if n:   # test hook: die half way through the n-th journal write
            cf = os.environ["GUARD_KILL_COUNTER_FILE"]
            c = (int(open(cf).read()) if os.path.exists(cf) else 0) + 1
            open(cf, "w").write(str(c))
            if c == n:
                os.write(fd, data[:len(data) // 2]); os.fsync(fd)
                os._exit(137)
        with os.fdopen(fd, "wb") as f:
            f.write(data); f.flush(); os.fsync(f.fileno())
        if create_only:
            hook("before-publish", path)   # test hook: lets a test create a file at the final path right now
            os.link(tmp, path)             # fails with FileExistsError instead of replacing
            os.unlink(tmp)
        else:
            os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp): os.unlink(tmp)
        raise
    dfd = os.open(d, os.O_RDONLY)
    try: os.fsync(dfd)
    finally: os.close(dfd)

def provenance_static(p, minima, kind_now, accept):
    """checks that need no chain state; returns a refusal text or None"""
    pv = p["provenance"]
    if sha_file(minima) != pv["minimaSha256"]: return "gas minima file %s changed since the plan was made (digest %s != plan %s)" % (minima, sha_file(minima)[:16], pv["minimaSha256"][:16])
    if sha(binding()) != pv["bindingDigest"]: return "build binding changed since the plan was made (binding digest differs from the plan's)"
    if pv.get("chainId") != 196 or p.get("chainId") != 196: return "plan chain id is not 196"
    if kind_now == "live" and pv["simKind"] != "live":
        if pv["simKind"] != "local-fork" or pv.get("simForkOf") != 196: return "plan was simulated on %s, not a fork of 196: refused on a live chain" % pv["simKind"]
        if accept != "1": return "plan was simulated on a LOCAL fork; refused on a live chain unless --accept-fork-plan is given"
    for t in p["txs"]:
        if not (0 < t["gas"] < MAX_LIMIT_CAP): return "tx %s gas limit %s is not in (0, %d)" % (t.get("i"), t["gas"], MAX_LIMIT_CAP)
    return None

def provenance_chain(p, rpc):
    """checks against the chain being sent to: freshness, ancestry, block gas limit"""
    pv = p["provenance"]
    head = int(cast("block-number", "--rpc-url", rpc))
    maxage = min(MAX_PLAN_AGE, int(os.environ.get("GUARD_MAX_PLAN_AGE", MAX_PLAN_AGE)))
    sb = pv["simBlock"]
    if sb > head or head - sb > maxage: return "plan simulation block %d is stale or ahead (head %d, max age %d blocks)" % (sb, head, maxage)
    if cast("block", str(sb), "--field", "hash", "--rpc-url", rpc).lower() != pv["simBlockHash"]: return "plan simulation block %d is not an ancestor of this chain (block hash differs)" % sb
    bgl = int(cast("block", "latest", "--field", "gasLimit", "--rpc-url", rpc))
    for t in p["txs"]:
        if t["gas"] > bgl: return "tx %s gas limit %d > current block gas limit %d" % (t.get("i"), t["gas"], bgl)
    return None

def send_obj(p, reviewed, rpc, sent, minima, kind_now, accept):
    """p is the ONE in-memory plan: verified here, and every signed tx comes from it."""
    done, attempted = [], []
    def stop(msg):
        print("STOP: %s" % msg); print("STOP: txs confirmed so far: %d %s" % (len(done), [d["hash"] for d in done]))
        amb = [a for a in attempted if a["state"] != "confirmed"]
        if amb: print("STOP: RECOVERY: %d attempted tx(s) not confirmed (may still be mined; check each hash before re-running): %s" % (len(amb), json.dumps(amb)))
        if done or attempted:   # a refusal before any send writes no journal (and never touches an earlier one)
            try: persist()
            except Exception as e: print("STOP: could not write %s: %r" % (sent, e))
        return 1
    made = [False]
    def persist():
        atomic_write(sent, {"transactions": done, "attempted": attempted}, create_only=not made[0]); made[0] = True
    try:
        if os.path.exists(sent): return stop("journal %s already exists: one journal per attempt, earlier ones are never overwritten (nothing was sent)" % sent)
        if verify_obj(p, reviewed): return stop("refused before any send (nothing was sent)")
        why = provenance_static(p, minima, kind_now, accept)
        if why: return stop("REFUSE plan provenance: %s (nothing was sent)" % why)
        pk = os.environ["PK"]
        signer = cast("wallet", "address", "--private-key", pk).lower()
        if signer != p["deployer"].lower(): return stop("signer %s (from PK) != plan deployer %s (nothing was sent)" % (signer, p["deployer"]))
        for i, t in enumerate(p["txs"]):
            hook("before-send", i)
            cid = int(cast("chain-id", "--rpc-url", rpc))
            if cid != 196 or cid != t["chainId"]: return stop("tx %d: chain id %d (plan %d, required 196)" % (i, cid, t["chainId"]))
            if i == 0:
                why = provenance_chain(p, rpc)
                if why: return stop("REFUSE plan provenance: %s (nothing was sent)" % why)
            nn = int(cast("nonce", "--rpc-url", rpc, t["from"]))
            if nn != t["nonce"]: return stop("tx %d %s: chain nonce %d != planned nonce %d" % (i, t["key"], nn, t["nonce"]))
            hook("after-check", i)
            a = ["mktx", "--private-key", pk, "--chain", "196", "--nonce", str(t["nonce"]), "--gas-limit", str(t["gas"]),
                 "--gas-price", str(p["fees"]["gasPrice"]), "--priority-gas-price", str(p["fees"]["priorityGasPrice"]), "--value", str(int(t["value"], 16))]
            a += ["--create", t["data"]] if t["to"] is None else [t["to"], t["data"]]
            raw = cast(*a)
            d = json.loads(cast("decode-tx", "--json", raw))   # what is about to be published, field by field
            want = {"signer": t["from"], "to": t["to"], "input": t["data"], "value": t["value"], "nonce": t["nonce"], "gas": t["gas"], "chainId": 196,
                    "maxFeePerGas": p["fees"]["gasPrice"], "maxPriorityFeePerGas": p["fees"]["priorityGasPrice"]}
            got = {"signer": (d.get("signer") or "").lower(), "to": (d.get("to") or None) and d["to"].lower(), "input": (d.get("input") or "0x").lower(),
                   "value": hex(int(d["value"], 0)), "nonce": int(d["nonce"], 0), "gas": int(d["gas"], 0), "chainId": int(d["chainId"], 0),
                   "maxFeePerGas": int(d["maxFeePerGas"], 0), "maxPriorityFeePerGas": int(d["maxPriorityFeePerGas"], 0)}
            diff = [k for k in want if want[k] != got[k]]
            if diff: return stop("tx %d %s: signed envelope differs from the plan in %s (not published)" % (i, t["key"], diff))
            h = cast("keccak", raw)   # the tx hash = keccak256 of the signed raw tx
            rec = {"i": i, "hash": h, "key": t["key"], "nonce": t["nonce"], "state": "signed"}
            attempted.append(rec); persist()   # hash is on disk BEFORE the publish
            rec["state"] = "publishing"; persist()
            cast("publish", "--rpc-url", rpc, raw)
            rec["state"] = "published"
            r = None
            for _ in range(240):
                try: r = json.loads(cast("receipt", "--rpc-url", rpc, "--json", h)); break
                except RuntimeError: time.sleep(0.5)
            done_tx = {"hash": h, "contractName": t["contractName"], "function": t["function"],
                       "transaction": {"to": t["to"], "gas": hex(t["gas"]), "value": t["value"], "input": t["data"], "nonce": hex(t["nonce"])}}
            if r is None: return stop("tx %d %s: no receipt for %s (ambiguous: it may still be mined)" % (i, t["key"], h))
            if (r.get("transactionHash") or "").lower() != h.lower(): return stop("tx %d %s: receipt is for %s, not %s" % (i, t["key"], r.get("transactionHash"), h))
            done.append(done_tx); rec["state"] = "confirmed"; persist()
            if int(r["status"], 0) != 1: return stop("tx %d %s: receipt status %s (reverted), hash %s" % (i, t["key"], r["status"], h))
            if t["to"] is None and (r.get("contractAddress") or "").lower() != t["expectAddr"]:
                return stop("tx %d %s: contractAddress %s != planned %s" % (i, t["key"], r.get("contractAddress"), t["expectAddr"]))
            print("sent tx %d %s nonce %d gas %d %s" % (i, t["key"], t["nonce"], t["gas"], h))
    except Exception as e:
        return stop("unexpected error in the send path: %r" % (e,))
    persist()
    return 0, done


def send(planp, reviewed, rpc, sent, minima, kind_now, accept="0"):
    p = json.load(open(planp))   # read ONCE
    r = send_obj(p, reviewed, rpc, sent, minima, kind_now, accept)
    return r if isinstance(r, int) else r[0]

def run(planp, reviewed, rpc, sent, report, minima, kind_now, accept="0", dry=None):
    """send + post-check in one process from ONE read of plan.json: the post-check never re-opens the path."""
    p = json.load(open(planp))
    if os.path.exists(report) or os.path.realpath(report) == os.path.realpath(sent):
        print("REFUSE: report path %s already exists or aliases the journal: refused before sending" % report); return 1
    r = send_obj(p, reviewed, rpc, sent, minima, kind_now, accept)
    if isinstance(r, int): return r
    hook("after-send", 0)
    d = {"transactions": r[1]}   # the in-memory journal of this run, not a re-read of any file
    print("== post-check (mined txs == the approved in-memory plan, receipts status 1, gasUsed < limit)")
    if dry and compare(dry, d, p): return 1
    if onchain(p, rpc, d): return 1
    return receipts(d, rpc, report, p, reviewed)

def asobj(x): return x if isinstance(x, dict) else json.load(open(x))

def onchain(planp, rpc, sent):
    p = asobj(planp); d = asobj(sent)["transactions"]; bad = []
    if len(d) != len(p["txs"]): bad.append("%d txs sent vs %d planned" % (len(d), len(p["txs"])))
    for i, (t, s) in enumerate(zip(p["txs"], d)):
        c = json.loads(cast("tx", "--rpc-url", rpc, "--json", s["hash"]))
        got = {"from": c["from"].lower(), "to": (c.get("to") or None) and c["to"].lower(), "data": (c.get("input") or "0x").lower(),
               "value": hex(int(c["value"], 0)), "nonce": int(c["nonce"], 0), "gas": int(c["gas"], 0),
               "chainId": int(c["chainId"], 0), "maxFeePerGas": int(c["maxFeePerGas"], 0), "maxPriorityFeePerGas": int(c["maxPriorityFeePerGas"], 0)}
        want = dict(t); want["maxFeePerGas"] = p["fees"]["gasPrice"]; want["maxPriorityFeePerGas"] = p["fees"]["priorityGasPrice"]
        for k in got:
            if got[k] != want[k]: bad.append("tx %d on-chain %s differs from the plan" % (i, k))
    for b in bad: print("ONCHAIN MISMATCH:", b)
    return 1 if bad else 0

def sha_file(p): return hashlib.sha256(open(p, "rb").read()).hexdigest()
def tree_hash(root):
    h = hashlib.sha256(); n = 0
    for d, ds, fs in os.walk(root, followlinks=True):
        ds.sort()
        for f in sorted(fs):
            fp = os.path.join(d, f); h.update(os.path.relpath(fp, root).encode() + b"\0" + hashlib.sha256(open(fp, "rb").read()).digest()); n += 1
    assert n, "empty dependency tree %s (submodule not checked out?)" % root
    return h.hexdigest()

def binding():
    """Bound = the EFFECTIVE build: forge config --json (so FOUNDRY_* env overrides count), every remapping target tree, the deploy inputs, tool versions."""
    b = {}
    srcs = sorted(glob.glob("src/**/*.sol", recursive=True))
    assert srcs, "no src/*.sol"
    for f in srcs: b[f] = sha_file(f)
    b["src file list"] = sha(srcs)
    fixed = ["script/DeployStack.s.sol", "deploy/stack-config.json", "foundry.toml"]
    for f in fixed + list(json.load(open("deploy/stack-config.json"))["chipFiles"]): b[f] = sha_file(f)   # chip files = the netlist/vector files DeployStack reads
    cfg = json.loads(subprocess.check_output(["forge", "config", "--json"], text=True, env={k: v for k, v in os.environ.items() if k != "FOUNDRY_BROADCAST"}))   # FOUNDRY_BROADCAST is the guard's own per-run output dir, not part of the build
    for k, v in cfg.items(): b["forge config." + k] = canon(v)   # one key per effective setting: a diff names the setting
    seen = set()
    for rm in cfg.get("remappings", []):   # resolved dependency sources actually reachable by the build
        pre, _, path = rm.partition("=")
        path = os.path.normpath(path)
        if path in seen: continue
        seen.add(path); b["dep " + pre] = tree_hash(path)
    b["forge --version"] = subprocess.check_output(["forge", "--version"], text=True).strip()
    v = cfg.get("solc")
    assert v, "effective config has no pinned solc"
    sp = os.path.expanduser("~/.svm/%s/solc-%s" % (v, v))
    b["solc --version"] = subprocess.check_output([sp, "--version"], text=True).strip().splitlines()[-1]
    b["forkBlock"] = int(re.search(r"FORK_BLOCK=\$\{FORK_BLOCK:-(\d+)\}", open("script/lib-fork.sh").read()).group(1))
    return b

def checkbinding(minima):
    st = json.load(open(minima)).get("binding")
    if not isinstance(st, dict) or not st:
        print("REFUSE: minima file has no binding (re-measure: script/measure-gas-minima.sh)"); return 1
    now = binding()
    diff = sorted(k for k in set(st) | set(now) if st.get(k) != now.get(k))
    for k in diff: print("REFUSE: binding key differs: %s (measured %s, now %s)" % (k, str(st.get(k))[:70], str(now.get(k))[:70]))
    if diff: print("REFUSE: the gas minima were measured on different inputs; re-measure: script/measure-gas-minima.sh")
    return 1 if diff else 0

def sig(t):
    x = t["transaction"]
    return (t.get("contractName"), t.get("function"), (x.get("to") or "").lower() or None, limit(t), x.get("value"),
            hashlib.sha256((x.get("input") or x.get("data") or "").lower().encode()).hexdigest())

def compare(dry, bc, planp=None):
    a = load_txs(dry); b = (asobj(bc)["transactions"] if isinstance(bc, dict) else load_txs(bc))
    pl = asobj(planp)["txs"] if planp else None
    if len(a) != len(b) or (pl is not None and len(pl) != len(a)):
        print("PLAN MISMATCH: %d dry-run txs vs %d broadcast txs" % (len(a), len(b))); return 1
    def s2(t, fixed):
        s = sig(t)
        return s[:3] + s[4:] if fixed else s   # drop the limit for fixed-100k txs
    bad = []
    for i in range(len(a)):
        fixed = pl is not None and pl[i]["rule"] == "fixed-100k"
        if s2(a[i], fixed) != s2(b[i], fixed): bad.append(i)
        elif fixed and limit(b[i]) != pl[i]["gas"]: bad.append(i)
        elif pl is not None and not fixed and limit(b[i]) != pl[i]["gas"]: bad.append(i)
    for i in bad: print("PLAN MISMATCH at tx %d: dry %s vs broadcast %s" % (i, sig(a[i])[:4], sig(b[i])[:4]))
    return 1 if bad else 0

def receipts(bc, rpc, report, dry, approved=None):
    if os.path.exists(report): print("REFUSE: report path %s already exists (never overwrite a journal or an earlier report)" % report); return 1
    txs = asobj(bc)["transactions"] if isinstance(bc, dict) else load_txs(bc)
    out, bad = [], []
    for i, t in enumerate(txs):
        h, L = t.get("hash"), limit(t)
        if not h: bad.append("tx %d has no hash" % i); continue
        r = json.loads(subprocess.check_output(["cast", "receipt", "--rpc-url", rpc, "--json", h]))
        used, st = int(r["gasUsed"], 0), int(r["status"], 0)
        out.append({"i": i, "tx": key(t), "hash": h, "gasLimit": L, "gasUsed": used, "status": st, "block": int(r["blockNumber"], 0)})
        if st != 1: bad.append("tx %d %s status %d" % (i, key(t), st))
        if used >= L: bad.append("tx %d %s gasUsed %d >= limit %d" % (i, key(t), used, L))
    dd = asobj(dry)
    rows = [{"i": t["i"], "tx": t["key"], "gasLimit": t["gas"], "to": t["to"]} for t in dd["txs"]] if "txs" in dd else \
           [{"i": i, "tx": key(t), "gasLimit": limit(t), "to": t["transaction"].get("to")} for i, t in enumerate(load_txs(dry))]
    try:
        atomic_write(report, {"approvedPlanHash": approved, "provenance": dd.get("provenance"), "plan": rows,
                              "receipts": out, "failures": bad}, create_only=True)
    except FileExistsError:
        print("REFUSE: report path %s appeared meanwhile; refusing to overwrite it" % report); return 1
    for b in bad: print("POST-CHECK FAIL:", b)
    print("receipts: %d txs, max gasUsed %d, failures %d; report %s" % (len(out), max([o["gasUsed"] for o in out] or [0]), len(bad), report))
    return 1 if bad else 0

if __name__ == "__main__":
    try:
        c, a = sys.argv[1], sys.argv[2:]
        if c == "plan": r = plan(a[0], a[1], int(a[2]), int(a[3]), int(a[4]), *a[5:13])
        elif c == "verify": r = verify(*a)
        elif c == "send": r = send(*a)
        elif c == "run": r = run(*a)
        elif c == "onchain": r = onchain(*a)
        elif c == "binding": print(json.dumps(binding(), indent=1)); r = 0
        elif c == "checkbinding": r = checkbinding(*a)
        elif c == "compare": r = compare(*a)
        elif c == "receipts": r = receipts(*a)
        else: r = 1
    except Exception as e:
        print("GUARD CHECK ERROR (fail closed): %r" % (e,)); r = 1
    sys.exit(r)
