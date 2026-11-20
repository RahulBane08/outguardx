"""P4 round 2 selection on the VAL split (PRISON-GAME.md 16.8 R3). Never touches test.pkl / test_manifest.json / long_manifest.json.
Objective = mean over val careers of (mean over 5 game-seed replicates of escaped/runs); replicate r uses goff = r*1_000_000_007.
usage (from sim/):  uv run --no-project --with numpy python3 -I eval_r2.py stage1|stage2 [--smoke N] [--procs P] [--chipdir D] [--out D]
  stage1: seed 1, C1/C2/C3 (+C0 info) -> RW (simplest within 0.3pp of the best) -> results_r2/stage1.json
  stage2: RW and C0, seeds 1..5 -> DEPLOYED = median-objective seed -> results_r2/selection.json + selection.txt
"""
import os, sys, json, time, argparse
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import eval_p4 as E
import brain_p4 as BP
import brain_m3l as B
import data_r2 as D2

CHIPDIR = os.environ.get('EVAL_R2_CHIPDIR', os.path.join(HERE, 'train', 'results_r2'))
OUTDIR = os.environ.get('EVAL_R2_OUT', CHIPDIR)
MANIFEST = os.path.join(D2.OUTDIR, 'manifest.json')      # val ids only; the test/long manifests are never read here
REPS = 5
REP_STEP = 1_000_000_007
TOL = 0.003                                              # 0.3 pp
CANDS = ('C1', 'C2', 'C3')                               # simplest first
SEEDS = (1, 2, 3, 4, 5)
_CHIPS = None


def val_careers(limit=None):
    ids = json.load(open(MANIFEST))['splits']['val']['career_ids']
    ids = ids[:limit] if limit else ids
    return [(c, c.rsplit('#', 1)[0]) for c in ids]


def chip_paths(cand, seed, chipdir=None):
    d = chipdir or CHIPDIR
    f = lambda c, r: os.path.join(d, f'chip_{c}_{r}_s{seed}.json')
    if cand == 'C0':
        return [f('C0', 'J')] * 3
    if cand == 'C3':
        return [f('C2', 'G1'), f('C3', 'G2'), f('C2', 'G3')]
    return [f(cand, 'G1'), f(cand, 'G2'), f(cand, 'G3')]


def chipset(cand, seed, chipdir=None):
    """-> 3 chips (dicts from brain_m3l.load_chip). C0 = the joint chip in all 3 slots."""
    cache = {}
    out = []
    for p in chip_paths(cand, seed, chipdir):
        if p not in cache:
            cache[p] = B.load_chip(p)
        out.append(cache[p])
    return out


def _init(chips):
    global _CHIPS
    _CHIPS = chips


def career_value(args):
    """One career, REPS replicates, paired offsets. -> mean escape rate."""
    cid, ctype, chips = args
    chips = chips if chips is not None else _CHIPS
    tot = 0.0
    for r in range(REPS):
        e, n = E.play_career(cid, ctype, BP.ChipsP4(chips), goff=r * REP_STEP, pol=D2, seed=D2.career_seed(cid))
        tot += e / n
    return tot / REPS


def val_objective(chipset_, careers, procs=1):
    """-> per-career array (len(careers)); objective = its mean. Deterministic, order preserved."""
    if procs > 1:
        from multiprocessing import Pool
        with Pool(procs, initializer=_init, initargs=(chipset_,)) as pool:
            v = pool.map(career_value, [(c, t, None) for c, t in careers], chunksize=1)
    else:
        v = [career_value((c, t, chipset_)) for c, t in careers]
    return np.array(v)


# ---------------------------------------------------------------- selection rules (pure)
def pick_rw(obj, tol=TOL):
    """obj {cand: objective}, lowest = best. Simplest (C1<C2<C3) candidate within tol of the best."""
    best = min(obj[c] for c in CANDS)
    for c in CANDS:
        if obj[c] - best <= tol + 1e-12:
            return c


def pick_median(obj):
    """obj {seed: objective} -> seed with the median objective; ties -> lower seed."""
    med = sorted(obj.values())[len(obj) // 2]          # 3rd of 5
    return min(k for k in obj if obj[k] == med)        # tied on the median value -> lower seed


# ---------------------------------------------------------------- driver
def _eval(cand, seed, careers, procs, chipdir=None):
    t0 = time.time()
    v = val_objective(chipset(cand, seed, chipdir), careers, procs)
    dt = time.time() - t0
    print(f'  {cand} s{seed}: objective {100 * v.mean():.3f}%  ({dt:.0f}s, {dt / len(careers):.2f}s/career, procs={procs})', flush=True)
    return v, dt


def stage1(careers, procs, out):
    t0 = time.time(); arr = {}; secs = {}
    for cand in ('C1', 'C2', 'C3', 'C0'):
        v, dt = _eval(cand, 1, careers, procs); arr[cand] = v; secs[cand] = dt
    obj = {c: float(arr[c].mean()) for c in arr}
    rw = pick_rw(obj)
    print(f'stage1 RW = {rw}  objectives(%) ' + ' '.join(f'{c}={100 * obj[c]:.3f}' for c in obj), flush=True)
    per_set = sum(secs.values()) / len(secs)
    n_new = 8                                           # RW s2..5 + C0 s2..5
    print(f'stage1 wall {time.time() - t0:.0f}s; projected stage2 = {n_new} sets x {per_set:.0f}s = {n_new * per_set / 60:.1f} min '
          f'(procs={procs}, {len(careers)} careers)', flush=True)
    os.makedirs(out, exist_ok=True)
    json.dump(dict(rw=rw, objective=obj, n_careers=len(careers), career_ids=[c[0] for c in careers],
                   per_career={c: arr[c].tolist() for c in arr}, secs=secs),
              open(os.path.join(out, 'stage1.json'), 'w'))
    return rw


def stage2(careers, procs, out):
    t0 = time.time()
    s1 = json.load(open(os.path.join(out, 'stage1.json')))
    assert s1['career_ids'] == [c[0] for c in careers], 'stage1 was run on a different career set'
    rw = s1['rw']; arr = {}
    for cand in (rw, 'C0'):
        arr[cand] = {1: np.array(s1['per_career'][cand])}
        for s in SEEDS[1:]:
            arr[cand][s], _ = _eval(cand, s, careers, procs)
    obj = {c: {s: float(arr[c][s].mean()) for s in SEEDS} for c in arr}
    dep = {c: pick_median(obj[c]) for c in arr}
    d_dep = arr[rw][dep[rw]] - arr['C0'][dep['C0']]
    m, lo, hi = E.boot(d_dep, 95)
    per_seed = {}
    for s in SEEDS:
        a, l, h = E.boot(arr[rw][s] - arr['C0'][s], 95); per_seed[s] = dict(diff=a, lo=l, hi=h)
    sel = dict(rw=rw, objectives=obj, deployed_seed=dep, n_val_careers=len(careers),
               replicate_offsets=[r * REP_STEP for r in range(REPS)], stage1_objectives=s1['objective'],
               paired_diff_deployed_vs_C0=dict(diff=m, lo95=lo, hi95=hi, bootstrap='cluster over careers, B=10000, seed 0'),
               paired_diff_by_seed=per_seed)
    json.dump(sel, open(os.path.join(out, 'selection.json'), 'w'), indent=1)
    L = [f'RW = {rw}; val careers {len(careers)}; replicate offsets {sel["replicate_offsets"]}']
    for c in arr:
        L.append(f'{c}: ' + ' '.join(f'{s}={100 * obj[c][s]:.3f}%' for s in SEEDS) + f'  deployed seed {dep[c]}')
    L.append(f'{rw}(s{dep[rw]}) - C0(s{dep["C0"]}) = {100 * m:+.2f}pp  95% CI [{100 * lo:+.2f}, {100 * hi:+.2f}]')
    open(os.path.join(out, 'selection.txt'), 'w').write('\n'.join(L) + '\n')
    print('\n'.join(L), flush=True); print(f'stage2 wall {time.time() - t0:.0f}s', flush=True)


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('stage', choices=('stage1', 'stage2'))
    ap.add_argument('--smoke', type=int, default=0)
    ap.add_argument('--procs', type=int, default=2)
    ap.add_argument('--chipdir'); ap.add_argument('--out')
    a = ap.parse_args()
    if a.chipdir:
        CHIPDIR = a.chipdir
    out = a.out or (a.chipdir or OUTDIR)
    careers = val_careers(a.smoke or None)
    (stage1 if a.stage == 'stage1' else stage2)(careers, a.procs, out)
