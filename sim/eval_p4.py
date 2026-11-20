"""P4 W3: closed-loop ablation of the 3 trained guard chips on the TEST split (first and only use).
Bots replay their career (same seed -> same params, same #runs, same per-run game seeds as data.sim_career)
against hive6 with the brain under test; guard-aware bots read THAT brain's briefing.
usage: uv run --no-project --with numpy python3 -I eval_p4.py [procs=8]
Pre-registered stats (do not change): d = escape(cond) - escape(FULL) per career; cluster bootstrap over
careers, 10000 resamples, seed 0; G*off 98.33% percentile CI, PASS iff lower > 0 and mean >= 1.0pp;
VOID iff AA 95% CI excludes 0; MEMoff/JOINT/M0 reported with 95% CI only.
"""
import os, sys, json, random, time
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import ref, hive3, hive6, maps
import data as D
import data_p4 as DP
import brain_p4 as BP

M, P = maps.HOUSE, hive3.DEFAULT
OUT = os.path.join(HERE, 'train', 'results_p4')
AA_OFFSET = 1_000_003_000
CONDS = ('FULL', 'G1off', 'G2off', 'G3off', 'MEMoff', 'JOINT', 'M0', 'AA')


def test_careers():
    """-> [(cid, type, family)] of the TEST split (ids only: the split depends on id/type, not on moves)."""
    stubs = [dict(id=f'{t}#{i}', type=t) for t in D.TYPES for i in range(300)]
    sp, fam = DP.split_p4(stubs)
    return [(c['id'], c['type'], fam[c['id']]) for c in sp['test']]


def career_seed(cid):
    t, i = cid.rsplit('#', 1)
    return DP.CORPUS_SEED + 7919 * D.TYPES.index(t) + int(i)


_CH = {}


def make_brain(cond):
    if not _CH:
        _CH['per'] = BP.load_chips(); _CH['joint'] = BP.load_joint()
    if cond in ('FULL', 'AA'):
        return BP.ChipsP4(_CH['per'])
    if cond in ('G1off', 'G2off', 'G3off'):
        return BP.ChipsP4(_CH['per'], off={int(cond[1]) - 1})
    if cond == 'MEMoff':
        return BP.ChipsP4(_CH['per'], memory=False)
    if cond == 'JOINT':
        return BP.ChipsP4(_CH['joint'])
    if cond == 'M0':
        return hive6.M0
    raise ValueError(cond)


def play_career(cid, ctype, brain, goff=0, moves=None, pol=D, seed=None, nruns=None):
    """Mirror of data.sim_career with the brain in the loop. -> (escaped runs, runs)."""
    seed = career_seed(cid) if seed is None else seed
    rng = random.Random(seed)
    p = pol.new_params(ctype, rng)       # pol: D (default) or data_r2 (adds contrarian/humanlike)
    nb = hive6.new_nb(); cs = brain.new_state(); esc = 0
    n = rng.randint(3, 6)
    nruns = n if nruns is None else nruns
    for run in range(nruns):
        grng = random.Random(seed * 1000 + run + goff)
        st = hive6.new_run(M); mem = {'k': 0}; pmem = {}
        if p['type'] == 'mixture' and p['per'] == 'run':
            pmem['cur'] = rng.choices(range(len(p['subs'])), p['w'])[0]
        while st['status'] == ref.ACTIVE:
            v = hive6.briefing(M, st, nb, cs, P, brain)
            lk = (v, v['confident'], v['top'], hive3.guard_plan(M, st, v, P))
            mv = pol.act(p, st, lk, nb, mem, pmem, rng)
            if moves is not None:
                moves.append(mv)
            st, nb, cs, ev = hive6.resolve(M, st, nb, cs, mv, grng.getrandbits(256), P, brain)
            if ev['caught']:
                mem = {'k': 0}
            else:
                mem['k'] += 1
        esc += st['status'] == ref.ESCAPED
    return esc, nruns


def job(args):
    cid, ctype = args
    out = {}
    for cond in CONDS:
        out[cond] = play_career(cid, ctype, make_brain(cond), AA_OFFSET if cond == 'AA' else 0)
    return cid, out


# ---------------------------------------------------------------- stats
def boot(d, level, B=10000):
    rng = np.random.default_rng(0)
    idx = rng.integers(0, len(d), (B, len(d)))
    m = d[idx].mean(1); a = (100 - level) / 2
    return float(d.mean()), float(np.percentile(m, a)), float(np.percentile(m, 100 - a))


def report(careers, res):
    ids = [c[0] for c in careers]
    esc = {k: np.array([res[i][k][0] / res[i][k][1] for i in ids]) for k in CONDS}
    L = []; pr = lambda s='': (print(s, flush=True), L.append(s))
    nruns = sum(res[i]['FULL'][1] for i in ids)
    pr(f'TEST split closed loop: {len(ids)} careers, {nruns} runs per condition (paired by career)')
    pr(f'{"cond":8s} {"pooled esc":>10s} {"mean career esc":>16s}')
    for k in CONDS:
        tot = sum(res[i][k][0] for i in ids)
        pr(f'{k:8s} {100 * tot / nruns:9.2f}% {100 * esc[k].mean():15.2f}%')
    pr(); pr('d = escape(cond) - escape(FULL), per-career mean, percentage points; cluster bootstrap 10000, seed 0')
    verdict = {}
    for k, lvl in (('G1off', 98.33), ('G2off', 98.33), ('G3off', 98.33), ('MEMoff', 95), ('JOINT', 95), ('M0', 95), ('AA', 95)):
        m, lo, hi = boot(esc[k] - esc['FULL'], lvl)
        s = f'{k:7s} d {100 * m:+6.2f}pp  {lvl}% CI [{100 * lo:+6.2f}, {100 * hi:+6.2f}]'
        if k.endswith('off') and k != 'MEMoff':
            ok = lo > 0 and m >= 0.01; verdict[k] = ok; s += f'   {"PASS" if ok else "FAIL"}'
        if k == 'AA':
            void = lo > 0 or hi < 0; s += f'   {"RUN VOID (AA CI excludes 0)" if void else "noise check ok (CI contains 0)"}'
        pr(s)
    pr(); pr('escape rate per test type (pooled escaped/runs, %):  FULL | G1off G2off G3off MEMoff JOINT M0')
    fam = {c[0]: (c[2] if c[1] == 'mixture' else c[1]) for c in careers}
    for f in sorted(set(fam.values())):
        sub = [i for i in ids if fam[i] == f]; n = sum(res[i]['FULL'][1] for i in sub)
        r = lambda k: 100 * sum(res[i][k][0] for i in sub) / n
        pr(f'{f:14s} n={len(sub):4d} {r("FULL"):6.1f} | ' + ' '.join(f'{r(k):6.1f}' for k in ('G1off', 'G2off', 'G3off', 'MEMoff', 'JOINT', 'M0')))
    return L, verdict


def main(procs=8):
    from multiprocessing import Pool
    careers = test_careers()
    assert len(careers) == 1130, len(careers)
    tasks = [(c[0], c[1]) for c in careers]
    step = len(tasks) // 20
    pilot = tasks[::step][:20]; rest = [t for t in tasks if t not in pilot]
    res = {}
    t0 = time.time()
    with Pool(procs) as pool:
        for cid, o in pool.imap_unordered(job, pilot):
            res[cid] = o
        tp = time.time() - t0
        proj = tp / 20 * len(tasks) / 60
        print(f'pilot 20 careers: {tp:.0f}s -> projected total {proj:.1f} min', flush=True)
        if proj > 60:
            print('PROJECTED > 60 min: stopping', flush=True); return
        n = 0
        for cid, o in pool.imap_unordered(job, rest, chunksize=1):
            res[cid] = o; n += 1
            if n % 100 == 0:
                print(f'  {n + 20}/{len(tasks)}  {(time.time() - t0) / 60:.1f} min', flush=True)
    json.dump(res, open(os.path.join(OUT, 'ablation_raw.json'), 'w'))
    L, verdict = report(careers, res)
    L.append(f'wall {(time.time() - t0) / 60:.1f} min (pilot projection {proj:.1f} min)')
    open(os.path.join(OUT, 'ablation.txt'), 'w').write('\n'.join(L) + '\n')


if __name__ == '__main__':
    main(int(sys.argv[1]) if len(sys.argv) > 1 else 8)
