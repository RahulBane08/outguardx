"""P4 W1: per-role, multi-history-depth datasets for the 3 guard chips (G1 ambusher, G2 chaser, G3 patrol).
Reuses data.py (never copies it). Deterministic and seeded. LOCAL ONLY.

usage: python -I data_p4.py [per_type=300]   -> data_p4/data_d{k}.pkl + data_p4/manifest.json
"""
import os, sys, json, random, pickle, hashlib, time
from collections import defaultdict
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import data                                                  # noqa: E402
from data import M, P, NROOM, H, A, TYPES, BASE             # noqa: E402
import ref, hive3                                            # noqa: E402

DEPTHS = (2, 3, 4, 6)
CORPUS_SEED = 20261118
SPLIT_SEED = 7
TEST_FAM = ('as_feint', 'table')
VAL_FAM = ('timer',)
OUTDIR = os.path.join(HERE, 'data_p4')
LAST_BLOCK = slice(8, 24)                                    # last1..last4 one-hots inside F


# ---------------------------------------------------------------- families and split
def subtypes(cid, corpus_seed=CORPUS_SEED):
    """Sub-types of a mixture career, re-derived from its seed exactly as sim_corpus/sim_career do."""
    t, i = cid.rsplit('#', 1)
    seed = corpus_seed + 7919 * TYPES.index(t) + int(i)
    return tuple(s['type'] for s in data.new_params(t, random.Random(seed))['subs'])


def family_of(c, corpus_seed=CORPUS_SEED):
    """-> (family label, forced split or None). Mixtures are decided by their sub-types."""
    t = c['type']
    if t != 'mixture':
        return t, ('test' if t in TEST_FAM else 'val' if t in VAL_FAM else None)
    subs = subtypes(c['id'], corpus_seed)
    if any(s in TEST_FAM for s in subs):
        return 'mixture_heldT', 'test'
    if any(s in VAL_FAM for s in subs):
        return 'mixture_heldV', 'val'
    return 'mixture', None


def split_p4(careers, seed=SPLIT_SEED, frac=(0.7, 0.1, 0.2), corpus_seed=CORPUS_SEED):
    """-> {split: [careers]}, {cid: family}. Held-out families are forced; the rest split 70/10/20 by
    career, stratified by type, seeded."""
    rng = random.Random(seed); out = {'train': [], 'val': [], 'test': []}; fam = {}; by = defaultdict(list)
    for c in careers:
        f, forced = family_of(c, corpus_seed); fam[c['id']] = f
        if forced:
            out[forced].append(c)
        else:
            by[c['type']].append(c)
    for t in sorted(by):
        cs = by[t][:]; rng.shuffle(cs)
        a = int(frac[0] * len(cs)); b = a + int(frac[1] * len(cs))
        out['train'] += cs[:a]; out['val'] += cs[a:b]; out['test'] += cs[b:]
    return out, fam


# ---------------------------------------------------------------- role bits (W3 calls this from live state)
def _dest(M, P, room, m, opening, mask):
    d = hive3.dest3(M, room, m, opening, P)
    if d is None and (mask >> m) & 1:
        d = room                                             # old-rule Hide on the stairs
    return d


def role_bits(M, P, g, room, opening, mask, pos, w1, w3):
    """12 bits (per move: own_at, own_r1, own_r2 for guard g) + one-hot of the guard's next waypoint
    (g=0: g1_cycle[w1]; g=2: g3_patrol[w3]; g=1: none)."""
    out = []; p = pos[g]
    for m in range(4):
        d = _dest(M, P, room, m, opening, mask)
        if d is None:
            out += [0, 0, 0]; continue
        out += [int(p == d), int(d in M.REACH[p]), int(M.DIST[p].get(d, 99) <= 2)]
    if g == 0:
        out += [int(M.g1_cycle[w1] == r) for r in range(NROOM)]
    elif g == 2:
        out += [int(M.g3_patrol[w3] == r) for r in range(NROOM)]
    return out


def role_names(g):
    n = [f'G{g + 1}{"ARSH"[m]}:{k}' for m in range(4) for k in ('own_at', 'own_r1', 'own_r2')]
    if g in (0, 2):
        n += [f'G{g + 1}wp={r}' for r in range(NROOM)]
    return n


def can_act_of(rec):
    d = _dest(M, P, rec['room'], rec['label'], rec['opening'], rec['mask'])
    return [int(d is not None and d in M.REACH[rec['pos'][g]]) for g in range(3)]


# ---------------------------------------------------------------- features
def last_onehots(last6, k):
    return [(last6[-j] if len(last6) >= j else None) == m for j in range(1, k + 1) for m in range(4)]


def featurize_p4(career, depths=DEPTHS):
    """One online pass: data.featurize for the shared columns, then per-depth F_k / PF_k and role bits."""
    base = data.featurize(career)
    recs = career['recs']; n = len(recs)
    F0 = base['F']
    out = dict(y=base['y'], mask=base['mask'], m0p=base['m0p'], run=base['run'], turn=base['turn'],
               R=[np.array([role_bits(M, P, g, r['room'], r['opening'], r['mask'], r['pos'], r['w1'], r['w3'])
                            for r in recs], np.uint8) for g in range(3)],
               can_act=np.array([can_act_of(r) for r in recs], np.uint8).reshape(n, 3), F={}, PF={})
    for k in depths:
        pnb = [0, 0, 0]; pf_rows = []; lastk = []
        for r in recs:
            room, hist, l6 = r['room'], r['hist'], r['last6']
            lk = ((H,) * k + l6)[-k:]
            c0 = 0
            for mv in lk:
                c0 = (c0 << 2) | mv
            assert c0 < 4 ** k
            pctx = (c0, room * 16 + hist, room)
            pf_rows.append([x for j in range(3) for m in range(4) for x in data.therm(ref.ctr(pnb[j], pctx[j], m))])
            pnb = [ref.learn(pnb[j], pctx[j], r['label']) for j in range(3)]
            lastk.append(last_onehots(l6, k))
        lastk = np.array(lastk, np.uint8).reshape(n, 4 * k)
        out['F'][k] = np.concatenate([F0[:, :LAST_BLOCK.start], lastk, F0[:, LAST_BLOCK.stop:]], axis=1)
        out['PF'][k] = np.array(pf_rows, np.uint8).reshape(n, 36)
    return out


def _job(args):
    careers, depths = args
    return [featurize_p4(c, depths) for c in careers]


def feature_names(k):
    fn = data.FEATURE_NAMES
    last = [f'last{j}={"ARSH"[m]}' for j in range(1, k + 1) for m in range(4)]
    pn = [f'P{"%dmv" % k if i == 0 else ("room2mv" if i == 1 else "room")}c{"ARSH"[m]}>={t}'
          for i in range(3) for m in range(4) for t in (1, 2, 3)]
    return dict(F=fn[:8] + last + fn[24:], PF=pn, R=[role_names(g) for g in range(3)])


def stack_p4(careers, fam, split, depths=DEPTHS, procs=8):
    chunks = [careers[i::procs] for i in range(procs)]
    if procs > 1 and len(careers) > 8:
        from multiprocessing import Pool
        with Pool(procs) as pool:
            parts = pool.map(_job, [(ch, depths) for ch in chunks])
    else:
        parts = [_job((ch, depths)) for ch in chunks]
    byid = {}
    for ch, pt in zip(chunks, parts):
        for c, p in zip(ch, pt):
            byid[c['id']] = p
    ps = [byid[c['id']] for c in careers]; ns = [len(p['y']) for p in ps]
    cat = lambda f: np.concatenate([f(p) for p in ps])
    rep = lambda vals: np.array([v for v, n in zip(vals, ns) for _ in range(n)])
    shared = dict(y=cat(lambda p: p['y']), mask=cat(lambda p: p['mask']), m0p=cat(lambda p: p['m0p']),
                  run=cat(lambda p: p['run']), turn=cat(lambda p: p['turn']),
                  can_act=cat(lambda p: p['can_act']),
                  R0=cat(lambda p: p['R'][0]), R1=cat(lambda p: p['R'][1]), R2=cat(lambda p: p['R'][2]),
                  cid=rep([c['id'] for c in careers]), ctype=rep([c['type'] for c in careers]),
                  family=rep([fam[c['id']] for c in careers]), split=rep([split] * len(careers)))
    per = {k: dict(F=cat(lambda p: p['F'][k]), PF=cat(lambda p: p['PF'][k])) for k in depths}
    return shared, per


def build_tables(per_type=300, corpus_seed=CORPUS_SEED, split_seed=SPLIT_SEED, depths=DEPTHS, procs=8):
    """-> {k: flat table (all splits, rows ordered train, val, test)}, split summary."""
    careers = data.sim_corpus(per_type, seed=corpus_seed, procs=procs)
    sp, fam = split_p4(careers, split_seed, corpus_seed=corpus_seed)
    parts = [stack_p4(sp[s], fam, s, depths, procs) for s in ('train', 'val', 'test')]
    tables = {}
    for k in depths:
        t = {key: np.concatenate([p[0][key] for p in parts]) for key in parts[0][0]}
        for key in ('F', 'PF'):
            t[key] = np.concatenate([p[1][k][key] for p in parts])
        tables[k] = t
    return tables, sp


# ---------------------------------------------------------------- canonical hash + manifest
def table_hash(t):
    h = hashlib.sha256()
    for key in sorted(t):
        a = np.asarray(t[key])
        h.update(key.encode()); h.update(a.dtype.str.encode()); h.update(str(a.shape).encode())
        h.update('\n'.join(a.tolist()).encode() if a.dtype.kind == 'U' else np.ascontiguousarray(a).tobytes())
    return h.hexdigest()


def summarize(t, sp):
    rows = defaultdict(lambda: defaultdict(int))
    for s, ty in zip(t['split'], t['ctype']):
        rows[str(s)][str(ty)] += 1
    fam = defaultdict(lambda: defaultdict(int))
    for s, f in zip(t['split'], t['family']):
        fam[str(s)][str(f)] += 1
    car = {s: {} for s in sp}
    for s, cs in sp.items():
        for c in cs:
            car[s][c['type']] = car[s].get(c['type'], 0) + 1
    return dict(rows={s: dict(v, total=sum(v.values())) for s, v in rows.items()},
                rows_by_family={s: dict(v) for s, v in fam.items()},
                careers={s: dict(v, total=sum(v.values())) for s, v in car.items()})


def main(per_type=300):
    t0 = time.time()
    tables, sp = build_tables(per_type)
    os.makedirs(OUTDIR, exist_ok=True)
    man = dict(per_type=per_type, corpus_seed=CORPUS_SEED, split_seed=SPLIT_SEED, depths={})
    for k, t in tables.items():
        with open(os.path.join(OUTDIR, f'data_d{k}.pkl'), 'wb') as fh:
            pickle.dump(dict(table=t, feature_names=feature_names(k)), fh)
        w = dict(F=t['F'].shape[1], PF=t['PF'].shape[1], R=[t[f'R{g}'].shape[1] for g in range(3)])
        w['input_per_role'] = [w['F'] + w['PF'] + w['R'][g] for g in range(3)]
        man['depths'][str(k)] = dict(sha256=table_hash(t), widths=w, **summarize(t, sp),
                                     feature_names={a: b if a != 'F' else b for a, b in feature_names(k).items()})
    man['wall_time_s'] = round(time.time() - t0, 1)
    with open(os.path.join(OUTDIR, 'manifest.json'), 'w') as fh:
        json.dump(man, fh, indent=1)
    return man


if __name__ == '__main__':
    m = main(int(sys.argv[1]) if len(sys.argv) > 1 else 300)
    for k, d in m['depths'].items():
        print(k, d['sha256'][:16], d['widths'], d['rows']['train']['total'], d['rows']['val']['total'], d['rows']['test']['total'])
    print('wall', m['wall_time_s'])
