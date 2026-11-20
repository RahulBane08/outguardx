"""H7 (notebooks across modes) + H6(h) (forfeit) experiment runner.  Frozen spec; nothing here touches test/long manifests.
usage (from sim/): uv run --no-project --with numpy --with pycryptodome python3 -I eval_modes.py [--settings a,b] [--smoke N]
                   [--reps 5] [--procs P] [--out DIR] | --report DIR

Careers: 60 each of data.BASE (9 types, seed data_r2.career_seed(cid, corpus_seed=20261122)) + 'mode_feinter'
(seed 20261122 + 7919*len(TYPES_R2) + i).  cid = f'{type}#{i}', i in 0..59.  Seed 20261121 is never used (asserted).
Mode orders: the 6 permutations of (easy, medium, hard); career i uses order i // 10 (10 careers per type per order).
12 runs INTERLEAVED: run r plays order[r % 3], so every mode gets exactly 4 runs and the order only decides who goes first.
Replicate r uses goff = r * 1_000_000_007 (eval_r2.REP_STEP).  Brains: FULL = ChipsP4(chipset('C3', 2)),
JOINT = ChipsP4(chipset('C0', 3)).  Per career per setting: mean escape (12 runs, mean over reps), per-mode escape
(4 runs x reps), forfeit count (summed over reps).  A_FULL_shared_on also returns mode-mismatch stats.
"""
import os, sys, json, time, argparse, itertools
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import eval_r2 as R
import eval_p4 as E
import brain_p4 as BP
import data as D
import data_r2 as D2
import bots_modes as B

CORPUS = 20261122
FORBIDDEN = 20261121
NRUNS = 12
PER_TYPE = 60
MODES3 = ('easy', 'medium', 'hard')
ORDERS = list(itertools.permutations(MODES3))
TYPES10 = tuple(D.BASE) + ('mode_feinter',)

# name -> (brain, kind, nbmode, forget, forfeit, ctype override)
SETTINGS = {
    'A_FULL_shared_on':   ('FULL', 'casual', 'shared', 'on', False, None),
    'A_FULL_mode_on':     ('FULL', 'casual', 'mode', 'on', False, None),
    'A_FULL_shared_off':  ('FULL', 'casual', 'shared', 'off', False, None),
    'A_FULL_shared_fast': ('FULL', 'casual', 'shared', 'fast', False, None),
    'A_FULL_mode_fast':   ('FULL', 'casual', 'mode', 'fast', False, None),
    'A_FULL_mode_fastown': ('FULL', 'casual', 'mode', 'fastown', False, None),
    'A_FULL_fast_pfast':  ('FULL', 'casual', 'shared', 'fast', False, None, 'fast'),
    'A_FULL_fast_poff':   ('FULL', 'casual', 'shared', 'fast', False, None, 'off'),
    'J_shared_on':        ('JOINT', 'casual', 'shared', 'on', False, None),
    'J_mode_on':          ('JOINT', 'casual', 'mode', 'on', False, None),
    'S_shared_on':        ('FULL', 'scripter', 'shared', 'on', False, None),
    'S_mode_on':          ('FULL', 'scripter', 'mode', 'on', False, None),
    'F_forfeit':          ('FULL', 'casual', 'shared', 'on', True, None),
    'X_strong_shared_on': ('FULL', 'casual', 'shared', 'on', False, 'strong'),
    'X_strong_mode_on':   ('FULL', 'casual', 'mode', 'on', False, 'strong'),
}
STATS_SETTING = 'A_FULL_shared_on'
_BRAINS = {}


def career_seed(ctype, i):
    if ctype == 'mode_feinter':
        s = CORPUS + 7919 * len(D2.TYPES_R2) + i
    else:
        s = D2.career_seed(f'{ctype}#{i}', corpus_seed=CORPUS)
    assert s != FORBIDDEN
    return s


def mode_list(i):
    o = ORDERS[i // 10]
    return [o[r % 3] for r in range(NRUNS)]


def all_careers():
    return [(f'{t}#{i}', t, i) for t in TYPES10 for i in range(PER_TYPE)]


def smoke_careers(n):
    per = {t: 0 for t in TYPES10}; out = []
    for k in range(n):
        t = TYPES10[k % len(TYPES10)]; j = per[t]; per[t] += 1
        i = (j * 10 + j // 6) % PER_TYPE
        out.append((f'{t}#{i}', t, i))
    return out


def _init():
    _BRAINS['FULL'] = lambda: BP.ChipsP4(R.chipset('C3', 2))
    _BRAINS['JOINT'] = lambda: BP.ChipsP4(R.chipset('C0', 3))


def run_career(args):
    name, cid, ctype, i, reps = args
    bname, kind, nbmode, forget, forfeit, over, *rest = SETTINGS[name]
    pforget = rest[0] if rest else 'on'
    if not _BRAINS:
        _init()
    seed = career_seed(ctype, i); ml = mode_list(i)
    ct = over or ctype
    tot = 0.0; pm = {m: 0.0 for m in MODES3}; forf = 0
    stats = {} if name == STATS_SETTING else None
    for r in range(reps):
        e, n, f, per = B.play_career_mode(cid, ct, _BRAINS[bname](), ml, kind, D2, seed=seed, nruns=NRUNS,
                                          goff=r * R.REP_STEP, forfeit=forfeit, nbmode=nbmode, forget=forget, pforget=pforget,
                                          stats=stats, detail=True)
        tot += e / n; forf += f
        for m in MODES3:
            xs = [b for mm, b in per if mm == m]
            pm[m] += sum(xs) / len(xs)
    out = dict(cid=cid, mean=tot / reps, forf=forf, **{m: pm[m] / reps for m in MODES3})
    if stats is not None:
        out['stats'] = [[list(k), v] for k, v in stats.items()]
    return out


def run(settings, careers, reps, procs, out=None):
    from multiprocessing import Pool
    res = {}
    with Pool(procs, initializer=_init) as pool:
        for name in settings:
            t0 = time.time()
            rows = pool.map(run_career, [(name, c, t, i, reps) for c, t, i in careers], chunksize=1)
            dt = time.time() - t0
            res[name] = dict(cid=[r['cid'] for r in rows], types=[c[1] for c in careers],
                             **{k: [r[k] for r in rows] for k in ('mean', 'forf') + MODES3})
            if name == STATS_SETTING:
                agg = {}
                for r in rows:
                    for k, v in r['stats']:
                        a = agg.setdefault(tuple(k), [0, 0]); a[0] += v[0]; a[1] += v[1]
                res[name]['stats'] = [[list(k), v] for k, v in agg.items()]
            print(f'  {name}: {dt:.1f}s for {len(careers)} careers x {reps} reps ({1000 * dt / len(careers) / reps:.0f} ms/career-rep, procs={procs}); '
                  f'mean esc {100 * np.mean(res[name]["mean"]):.2f}%', flush=True)
            res[name]['secs'] = dt
            if out:
                os.makedirs(out, exist_ok=True)
                json.dump(dict(reps=reps, n_careers=len(careers), results=res), open(os.path.join(out, 'results.json'), 'w'))
    return res


# ------------------------------------------------------------------ report
def _ci(d):
    m, lo, hi = E.boot(np.asarray(d), 95)
    return f'{100 * m:+6.2f}pp [{100 * lo:+6.2f},{100 * hi:+6.2f}]', m, lo, hi


def _rule(m, hi, yes, no):
    return yes if (m <= -0.005 and hi < 0) else no


def report(res):
    L = []; pr = lambda s='': (print(s, flush=True), L.append(s))
    cols = ('mean',) + MODES3
    pr('mean escape % (95% cluster bootstrap CI over careers)')
    pr(f'{"setting":20s} ' + ' '.join(f'{c:>24s}' for c in ('all',) + MODES3))
    for n, r in res.items():
        cells = []
        for c in cols:
            m, lo, hi = E.boot(np.array(r[c]), 95)
            cells.append(f'{100 * m:6.2f} [{100 * lo:5.2f},{100 * hi:5.2f}]')
        pr(f'{n:20s} ' + ' '.join(f'{x:>24s}' for x in cells) + f'   forfeits {sum(r["forf"])}')

    def diff(a, b, label, rule=None):
        if a not in res or b not in res:
            return
        pr(f'{label}: {a} - {b}')
        for c in cols:
            s, m, lo, hi = _ci(np.array(res[a][c]) - np.array(res[b][c]))
            extra = ''
            if c == 'mean' and rule:
                extra = '   -> ' + _rule(m, hi, rule[0], rule[1])
            pr(f'   {"all" if c == "mean" else c:7s} {s}{extra}')
    pr(); diff('A_FULL_mode_on', 'A_FULL_shared_on', 'H7 DECISION', ('N-mode', 'N-shared'))
    pr(); diff('A_FULL_shared_off', 'A_FULL_shared_on', 'forget off', ('change', 'keep ON'))
    pr(); diff('A_FULL_shared_fast', 'A_FULL_shared_on', 'forget fast', ('change', 'keep ON'))
    pr(); diff('J_shared_on', 'A_FULL_shared_on', 'JOINT vs FULL shared'); diff('J_mode_on', 'A_FULL_mode_on', 'JOINT vs FULL mode')
    pr(); diff('F_forfeit', 'A_FULL_shared_on', 'H6(h) forfeit')
    if 'A_FULL_shared_on' in res and 'A_FULL_mode_on' in res:
        pr(); pr('per type: A_FULL_mode_on - A_FULL_shared_on (all modes)')
        a, b = res['A_FULL_mode_on'], res['A_FULL_shared_on']; ty = np.array(b['types'])
        for t in dict.fromkeys(ty):
            k = ty == t
            pr(f'   {t:13s} {_ci(np.array(a["mean"])[k] - np.array(b["mean"])[k])[0]}')
    if 'stats' in res.get(STATS_SETTING, {}):
        pr(); pr('mode-mismatch: top-1 guard prediction accuracy by run mode x (g,ctx) last trained in')
        st = {tuple(k): v for k, v in res[STATS_SETTING]['stats']}
        pr(f'{"run mode":9s} ' + ' '.join(f'{c:>22s}' for c in ('same', 'other', 'never')))
        for m in MODES3:
            cells = []
            for c in ('same', 'other', 'never'):
                h, t = st.get((m, c), [0, 0])
                cells.append(f'{100 * h / t:5.1f}% (n={t})' if t else '-')
            pr(f'{m:9s} ' + ' '.join(f'{x:>22s}' for x in cells))
    return L


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--settings', default=','.join(SETTINGS)); ap.add_argument('--smoke', type=int)
    ap.add_argument('--reps', type=int, default=R.REPS); ap.add_argument('--procs', type=int, default=max(1, (os.cpu_count() or 2) - 1))
    ap.add_argument('--out'); ap.add_argument('--report')
    a = ap.parse_args()
    if a.report:
        report(json.load(open(os.path.join(a.report, 'results.json')))['results']); return
    names = a.settings.split(',')
    assert all(n in SETTINGS for n in names), names
    careers = smoke_careers(a.smoke) if a.smoke else all_careers()
    print(f'{len(careers)} careers, {a.reps} reps, {len(names)} settings, procs={a.procs}', flush=True)
    t0 = time.time()
    res = run(names, careers, a.reps, a.procs, a.out)
    report(res); print(f'total {time.time() - t0:.0f}s', flush=True)


if __name__ == '__main__':
    main()
