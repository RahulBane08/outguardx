#!/usr/bin/env python3
"""S6f smoke helper (stdlib only). briefing <mode> <json> | detail <mode> <receipt-json> <arrow-rooms>"""
import json, re, sys

def flat(x):
    if isinstance(x, (list, tuple)):
        r = []
        for y in x:
            r += flat(y)
        return r
    if isinstance(x, bool):
        return [int(x)]
    if isinstance(x, str):
        s = x.strip().split(" ")[0]
        if s in ("true", "false"):
            return [int(s == "true")]
        return [int(s, 0)]
    return [int(x)]

def briefing(mode, js):
    f = [int(t == "true") if t in ("true", "false") else int(t) for t in re.findall(r"true|false|\d+", json.loads(js)[0])]
    assert len(f) == 25 + 24, "briefing field count %d" % len(f)
    shown, pm = f[9], f[8]
    top, sec, conf, T, cf = f[10:13], f[13:16], f[16:19], f[19:22], f[22:25]
    ar = [f[25 + 6 * i: 31 + 6 * i] for i in range(4)]  # present, room, n, q, num, den
    bad = []
    if pm != mode: bad.append("playMode %d != %d" % (pm, mode))
    vis = [True] * 3 if mode == 0 else ([g == shown for g in range(3)] if mode == 1 else [False] * 3)
    if mode == 0 and shown != 3: bad.append("Easy shown %d" % shown)
    if mode == 2 and shown != 3: bad.append("Hard shown %d" % shown)
    for g in range(3):
        if not vis[g]:
            if any([top[g], sec[g], conf[g], T[g], cf[g], ar[g][0]]): bad.append("hidden guard %d field not zero" % g)
        elif mode != 0 or True:
            if not ar[g][0] and mode == 0 and conf[g] != 0 and False: pass
    if mode == 2 and ar[3][0]: bad.append("Hard shows the G1b arrow")
    for a in ar:
        if a[0]:
            q, num, den = a[3], a[4], a[5]
            if den != 2 ** 32 or not (0 < num <= den) or num < (65536 - q) * 65536 or a[2] < 1: bad.append("arrow odds %s" % a)
    print(("BAD " + "; ".join(bad)) if bad else "OK " + ",".join(str(a[1]) if a[0] else "255" for a in ar) + " shown=%d" % shown)

def detail(mode, rc, rooms):
    r = json.loads(rc)
    d = [l for l in r["logs"] if l["topics"][0].lower() == "0x" + sys.argv[4].lower().replace("0x", "")]
    exp = 0 if mode == 0 else 1
    bad = []
    if len(d) != exp: bad.append("TurnDetail count %d != %d" % (len(d), exp))
    if d and mode != 0:
        p = int(d[0]["data"], 16)
        planned = [(p >> (56 + 8 * g)) & 255 for g in range(3)]
        shown = (p >> 10) & 3
        ar = [int(x) for x in rooms.split(",")]
        for g in range(3):
            if ar[g] != 255 and planned[g] != ar[g]: bad.append("arrow room g%d %d != reveal pass-1 plan %d" % (g, ar[g], planned[g]))
        if mode == 2 and shown != 3: bad.append("Hard shown in detail")
    print(("BAD " + "; ".join(bad)) if bad else "OK")

if __name__ == "__main__":
    c = sys.argv[1]
    if c == "briefing": briefing(int(sys.argv[2]), sys.argv[3])
    else: detail(int(sys.argv[2]), sys.argv[3], sys.argv[5])
