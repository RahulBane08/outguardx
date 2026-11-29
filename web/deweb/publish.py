#!/usr/bin/env python3
"""DeWEB publisher for the real-adapter page (TapeKit README section 3B / SPEC Appendix B, X Layer addresses).

Site = the container of ONE TapeOut circuit NFT held by the signer (our deploy wallet holds the 4 guard chips).
Steps: open the container once (opener.open{value: FEE}), then per file putFile (first 24,000 bytes) + appendChunk (rest),
then read every file back and check size + sha256 + bytes. Idempotent: a file already on chain with the same size and sha256 is skipped,
so a re-run after a failure resumes. Layout: web/X is published at X, client/src/X at client/src/X (web/app.js imports ../client/src/...,
which resolves to /client/src/... from the site root).

  python3 -I web/deweb/publish.py --rpc URL --chip ID --config config.json  (--from ADDR --unlocked | env PK=0x..) [--i-really-mean-mainnet] [--plan]
"""
import argparse, hashlib, json, os, subprocess, sys

PROC = "0x0f096F9669b082Df098Db16157Aeb848BD59d504"      # deploy/manifest.json processor (X Layer)
OPENER = "0x536adD8F30f03b69f6fbF29d425A816A0dC50106"    # TapeKit README: X Layer container opener
REGISTRY = "0xd6EFb7adCc9c83dC4924Ad56f6a8E4e969b9ADB6"  # TapeKit README: X Layer SiteRegistry (proxy)
CHUNK = 24_000
READ_MAX = 90_000
ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
TYPES = {".html": "text/html; charset=utf-8", ".css": "text/css; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".json": "application/json"}


def cast(*a):
    r = subprocess.run(["cast", *a], capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"STOP: cast {a[0]} failed: {r.stderr.strip()[:400]}")
    return r.stdout.strip()


def files(config):
    out = subprocess.run(["node", os.path.join(ROOT, "web/test/bundle-size.mjs"), "--list"], capture_output=True, text=True, check=True).stdout.split()
    rows = []
    for rel in out:
        site = rel[len("web/"):] if rel.startswith("web/") else rel
        src = config if site == "config.json" else os.path.join(ROOT, rel)
        data = open(src, "rb").read()
        if site == "config.json":
            json.loads(data)  # must be valid JSON
        rows.append((site, TYPES[os.path.splitext(site)[1]], data))
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc", required=True)
    ap.add_argument("--chip", required=True, type=int)
    ap.add_argument("--config", required=True)
    ap.add_argument("--from", dest="frm")
    ap.add_argument("--unlocked", action="store_true")
    ap.add_argument("--i-really-mean-mainnet", dest="mainnet", action="store_true")
    ap.add_argument("--plan", action="store_true", help="print the files, chunks and status; send nothing")
    a = ap.parse_args()
    R = ["--rpc-url", a.rpc]
    loop = any(h in a.rpc for h in ("127.0.0.1", "localhost"))
    if cast("chain-id", *R) != "196":
        sys.exit("STOP: chain id is not 196 (X Layer)")
    if not loop and not a.mainnet and not a.plan:
        sys.exit("STOP: a real X Layer RPC needs --i-really-mean-mainnet")
    if a.unlocked:
        if not loop:
            sys.exit("STOP: --unlocked is for a local fork only")
        signer, auth = a.frm, ["--unlocked", "--from", a.frm]
    else:
        pk = os.environ.get("PK")
        if not pk and not a.plan:
            sys.exit("STOP: set PK (or --unlocked --from on a fork)")
        signer = cast("wallet", "address", "--private-key", pk) if pk else a.frm
        auth = ["--private-key", pk] if pk else []
    holder = cast("call", PROC, "ownerOf(uint256)(address)", str(a.chip), *R)
    if signer and holder.lower() != signer.lower():
        sys.exit(f"STOP: chip {a.chip} is held by {holder}, not the signer {signer}")
    container = cast("call", OPENER, "accountOf(address,uint256)(address)", PROC, str(a.chip), *R)
    opened = cast("call", OPENER, "isOpened(address,uint256)(bool)", PROC, str(a.chip), *R) == "true"
    fee = cast("call", OPENER, "FEE()(uint256)", *R).split()[0]
    rows = files(a.config)
    total = sum(len(d) for _, _, d in rows)
    print(f"chip {a.chip} holder {holder} container {container} opened={opened} open fee {fee} wei; {len(rows)} files {total} bytes "
          f"{sum(-(-len(d) // CHUNK) for _, _, d in rows)} chunks")

    def info(path):
        o = cast("call", REGISTRY, "fileInfo(address,string)(uint32,string,bytes32,uint40,uint256)", container, path, *R).splitlines()
        return int(o[0].split()[0]), o[2].strip(), int(o[4].split()[0])

    todo = []
    for path, ctype, data in rows:
        sha = "0x" + hashlib.sha256(data).hexdigest()
        size, onsha, n = info(path) if opened else (0, "", 0)
        same = n > 0 and size == len(data) and onsha.lower() == sha
        print(f"  {'SAME ' if same else 'SEND '} {path}  {len(data)} B  {-(-len(data) // CHUNK)} chunk(s)  {ctype}")
        if not same:
            todo.append((path, ctype, data, sha))
    if a.plan:
        return
    send = lambda *x: cast("send", *x, *R, *auth, "--json")
    if not opened:
        send(OPENER, "open(address,uint256)", PROC, str(a.chip), "--value", fee)
        if cast("call", OPENER, "isOpened(address,uint256)(bool)", PROC, str(a.chip), *R) != "true":
            sys.exit("STOP: container not opened after open()")
        print(f"opened container {container}")
    for path, ctype, data, sha in todo:
        parts = [data[i:i + CHUNK] for i in range(0, len(data), CHUNK)]
        send(REGISTRY, "putFile(address,string,string,bytes32,bytes)", container, path, ctype, sha, "0x" + parts[0].hex())
        for i, p in enumerate(parts[1:], start=1):
            send(REGISTRY, "appendChunk(address,string,uint256,bytes)", container, path, str(i), "0x" + p.hex())
        print(f"  sent {path} ({len(parts)} chunk(s))")
    # read every file back: size, declared sha256 and the actual bytes
    bad = 0
    for path, _, data in rows:
        size, onsha, n = info(path)
        got = b""
        while len(got) < size:
            h = cast("call", REGISTRY, "readRange(address,string,uint256,uint256)(bytes)", container, path, str(len(got)), str(READ_MAX), *R)
            got += bytes.fromhex(h[2:])
        ok = size == len(data) and onsha.lower() == "0x" + hashlib.sha256(data).hexdigest() and got == data
        bad += not ok
        print(f"  {'OK ' if ok else 'BAD'} {path}  size {size} chunks {n}")
    if bad:
        sys.exit(f"STOP: {bad} file(s) differ on chain")
    print(f"PUBLISHED {len(rows)} files under container {container} (chip {a.chip} on processor {PROC})")


if __name__ == "__main__":
    main()
