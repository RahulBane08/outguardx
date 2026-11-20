"""Data for the trained-predictor benchmark (18 Nov 2026). LOCAL ONLY.

1. Simulated corpus: careers of hive v3 (house map, DEFAULT rules, NO decay between runs as the
   deployed web3.py 'hive3-nodecay') played by 10 player types with
   per-career random parameters. Bot cores reuse balance_hive3.py (imported, never modified).
2. Real/agent logs (read-only) -> the same raw-record format. Old ref-v2/v3 logs use the same room
   ids (maps.HOUSE == ref.MAP renamed, checked), their own legal_mask, and approximate guard bodies
   (G2 = chaser, G3 = pat, G1 = Quell's previous placed room).
3. featurize(career): ONE online pass per career in time order -> on-chain features (M2), personal
   notebooks (M3 extra), guard counters' predictions (M0) and a backoff n-gram (M1). Every online
   quantity uses only moves BEFORE the decision.

usage: python -I data.py OUTDIR [careers_per_type=300]
"""
import os, sys, json, random, pickle
from collections import defaultdict
import numpy as np

SIM = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, SIM)
import ref, hive, hive3, maps                      # noqa: E402
import balance_hive3 as bh3                         # noqa: E402
from ref import A, R, S, H, ACTIVE                  # noqa: E402

M = maps.HOUSE
P = hive3.DEFAULT
X = bh3.make('v3 house')
NROOM = 10
TYPES = ('random', 'habitual', 'safe', 'as_feint', 'aware', 'noisy_habit', 'rusher', 'timer',
         'table', 'mixture')
BASE = TYPES[:-1]
DECAY_BETWEEN_RUNS = False    # deployed game = web3.py 'hive3-nodecay': guards never forget between runs


# ---------------------------------------------------------------- player policies
def legal(v): return [m for m in range(4) if (v['mask'] >> m) & 1]


def phase_dist_to(exits):
    d = {(e, 0): 0 for e in exits}
    for r in range(M.N):
        if (r, 0) not in d:
            d[r, 0] = d[r, 1] = 99
    for _ in range(3 * M.N):
        for r in M.moves:
            for o in (0, 1):
                for m in range(4):
                    x = hive3.dest3(M, r, m, o, P)
                    if x is None:
                        continue
                    no = int(r in M.stairs and m == A and not o and x == r)
                    d[r, o] = min(d[r, o], 1 + d[x, no])
    return d


PD_EXIT = {e: phase_dist_to((e,)) for e in M.exits}


def route(st, v, pd, perm):
    return min(legal(v), key=lambda m: (pd[X.nxt(st, m)], perm.index(m)))


def dodge_thr(st, v, plan, mv, thr, perm):
    if bh3.risk(X, st, plan, X.dest(st, mv)) >= thr:
        mv = min(legal(v), key=lambda m: (bh3.risk(X, st, plan, X.dest(st, m)), X.PD[X.nxt(st, m)],
                                           perm.index(m)))
    return mv


def new_params(ptype, rng):
    perm = list(range(4)); rng.shuffle(perm)
    p = dict(type=ptype, eps=rng.uniform(0.0, 0.15), perm=perm, exit=rng.choice(M.exits),
             thr=rng.uniform(0.3, 0.7))
    if ptype == 'noisy_habit':
        alphabet = [A] * 4 + [S] * 3 + [R] * 2 + [H] * 2
        p['pats'] = [[rng.choice(alphabet) for _ in range(rng.randint(2, 4))]
                     for _ in range(rng.randint(2, 3))]
        p['eps'] = rng.uniform(0.1, 0.3); p['p_exit'] = rng.uniform(0.3, 0.9)
    if ptype == 'rusher':
        p['eps'] = rng.uniform(0.0, 0.08)
    if ptype == 'timer':
        p['patience'] = rng.randint(1, 4)
    if ptype == 'table':
        p['table'] = {}
        p['eps'] = rng.uniform(0.05, 0.25)
    if ptype == 'mixture':
        k = rng.randint(2, 3)
        p['subs'] = [new_params(t, rng) for t in rng.sample(BASE, k)]
        w = [rng.random() for _ in range(k)]; p['w'] = [x / sum(w) for x in w]
        p['per'] = rng.choice(('run', 'move'))
    return p


def act(p, st, lk, nb, mem, pmem, rng):
    """One move for player params p. lk = X.look(st, nb) (public). mem resets on catch (as bh3)."""
    v, conf, top, plan = lk
    L = legal(v)
    t = p['type']
    if t == 'mixture':
        if p['per'] == 'move' or 'cur' not in pmem:
            pmem['cur'] = rng.choices(range(len(p['subs'])), p['w'])[0]
        sub = p['subs'][pmem['cur']]
        return act(sub, st, lk, nb, mem, pmem.setdefault(('sub', pmem['cur']), {}), rng)
    if t != 'random' and rng.random() < p['eps']:
        return rng.choice(L)
    if t == 'random':
        return rng.choice(L)
    if t == 'habitual':
        return route(st, v, X.PD, p['perm'])
    if t == 'safe':
        return dodge_thr(st, v, plan, route(st, v, X.PD, p['perm']), p['thr'], p['perm'])
    if t == 'as_feint':
        return bh3.b_feint(X, st, lk, nb, mem, rng)
    if t == 'aware':
        return bh3.b_aware(X, st, lk, nb, mem, rng)
    if t == 'rusher':
        return route(st, v, PD_EXIT[p['exit']], p['perm'])
    if t == 'timer':
        mv = route(st, v, PD_EXIT[p['exit']], p['perm'])
        d = X.dest(st, mv)
        g1 = st['pos'][0]
        if d in M.REACH[g1] and pmem.get('waited', 0) < p['patience']:
            pmem['waited'] = pmem.get('waited', 0) + 1
            return H if H in L else dodge_thr(st, v, plan, mv, 0.0, p['perm'])
        pmem['waited'] = 0
        return mv
    if t == 'table':
        key = (st['room'], st['opening'])
        if key not in p['table']:
            p['table'][key] = (route(st, v, X.PD, p['perm']) if rng.random() < 0.6 else rng.choice(L))
        return p['table'][key]
    if t == 'noisy_habit':
        if st['room'] in M.stairs and rng.random() < p['p_exit']:
            return A
        if 'pat' not in pmem:
            pmem['pat'], pmem['i'] = rng.randrange(len(p['pats'])), 0
        pat = p['pats'][pmem['pat']]
        nm = pat[pmem['i'] % len(pat)]
        pmem['i'] += 1
        if pmem['i'] % len(pat) == 0 and rng.random() < 0.3:
            pmem['pat'] = rng.randrange(len(p['pats']))
        return nm if nm in L else route(st, v, X.PD, p['perm'])
    raise ValueError(t)


def raw_rec(st, mask, move, run, moves_run):
    return dict(run=run, turn=st['turn'], room=st['room'], opening=st['opening'], catches=st['catches'],
                alert=st['alert'], pos=tuple(st['pos']), stun=tuple(st['stun']), hist=st['hist'],
                last=tuple(moves_run[-4:]), mask=mask, label=move,
                w1=st.get('w1'), w3=st.get('w3'), last6=tuple(moves_run[-6:]))


def sim_career(ptype, cid, seed, pol=None, nruns=None):
    """-> career dict {id, type, source, decay, recs}. Deterministic in seed."""
    np_, act_ = (new_params, act) if pol is None else (pol.new_params, pol.act)    # pol: optional policy module (data_r2)
    rng = random.Random(seed)
    p = np_(ptype, rng)
    nb = X.new_nb(); recs = []
    n_runs = rng.randint(3, 6)
    if nruns is not None:
        n_runs = nruns
    for run in range(n_runs):
        if run and DECAY_BETWEEN_RUNS:
            nb = X.decay(nb)
        grng = random.Random(seed * 1000 + run)
        st = X.new_run(); mem = {'k': 0}; pmem = {}; moves_run = []
        if p['type'] == 'mixture' and p['per'] == 'run':
            pmem['cur'] = rng.choices(range(len(p['subs'])), p['w'])[0]
        while st['status'] == ACTIVE:
            lk = X.look(st, nb)
            mv = act_(p, st, lk, nb, mem, pmem, rng)
            recs.append(raw_rec(st, lk[0]['mask'], mv, run, moves_run))
            moves_run.append(mv)
            st, nb, ev = X.resolve(st, nb, mv, grng.getrandbits(256))
            if ev['caught']:
                mem = {'k': 0}
            else:
                mem['k'] += 1
    return dict(id=cid, type=ptype, source='sim', decay=DECAY_BETWEEN_RUNS, recs=recs, nb_end=nb)


def _sim_job(args):
    return [sim_career(t, cid, seed) for t, cid, seed in args]


def sim_corpus(per_type, seed=20261118, procs=8):
    jobs = [(t, f'{t}#{i}', seed + 7919 * k + i) for k, t in enumerate(TYPES) for i in range(per_type)]
    chunks = [jobs[i::procs] for i in range(procs)]
    from multiprocessing import Pool
    with Pool(procs) as pool:
        parts = pool.map(_sim_job, chunks)
    out = {c['id']: c for part in parts for c in part}
    return [out[j[1]] for j in jobs]


def split_careers(careers, seed=7, frac=(0.7, 0.1, 0.2)):
    """Split by CAREER (no decision of one career in two splits), stratified by player type."""
    rng = random.Random(seed); out = {'train': [], 'val': [], 'test': []}
    by = defaultdict(list)
    for c in careers:
        by[c['type']].append(c)
    for t in sorted(by):
        cs = by[t][:]; rng.shuffle(cs)
        a = int(frac[0] * len(cs)); b = a + int(frac[1] * len(cs))
        out['train'] += cs[:a]; out['val'] += cs[a:b]; out['test'] += cs[b:]
    return out


# ---------------------------------------------------------------- real / agent logs
OLD_ID = {n: i for i, n in enumerate(ref.ROOM_NAMES)}
NEW_ID = {n: i for i, n in enumerate(M.room_names)}


def load_log(path, source):
    """jsonl -> careers. A new career starts at each run_start with run == 1 (per player)."""
    rows = [json.loads(l) for l in open(path) if l.strip()]
    careers, cur = [], {}
    for r in rows:
        pl = r.get('player')
        if r['kind'] == 'run_start':
            if r['run'] == 1 or pl not in cur:
                c = dict(id=f'{source}:{pl}#{len(careers)}', type=source, source=source,
                         decay=r.get('model') != 'hive3-nodecay', recs=[], g1=M.g1_cycle[0])
                careers.append(c); cur[pl] = c
            c = cur[pl]; c['g1'] = M.g1_cycle[0]; c['moves_run'] = []; c['run'] = r['run']
            continue
        if r['kind'] != 'turn':
            continue
        c = cur[pl]; b = r['before']; mv = r['move_id']
        if 'pos' in b:                                                  # hive3 log
            st = dict(b); mask = r['view']['mask']
        else:                                                           # old ref v2/v3 log
            mask = r['legal_mask']
            st = dict(turn=b['turn'], room=b['room'], opening=0, catches=b['catches'], alert=b['alert'],
                      pos=(c['g1'], b['chaser'], b['pat']), stun=(False, False, False), hist=b['hist'])
            q = r['events']['guards'].get('Quell')
            if q:
                c['g1'] = OLD_ID[q['room']]
        rec = raw_rec(st, mask, mv, c['run'], c['moves_run'])
        if 'notebooks_before' in r:
            rec['nb_logged'] = tuple(int(x, 16) for x in r['notebooks_before'])
        c['recs'].append(rec); c['moves_run'].append(mv)
    return [c for c in careers if c['recs']]


def real_corpus():
    sp = os.environ.get('AGENTPLAY', os.path.join(SIM, 'data', 'agentplay'))
    out = load_log(os.path.join(SIM, 'playtest3_log.jsonl'), 'human_hive3')
    out += load_log(os.path.join(SIM, 'playtest_log.jsonl'), 'human_old')
    for d in sorted(os.listdir(sp)):
        f = os.path.join(sp, d, 'agent_log.jsonl')
        if os.path.isfile(f):
            out += load_log(f, 'agent_' + ('v3' if d.startswith('v3') else 'v2'))
    return out


# ---------------------------------------------------------------- features
def therm(c): return (c >= 1, c >= 2, c >= 3)


def ctr_vec(nb_g, ctx): return [ref.ctr(nb_g, ctx, m) for m in range(4)]


def smooth(c, mask, a=0.5):
    p = np.array([(c[m] + a) if (mask >> m) & 1 else 0.0 for m in range(4)])
    return p / p.sum()


def m1_probs(counts, last, room, mask, a=0.5):
    """Backoff n-gram: last 3 -> 2 -> 1 -> room -> all; first context with >= 2 legal observations."""
    for key in (('3',) + last[-3:], ('2',) + last[-2:], ('1',) + last[-1:], ('room', room), ('all',)):
        c = counts.get(key)
        if c is not None and sum(c[m] for m in range(4) if (mask >> m) & 1) >= 2:
            return smooth(c, mask, a)
    return smooth([0, 0, 0, 0], mask, a)


FEATURE_NAMES = []


def _names():
    n = [f'room={r}' for r in range(8)]
    n += [f'last{k}={"ARSH"[m]}' for k in range(1, 5) for m in range(4)]
    n += ['opening'] + [f'turn>={t}' for t in (1, 2, 4, 6, 8, 12, 16, 20)]
    n += ['catches>=1', 'catches>=2', 'alert>=1', 'alert>=2', 'alert>=3']
    n += [f'pos{g + 1}={r}' for g in range(3) for r in range(NROOM)] + [f'stun{g + 1}' for g in range(3)]
    n += [f'legal{"ARSH"[m]}' for m in range(4)]
    for m in range(4):
        n += [f'{"ARSH"[m]}:{k}' for k in ('guard_at', 'reach', 'reach2', 'conf_target', 'progress', 'exit')]
    n += [f'G{g + 1}c{"ARSH"[m]}>={t}' for g in range(3) for m in range(4) for t in (1, 2, 3)]
    n += [f'G{g + 1}top={"ARSH"[m]}' for g in range(3) for m in range(4)] + [f'G{g + 1}conf' for g in range(3)]
    return n


FEATURE_NAMES = _names()
PERSONAL_NAMES = [f'P{k}c{"ARSH"[m]}>={t}' for k in ('3mv', 'room2mv', 'room') for m in range(4) for t in (1, 2, 3)]
LEGAL_COLS = [FEATURE_NAMES.index(f'legal{"ARSH"[m]}') for m in range(4)]


def featurize(career):
    """Online pass over one career. Returns dict of arrays (one row per decision)."""
    nb = hive3.new_nb(); pnb = [0, 0, 0]; counts = {}
    F, PF, Y, MASK, M0P, M0SURE, M1P, RUN, TURN = [], [], [], [], [], [], [], [], []
    prev_run = None; nb_ok = True
    for rec in career['recs']:
        if prev_run is not None and rec['run'] != prev_run and career['decay']:
            nb = hive3.decay_all(nb)
        prev_run = rec['run']
        if 'nb_logged' in rec and rec['nb_logged'] != nb:
            nb_ok = False
        room, o, mask, hist, last = rec['room'], rec['opening'], rec['mask'], rec['hist'], rec['last']
        st = dict(room=room, hist=hist, alert=rec['alert'], stun=rec['stun'], opening=o)
        view = hive3.briefing(M, st, nb, P)
        ctxs = [hive.CTX[g](hist, room) for g in range(3)]
        cv = [ctr_vec(nb[g], ctxs[g]) for g in range(3)]
        # M0: each guard's own prediction (ref ranking with the decision's legal mask), smoothed probs
        m0p, m0s = [], []
        for g in range(3):
            top, _, conf = ref.predict(nb[g], ctxs[g], mask)
            p = smooth(cv[g], mask)
            assert p.argmax() == top, 'smoothed counts must rank exactly like the guard'
            m0p.append(p); m0s.append(bool(view['confident'][g]))
        # M1
        m1 = m1_probs(counts, last, room, mask)
        # M2 features
        f = [room == r for r in range(8)]
        for k in range(1, 5):
            mv = last[-k] if len(last) >= k else None
            f += [mv == m for m in range(4)]
        f += [o] + [rec['turn'] >= t for t in (1, 2, 4, 6, 8, 12, 16, 20)]
        f += [rec['catches'] >= 1, rec['catches'] >= 2, rec['alert'] >= 1, rec['alert'] >= 2, rec['alert'] >= 3]
        f += [rec['pos'][g] == r for g in range(3) for r in range(NROOM)] + list(rec['stun'])
        f += [(mask >> m) & 1 for m in range(4)]
        pd0 = X.PD[room, o]
        for m in range(4):
            d = hive3.dest3(M, room, m, o, P)
            if d is None and (mask >> m) & 1:
                d = room                                        # old-rule Hide on the stairs
            if d is None:
                f += [0] * 6; continue
            nreach = sum(d in M.REACH[rec['pos'][g]] for g in range(3))
            nx = (d, int(room in M.stairs and m == A and not o and d == room))
            f += [any(rec['pos'][g] == d for g in range(3)), nreach >= 1, nreach >= 2,
                  any(view['confident'][g] and view['T'][g] == d for g in range(3)),
                  X.PD.get(nx, 99) < pd0, d in M.exits]
        f += [x for g in range(3) for m in range(4) for x in therm(cv[g][m])]
        f += [view['top'][g] == m for g in range(3) for m in range(4)] + list(view['confident'])
        # M3 personal notebooks: last 3 moves (H-padded, 6 bits), room x last 2, room
        l3 = ((H,) * 3 + last)[-3:]
        pctx = ((l3[0] << 4) | (l3[1] << 2) | l3[2], room * 16 + hist, room)
        pf = [x for k in range(3) for m in range(4) for x in therm(ref.ctr(pnb[k], pctx[k], m))]
        F.append(f); PF.append(pf); Y.append(rec['label']); MASK.append(mask)
        M0P.append(m0p); M0SURE.append(m0s); M1P.append(m1); RUN.append(rec['run']); TURN.append(rec['turn'])
        # ---- online updates AFTER the decision
        mv = rec['label']
        nb = hive3.learn_all(nb, hist, room, mv)
        pnb = [ref.learn(pnb[k], pctx[k], mv) for k in range(3)]
        for key in (('3',) + last[-3:], ('2',) + last[-2:], ('1',) + last[-1:], ('room', room), ('all',)):
            counts.setdefault(key, [0, 0, 0, 0])[mv] += 1
    if 'nb_end' in career and career['nb_end'] != nb:
        nb_ok = False
    return dict(F=np.array(F, np.uint8), PF=np.array(PF, np.uint8), y=np.array(Y, np.int64),
                mask=np.array(MASK, np.int64), m0p=np.array(M0P), m0sure=np.array(M0SURE),
                m1p=np.array(M1P), run=np.array(RUN), turn=np.array(TURN), nb_ok=nb_ok)


def stack(careers):
    """Featurize and concatenate; adds career index arrays."""
    parts = [featurize(c) for c in careers]
    out = {k: np.concatenate([p[k] for p in parts]) for k in parts[0] if k != 'nb_ok'}
    out['career'] = np.concatenate([np.full(len(p['y']), i) for i, p in enumerate(parts)])
    out['ctype'] = np.array([c['type'] for c, p in zip(careers, parts) for _ in range(len(p['y']))])
    out['cid'] = np.array([c['id'] for c, p in zip(careers, parts) for _ in range(len(p['y']))])
    out['nb_ok'] = np.array([p['nb_ok'] for p in parts])
    return out


def build(outdir, per_type=300):
    os.makedirs(outdir, exist_ok=True)
    careers = sim_corpus(per_type)
    sp = split_careers(careers)
    real = real_corpus()
    data = {k: stack(v) for k, v in sp.items()}
    data['real'] = stack(real)
    with open(os.path.join(outdir, 'data.pkl'), 'wb') as fh:
        pickle.dump(dict(data=data, split_ids={k: [c['id'] for c in v] for k, v in sp.items()},
                         feature_names=FEATURE_NAMES, personal_names=PERSONAL_NAMES), fh)
    return data


if __name__ == '__main__':
    import time
    t0 = time.time()
    d = build(sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 300)
    for k, v in d.items():
        print(k, 'decisions', len(v['y']), 'careers', len(v['nb_ok']), 'nb replay ok', bool(v['nb_ok'].all()))
    print(f'{time.time() - t0:.0f}s')
