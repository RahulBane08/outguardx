"""P4 round 2 FINAL evaluation (PRISON-GAME.md 16.8 R4). The test split is used ONCE: `run` refuses without
results_r2/selection.json or if results_r2/FINAL_LOCK exists, and creates FINAL_LOCK before playing anything.
usage (from sim/):
  uv run --no-project --with numpy python3 -I eval_final_r2.py run [--procs P]
  uv run --no-project --with numpy python3 -I eval_final_r2.py --val-smoke N --chipdir D [--out D] [--procs P] [--seeds 1,2,3,4,5]
    smoke = identical pipeline on N VAL careers (long block = the same N val careers with nruns=12); no lock; never
    opens test.pkl / test_manifest.json / long_manifest.json.
Deployed sets (selection.json): FULL = RW at its deployed seed, JOINT = C0 at its deployed seed.
Per career d = mean over REPS=5 replicates (goff = r*REP_STEP) of escaped/runs.  Conditions:
FULL JOINT G1off G2off G3off NBoff HISToff(out-of-distribution) M0 AA (FULL with goff + AA_OFFSET).
PASS = (1) 95% CI upper of mean(FULL-JOINT) < +0.005; (2) each g: 98.33% CI of (Ggoff-FULL) lower > 0 and mean >= 0.010;
(3) 95% CI of (AA-FULL) contains 0.  Cluster bootstrap over careers, 10000 resamples, seed 0.
"""
import os, sys, json, time, argparse
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import eval_p4 as E
import eval_r2 as R2
import brain_p4 as BP
import brain_m3l as B
import data_r2 as D2

RES = os.path.join(HERE, 'train', 'results_r2')
LOCK = 'FINAL_LOCK'
AA_OFFSET = E.AA_OFFSET
REPS, REP_STEP = R2.REPS, R2.REP_STEP
NBOOT = 10000
GUARD_LEVEL = 98.33
LEVEL = 95.0
CONDS = ('FULL', 'JOINT', 'G1off', 'G2off', 'G3off', 'NBoff', 'HISToff', 'M0', 'AA')
LONG_CONDS = ('NBoff', 'HISToff', 'JOINT', 'FULL')
SEEDS = (1, 2, 3, 4, 5)
G_MIN_MEAN = 0.010
J_MAX_UPPER = 0.005


# ---------------------------------------------------------------- pure stats
def boot(d, level, B_=NBOOT, seed=0):
    """cluster bootstrap over careers (d = one value per career) -> (mean, lo, hi) percentile CI."""
    d = np.asarray(d, float)
    rng = np.random.default_rng(seed)
    idx = rng.integers(0, len(d), (B_, len(d)))
    m = d[idx].mean(1); a = (100 - level) / 2
    return float(d.mean()), float(np.percentile(m, a)), float(np.percentile(m, 100 - a))


def two_way_boot(A, Bm, B_=NBOOT, seed=0, chunk=250):
    """A (sa, n), Bm (sb, n): per-career escape rates for each training seed of RW / C0 (replicates already averaged
    inside careers).  Each resample draws seeds (with replacement, per arm) AND careers.
    -> (point mean over all seeds, lo95, hi95) of mean_c[mean_s A - mean_s B]."""
    A = np.asarray(A, float); Bm = np.asarray(Bm, float)
    sa, n = A.shape; sb = Bm.shape[0]
    rng = np.random.default_rng(seed); out = []
    for k0 in range(0, B_, chunk):
        k = min(chunk, B_ - k0)
        ia = rng.integers(0, sa, (k, sa)); ib = rng.integers(0, sb, (k, sb)); ic = rng.integers(0, n, (k, n))
        ma = A[ia][:, :, :].mean(1)              # (k, n): seed-averaged career values for each resample
        mb = Bm[ib].mean(1)
        out.append(np.take_along_axis(ma - mb, ic, 1).mean(1))
    m = np.concatenate(out)
    return float((A.mean(0) - Bm.mean(0)).mean()), float(np.percentile(m, 2.5)), float(np.percentile(m, 97.5))


def gates(d_fj, d_g, d_aa, B_=NBOOT):
    """d_fj = FULL-JOINT per career; d_g = [G1off-FULL, G2off-FULL, G3off-FULL]; d_aa = AA-FULL.
    -> dict(g1, g2=[...3], g3, overall) each with numbers and pass flag."""
    m, lo, hi = boot(d_fj, LEVEL, B_)
    r1 = dict(mean=m, lo=lo, hi=hi, level=LEVEL, ok=bool(hi < J_MAX_UPPER))
    r2 = []
    for d in d_g:
        m, lo, hi = boot(d, GUARD_LEVEL, B_)
        r2.append(dict(mean=m, lo=lo, hi=hi, level=GUARD_LEVEL, ok=bool(lo > 0 and m >= G_MIN_MEAN)))
    m, lo, hi = boot(d_aa, LEVEL, B_)
    r3 = dict(mean=m, lo=lo, hi=hi, level=LEVEL, ok=bool(lo <= 0 <= hi))
    return dict(g1=r1, g2=r2, g3=r3, overall=bool(r1['ok'] and all(x['ok'] for x in r2) and r3['ok']))


# ---------------------------------------------------------------- playing
def cond_goff(cond, r):
    """game-seed offset of replicate r under a condition (AA = FULL with a disjoint game-seed block)."""
    return r * REP_STEP + (AA_OFFSET if cond == 'AA' else 0)


def make_brain(cond, sets):
    full = sets['FULL']
    if cond in ('FULL', 'AA'):
        return BP.ChipsP4(full)
    if cond in ('G1off', 'G2off', 'G3off'):
        return BP.ChipsP4(full, off={int(cond[1]) - 1})
    if cond == 'NBoff':
        return BP.ChipsP4(full, memory=False)
    if cond == 'HISToff':
        return BP.ChipsP4(full, hist=False)
    if cond == 'JOINT':
        return BP.ChipsP4(sets['JOINT'])
    if cond == 'M0':
        return E.hive6.M0
    if cond.startswith('RW_s') or cond.startswith('C0_s'):
        return BP.ChipsP4(sets[cond])
    raise ValueError(cond)


_SETS = None


def _init(sets):
    global _SETS
    _SETS = sets


def career_vals(args, sets=None):
    """(cid, ctype, seed, nruns|None, conds) -> {cond: mean over REPS replicates of escaped/runs}."""
    cid, ctype, seed, nruns, conds = args
    sets = sets if sets is not None else _SETS
    out = {}
    for c in conds:
        tot = 0.0
        for r in range(REPS):
            e, n = E.play_career(cid, ctype, make_brain(c, sets), goff=cond_goff(c, r), pol=D2, seed=seed, nruns=nruns)
            tot += e / n
        out[c] = tot / REPS
    return out


def play_all(jobs, sets, procs):
    if procs > 1:
        from multiprocessing import Pool
        with Pool(procs, initializer=_init, initargs=(sets,)) as pool:
            return pool.map(career_vals, jobs, chunksize=4)
    return [career_vals(j, sets) for j in jobs]


def build_sets(sel, chipdir, seeds):
    rw = sel['rw']; dep = sel['deployed_seed']
    sets = dict(FULL=R2.chipset(rw, dep[rw], chipdir), JOINT=R2.chipset('C0', dep['C0'], chipdir))
    for s in seeds:
        if s != dep[rw]:
            sets[f'RW_s{s}'] = R2.chipset(rw, s, chipdir)
        if s != dep['C0']:
            sets[f'C0_s{s}'] = R2.chipset('C0', s, chipdir)
    return sets


# ---------------------------------------------------------------- real-log top-1
def real_top1(sets):
    """top-1 of each FULL (per-role) / JOINT chip on real logged decisions. -> {group: {chip: {g: (top1_can_act, n)}}}."""
    import data as D
    import data_p4 as DP
    out = {}
    cs = D.real_corpus()
    # role bits need the logged wave indices w1/w3: only the human hive3 log has them (old/agent logs: w1 is None)
    for grp, pref in (('human', 'human'),):
        sel = [c for c in cs if c['source'].startswith(pref) and all(r['w1'] is not None for r in c['recs'])]
        if not sel:
            continue
        ys, Fs, PFs, Rs, cas = [], [], [], [[], [], []], []
        for c in sel:
            f = DP.featurize_p4(c, (6,))
            ys.append(f['y']); Fs.append(f['F'][6]); PFs.append(f['PF'][6]); cas.append(f['can_act'])
            for g in range(3):
                Rs[g].append(f['R'][g])
        y = np.concatenate(ys); F = np.concatenate(Fs); PF = np.concatenate(PFs); ca = np.concatenate(cas)
        Rg = [np.concatenate(r) for r in Rs]
        out[grp] = {}
        for name in ('FULL', 'JOINT'):
            out[grp][name] = {}
            for g in range(3):
                chip = sets[name][g]; joint = 'joint_role=G1' in chip['feature_names']
                hit = 0; n = 0; hit_all = 0
                for i in range(len(y)):
                    R_ = list(Rg[g][i])
                    if joint:
                        R_ = R_ + [0] * (22 - len(R_)) + [int(g == k) for k in range(3)]
                    o = B.eval_chip(chip, list(F[i]) + list(PF[i]) + R_) & 3
                    hit_all += o == y[i]
                    if ca[i, g]:
                        hit += o == y[i]; n += 1
                out[grp][name][g] = dict(top1=hit / max(n, 1), n=n, top1_all=hit_all / max(len(y), 1), n_all=len(y))
    return out


# ---------------------------------------------------------------- report
def fam_of(cid, ctype):
    return D2.family_of(dict(id=cid, type=ctype))[0]


def evaluate(careers, longs, sets, procs, seeds, sel, log=print):
    """careers/longs = [(cid, ctype, seed, nruns|None)]. -> result dict (json-able)."""
    t0 = time.time()
    rw = sel['rw']; dep = sel['deployed_seed']
    extra = [f'RW_s{s}' for s in seeds if s != dep[rw]] + [f'C0_s{s}' for s in seeds if s != dep['C0']]
    conds = CONDS + tuple(extra)
    log(f'main block: {len(careers)} careers x {len(conds)} conds x {REPS} replicates ...')
    rows = play_all([(c, t, s, n, conds) for c, t, s, n in careers], sets, procs)
    t_main = time.time() - t0
    arr = {c: np.array([r[c] for r in rows]) for c in conds}
    log(f'long block: {len(longs)} careers x {len(LONG_CONDS)} conds ...')
    lrows = play_all([(c, t, s, n, LONG_CONDS) for c, t, s, n in longs], sets, procs)
    larr = {c: np.array([r[c] for r in lrows]) for c in LONG_CONDS}
    t_long = time.time() - t0 - t_main
    ids = [c[0] for c in careers]; types = [c[1] for c in careers]
    fams = [fam_of(c[0], c[1]) for c in careers]
    res = dict(ids=ids, types=types, families=fams, values={c: arr[c].tolist() for c in arr},
               long_ids=[c[0] for c in longs], long_values={c: larr[c].tolist() for c in larr},
               secs=dict(main=t_main, long=t_long), selection=dict(rw=rw, deployed_seed=dep), seeds=list(seeds))
    d = lambda k: arr[k] - arr['FULL']
    res['gates'] = gates(arr['FULL'] - arr['JOINT'], [d('G1off'), d('G2off'), d('G3off')], d('AA'))
    res['means'] = {c: float(arr[c].mean()) for c in CONDS}
    res['cond_minus_full'] = {c: dict(zip(('mean', 'lo', 'hi'), boot(d(c), LEVEL))) for c in CONDS if c != 'FULL'}
    by = {}
    for label, keys in (('family', fams), ('type', types)):
        by[label] = {}
        for k in sorted(set(keys)):
            m = np.array([x == k for x in keys])
            by[label][k] = dict(n=int(m.sum()), **{c: dict(zip(('mean', 'lo', 'hi'), boot(d(c)[m], LEVEL, 2000)))
                                                   for c in CONDS if c != 'FULL'})
    res['by'] = by
    lfams = [fam_of(c[0], c[1]) for c in longs]
    res['long'] = dict(means={c: float(larr[c].mean()) for c in larr}, n=len(longs),
                       minus_full={c: dict(zip(('mean', 'lo', 'hi'), boot(larr[c] - larr['FULL'], LEVEL)))
                                   for c in LONG_CONDS if c != 'FULL'},
                       by_family={f: dict(n=sum(x == f for x in lfams),
                                          **{c: float((larr[c] - larr['FULL'])[np.array([x == f for x in lfams])].mean())
                                             for c in LONG_CONDS if c != 'FULL'}) for f in sorted(set(lfams))})
    if len(seeds) >= 2:
        A = np.array([arr['FULL'] if s == dep[rw] else arr[f'RW_s{s}'] for s in seeds])
        Bm = np.array([arr['JOINT'] if s == dep['C0'] else arr[f'C0_s{s}'] for s in seeds])
        m, lo, hi = two_way_boot(A, Bm)
        res['seed_robust'] = dict(mean=m, lo=lo, hi=hi, seeds=list(seeds), upper_ok=bool(hi < J_MAX_UPPER),
                                  per_seed_rw=A.mean(1).tolist(), per_seed_c0=Bm.mean(1).tolist())
    log('real-log top-1 ...')
    res['real_top1'] = real_top1(sets)
    return res


def render(res, title):
    L = []; pr = lambda s='': L.append(s)
    pp = lambda x: f'{100 * x:+6.2f}'
    n = len(res['ids'])
    pr(f'{title}: {n} careers, {REPS} replicates each; deployed {res["selection"]}')
    pr(f'{"cond":8s} {"mean career esc":>16s}   (d vs FULL, 95% CI, pp)')
    for c in CONDS:
        s = f'{c:8s} {100 * res["means"][c]:15.2f}%'
        if c != 'FULL':
            x = res['cond_minus_full'][c]; s += f'   {pp(x["mean"])} [{pp(x["lo"])},{pp(x["hi"])}]'
        pr(s + ('   (HISToff is OUT-OF-DISTRIBUTION for the chips)' if c == 'HISToff' else ''))
    g = res['gates']; pr(); pr('GATES (cluster bootstrap over careers, 10000, seed 0)')
    ps = lambda ok: 'PASS' if ok else 'FAIL'
    x = g['g1']; pr(f'(1) FULL-JOINT {pp(x["mean"])}pp  {x["level"]}% CI [{pp(x["lo"])},{pp(x["hi"])}] upper < +0.50 -> {ps(x["ok"])}')
    for i, x in enumerate(g['g2']):
        pr(f'(2) G{i + 1}off-FULL {pp(x["mean"])}pp  {x["level"]}% CI [{pp(x["lo"])},{pp(x["hi"])}] lower>0 and mean>=+1.00 -> {ps(x["ok"])}')
    x = g['g3']; pr(f'(3) AA-FULL {pp(x["mean"])}pp  {x["level"]}% CI [{pp(x["lo"])},{pp(x["hi"])}] contains 0 -> {ps(x["ok"])}')
    pr(f'OVERALL: {ps(g["overall"])}')
    for label in ('family', 'type'):
        pr(); pr(f'per {label}: d vs FULL in pp (mean [95% CI]; reported, not gated)')
        for k, v in res['by'][label].items():
            pr(f'  {k} (n={v["n"]})')
            for c in CONDS:
                if c != 'FULL':
                    x = v[c]; pr(f'    {c:8s} {pp(x["mean"])} [{pp(x["lo"])},{pp(x["hi"])}]')
    lg = res['long']; pr(); pr(f'long careers (n={lg["n"]}, 12 runs): mean esc ' + ' '.join(f'{c}={100 * lg["means"][c]:.2f}%' for c in LONG_CONDS))
    for c, x in lg['minus_full'].items():
        pr(f'  {c:8s}-FULL {pp(x["mean"])} [{pp(x["lo"])},{pp(x["hi"])}]')
    for f, v in lg['by_family'].items():
        pr(f'  family {f} (n={v["n"]}): ' + ' '.join(f'{c}-FULL {pp(v[c])}' for c in LONG_CONDS if c != 'FULL'))
    pr(); pr('real-log top-1 (rows where the guard can act; chip g vs the logged decision)')
    for grp, v in res['real_top1'].items():
        for name, gs in v.items():
            pr(f'  {grp:5s} {name:5s} ' + ' '.join(f'G{g + 1}={100 * x["top1"]:.1f}% (n={x["n"]})' for g, x in gs.items()))
    sr = res.get('seed_robust')
    if sr:
        pr(); pr(f'seed robustness (two-way bootstrap: training seeds {sr["seeds"]} x careers): FULL-JOINT {pp(sr["mean"])}pp '
                 f'95% CI [{pp(sr["lo"])},{pp(sr["hi"])}]  upper < +0.50 -> {ps(sr["upper_ok"])} (reported, not gated)')
        pr('  per-seed mean esc RW ' + ' '.join(f'{100 * v:.2f}' for v in sr['per_seed_rw']) + ' | C0 ' + ' '.join(f'{100 * v:.2f}' for v in sr['per_seed_c0']))
    pr(f'wall: main {res["secs"]["main"]:.0f}s long {res["secs"]["long"]:.0f}s')
    return '\n'.join(L) + '\n'


# ---------------------------------------------------------------- drivers
def _write(res, text, out):
    os.makedirs(out, exist_ok=True)
    json.dump(res, open(os.path.join(out, 'final.json'), 'w'), indent=1)
    open(os.path.join(out, 'final.txt'), 'w').write(text)


def run_final(resdir=RES, procs=8, seeds=SEEDS):
    """THE ONE final test. Refuses without selection.json or if FINAL_LOCK exists; creates the lock before playing."""
    sel_p = os.path.join(resdir, 'selection.json'); lock = os.path.join(resdir, LOCK)
    if not os.path.isfile(sel_p):
        raise SystemExit(f'REFUSED: {sel_p} missing')
    try:
        fd = os.open(lock, os.O_CREAT | os.O_EXCL | os.O_WRONLY)       # atomic: two runs cannot both pass
    except FileExistsError:
        raise SystemExit(f'REFUSED: {lock} exists, the final test was already run')
    os.write(fd, f'started {time.ctime()}\n'.encode()); os.close(fd)
    sel = json.load(open(sel_p))
    ids = json.load(open(os.path.join(D2.OUTDIR, 'test_manifest.json')))['career_ids']
    careers = [(c, c.rsplit('#', 1)[0], D2.career_seed(c), None) for c in ids]
    lm = json.load(open(os.path.join(D2.OUTDIR, 'long_manifest.json')))['careers']
    longs = [(c['id'], c['type'], c['seed'], c['nruns']) for c in lm]
    print(f'TEST: {len(careers)} careers, {len(longs)} long', flush=True)
    sets = build_sets(sel, resdir, seeds)
    res = evaluate(careers, longs, sets, procs, seeds, sel, lambda s: print(s, flush=True))
    text = render(res, 'FINAL TEST split')
    _write(res, text, resdir); print(text, flush=True)
    return res


def smoke(n, chipdir, out=None, procs=2, seeds=SEEDS):
    """Same pipeline on N VAL careers (long block = same careers, nruns=12). No lock, test files never opened."""
    sel = json.load(open(os.path.join(chipdir, 'selection.json')))
    vc = R2.val_careers(n)
    careers = [(c, t, D2.career_seed(c), None) for c, t in vc]
    longs = [(c, t, D2.career_seed(c), 12) for c, t in vc]
    sets = build_sets(sel, chipdir, seeds)
    res = evaluate(careers, longs, sets, procs, seeds, sel, lambda s: print(s, flush=True))
    text = render(res, f'VAL SMOKE ({n})')
    _write(res, text, out or chipdir); print(text, flush=True)
    return res


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('mode', nargs='?', choices=('run',))
    ap.add_argument('--val-smoke', type=int, default=0)
    ap.add_argument('--chipdir'); ap.add_argument('--out')
    ap.add_argument('--procs', type=int, default=8)
    ap.add_argument('--seeds', default='1,2,3,4,5')
    a = ap.parse_args()
    seeds = tuple(int(x) for x in a.seeds.split(','))
    if a.val_smoke:
        assert a.chipdir, '--val-smoke needs --chipdir'
        smoke(a.val_smoke, a.chipdir, a.out, a.procs, seeds)
    elif a.mode == 'run':
        assert seeds == SEEDS, '`run` always uses seeds 1..5'
        run_final(procs=a.procs)
    else:
        ap.error('give `run` or --val-smoke N --chipdir D')
