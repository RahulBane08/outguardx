"""P4 W2: train 3 DISTINCT guard chips (G1 ambusher, G2 chaser, G3 patrol) + a joint control chip.
Selection on VALIDATION only; the TEST split is never loaded (every load goes through load_split).
Reuses train.py by import. LOCAL ONLY.   usage: python -I train_p4.py [epochs=30]

Pre-registered selection metric: role val score = top-1 on val rows with can_act[g] = 1; scores within
0.005 -> lower val logloss (fit_temp on those rows). Epoch selection inside LGN.fit stays val top-1 (all rows).
"""
import os, sys, json, pickle, time
for _v in ('OMP_NUM_THREADS', 'OPENBLAS_NUM_THREADS', 'MKL_NUM_THREADS'):
    os.environ.setdefault(_v, '1')
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import train as T                                              # noqa: E402

DATADIR = os.path.join(HERE, 'data_p4')
OUTDIR = os.path.join(HERE, 'results_p4')
ALLOWED_SPLITS = ('train', 'val')
READ_LOG = []                                                   # every split ever sliced out of a table
DEPTHS = (2, 3, 4, 6)
TIE = 0.005
SIZES = {'M3-S': T.CONFIGS['M3-S'][1:], 'M3-M': T.CONFIGS['M3-M'][1:], 'M3-L': T.CONFIGS['M3-L'][1:],
         'M3-XL': (4, 1536, 32, 8)}                             # layers, width, group, K
MU = {0: 0.5, 1: 0.0, 2: 0.0}
GATE_LIMIT = 5800
SPLIT_KEYS = ('y', 'mask', 'can_act', 'F', 'PF', 'R0', 'R1', 'R2', 'm0p')


def _guard_split(split):
    if split not in ALLOWED_SPLITS:
        raise ValueError(f"split {split!r} refused: only {ALLOWED_SPLITS} may be loaded in P4 W2")
    return split


def load_split(k, split, datadir=DATADIR):
    """The ONLY loader. -> dict of the arrays of one split (train/val) at depth k, plus feature names."""
    _guard_split(split)
    d = pickle.load(open(os.path.join(datadir, f'data_d{k}.pkl'), 'rb'))
    t = d['table']; rows = t['split'] == split; READ_LOG.append(split)
    out = {key: np.asarray(t[key])[rows] for key in SPLIT_KEYS}
    out['names'] = d['feature_names']
    del d, t
    return out


def legal_cols(names):
    """Column indices of legal A/R/S/H inside the F block (F is first in every input) from W1 names."""
    return [names['F'].index(f'legal{"ARSH"[m]}') for m in range(4)]


# ---------------------------------------------------------------- inputs
def role_input(d, g):
    return np.concatenate([d['F'], d['PF'], d[f'R{g}']], 1).astype(np.float32)


def joint_input(d, g):
    n = len(d['y']); R = d[f'R{g}']
    blk = np.zeros((n, 22), np.uint8); blk[:, :R.shape[1]] = R
    oh = np.zeros((n, 3), np.uint8); oh[:, g] = 1
    return np.concatenate([d['F'], d['PF'], blk, oh], 1).astype(np.float32)


def input_names(names, g):
    if g == 'J':
        return (names['F'] + names['PF'] + [f'JR{i}' for i in range(22)] + [f'joint_role=G{i + 1}' for i in range(3)])
    return names['F'] + names['PF'] + names['R'][g]


def stack_rows(d, joint=False):
    """-> X, y, mask, can_act_g (n,3 per stacked block) for a split; joint stacks the 3 roles."""
    if not joint:
        raise ValueError
    X = np.concatenate([joint_input(d, g) for g in range(3)])
    return X, np.tile(d['y'], 3), np.tile(d['mask'], 3), np.concatenate([d['can_act'][:, g] for g in range(3)])


# ---------------------------------------------------------------- one run (worker)
_CACHE = {}


def _data(k):
    if k not in _CACHE:
        _CACHE.clear()
        _CACHE[k] = (load_split(k, 'train'), load_split(k, 'val'))
    return _CACHE[k]


def _score(cnt, mask, y, ca):
    """cnt/mask/y over rows; ca bool. -> top1 on ca rows, logloss (fit_temp on ca rows), sure share."""
    leg = T.legal_bits(mask)
    pred = (cnt + leg * 128).argmax(1)
    c, m, yy = cnt[ca], mask[ca], y[ca]
    temp = T.fit_temp(c, m, yy)
    p = T.softmax(c * temp + np.where(T.legal_bits(m), 0.0, -1e9))
    return dict(score=float((pred[ca] == yy).mean()), logloss=T.logloss(p, yy), sure=float((p.max(1) >= 0.6).mean()),
                top1_all=float((pred == y).mean()), pred=pred)


def run_one(task):
    role, k, lam, size, epochs, seed = task
    t0 = time.time()
    tr, va = _data(k); layers, width, group, K = SIZES[size]
    joint = role == 'J'
    lam_of = lam if isinstance(lam, tuple) else (lam,) * 3
    if joint:
        Xt, yt, mt, _ = stack_rows(tr, True); Xv, yv, mv, _ = stack_rows(va, True)
        wt = np.concatenate([1 + lam_of[g] * tr['can_act'][:, g] for g in range(3)]).astype(np.float32)
        mu = 0.0
    else:
        Xt, yt, mt = role_input(tr, role), tr['y'], tr['mask']; Xv, yv, mv = role_input(va, role), va['y'], va['mask']
        wt = (1 + lam * tr['can_act'][:, role]).astype(np.float32); mu = MU[role]
    model = T.LGN(Xt.shape[1], layers, width, group, K, seed)
    vacc, fz, ep = model.fit(Xt, yt, mt, Xv, yv, mv, epochs, log=lambda s: None, w=wt, mu=mu)
    cnt = T.hard_counts(model, fz, Xv).astype(np.int64)
    nv = len(va['y'])
    if joint:
        ca_all = np.concatenate([va['can_act'][:, g] for g in range(3)]).astype(bool)
        parts = [_score(cnt[g * nv:(g + 1) * nv], va['mask'], va['y'], va['can_act'][:, g].astype(bool)) for g in range(3)]
        res = dict(score=float(np.mean([p['score'] for p in parts])), logloss=float(np.mean([p['logloss'] for p in parts])),
                   sure=float(np.mean([p['sure'] for p in parts])), top1_all=float(np.mean([p['top1_all'] for p in parts])),
                   score_by_role=[p['score'] for p in parts], pred=np.stack([p['pred'] for p in parts]))
        conf_t = T.pick_conf_t(cnt[ca_all], mv[ca_all], yv[ca_all])
    else:
        ca = va['can_act'][:, role].astype(bool)
        res = _score(cnt, mv, yv, ca); conf_t = T.pick_conf_t(cnt[ca], mv[ca], yv[ca])
    lc = legal_cols(va['names'])
    chip = T.compile_net(fz, Xt.shape[1], group, lc, head='guard', conf_t=conf_t)
    res.update(role=role, k=k, lam=lam, size=size, mu=mu, epoch=ep, gates=len(chip['gates']), conf_t=conf_t,
               legal_cols=lc, fz=fz, chip=chip, n_in=int(Xt.shape[1]), secs=time.time() - t0)
    return res


# ---------------------------------------------------------------- selection
def pick(cands, key=lambda r: r['score'], ll=lambda r: r['logloss']):
    best = max(key(r) for r in cands)
    return min([r for r in cands if key(r) >= best - TIE], key=ll)


def key_of(r):
    return (r['role'], r['k'], r['lam'], r['size'])


def run_stage(pool, tasks, runs, tag):
    todo = [t for t in tasks if (t[0], t[1], t[2], t[3]) not in runs]
    t0 = time.time()
    for r in pool.imap_unordered(run_one, todo):
        runs[key_of(r)] = r
        print(f'  [{tag}] {key_of(r)} score {r["score"]:.4f} ll {r["logloss"]:.4f} gates {r["gates"]} {r["secs"]:.0f}s', flush=True)
    print(f'  stage {tag}: {len(todo)} runs, wall {time.time() - t0:.0f}s', flush=True)
    pickle.dump(runs, open(os.path.join(OUTDIR, 'runs.pkl'), 'wb'))


def lpt(times, procs=8):
    load = [0.0] * procs
    for t in sorted(times, reverse=True):
        load[load.index(min(load))] += t
    return max(load)


def project(tM, tL, epochs_scale=1.0):
    """Wall-seconds projection of stages B and C (8 procs, LPT) from measured M3-M / M3-L times.
    cost ~ total neurons: S 72, M 544, L 2432, XL 4736; joint rows = 3x."""
    tS, tXL = tM * 72 / 544 + 5, tL * 4736 / 2432
    B = lpt([tM] * 6); C = lpt([tS] * 3 + [tL] * 3 + [tXL] * 3 + [3 * tL, 3 * tXL])
    return B + C


# ---------------------------------------------------------------- verification and export
def verify_chip(r):
    """simulate(chip) == ref_head(guard) on ALL train+val rows (the rows the chip's input is defined on)."""
    layers, width, group, K = SIZES[r['size']]
    model = T.LGN(r['n_in'], layers, width, group, K, 0)
    mism = 0
    for split in ALLOWED_SPLITS:
        d = _data(r['k'])[0 if split == 'train' else 1]
        if r['role'] == 'J':
            Xs = [(joint_input(d, g), d['mask']) for g in range(3)]
        else:
            Xs = [(role_input(d, r['role']), d['mask'])]
        for X, mask in Xs:
            for s in range(0, len(X), 20000):
                x, m = X[s:s + 20000], mask[s:s + 20000]
                mism += int((T.simulate(r['chip'], x) != T.ref_head(model, r['fz'], x, m, 'guard', r['conf_t'])).sum())
    return mism


def export(r, name, names):
    d = dict(name=name, head='guard', conf_t=list(r['conf_t']), nIn=r['n_in'], nOut=len(r['chip']['outputs']),
             gates=len(r['chip']['gates']), netlist=T.tap02_hex(r['chip']),
             feature_names=input_names(names, r['role']), role=r['role'], depth=r['k'], lam=r['lam'], mu=r['mu'],
             size=r['size'], legal_cols=r['legal_cols'])
    assert d['nIn'] == len(d['feature_names'])
    json.dump(d, open(os.path.join(OUTDIR, f'chip_{name}.json'), 'w'))


def main(epochs=30):
    from multiprocessing import Pool
    os.makedirs(OUTDIR, exist_ok=True)
    runsf = os.path.join(OUTDIR, 'runs.pkl')
    runs = pickle.load(open(runsf, 'rb')) if os.path.exists(runsf) else {}
    T0 = time.time(); lines = []; pf = lambda s: (print(s, flush=True), lines.append(s))
    tk = lambda role, k, lam, size: (role, k, lam, size, epochs, 1)
    with Pool(8) as pool:
        # ---- calibration: first M3-M and M3-L runs (2 concurrent)
        cal = [tk(0, 2, 1, 'M3-M'), tk(0, 2, 1, 'M3-L')]
        for r in pool.imap_unordered(run_one, [t for t in cal if t[:4] not in runs]):
            runs[key_of(r)] = r
        tM, tL = runs[(0, 2, 1, 'M3-M')]['secs'], runs[(0, 2, 1, 'M3-L')]['secs']
        proj_BC = project(tM, tL); A_wall = lpt([tM] * 11 + [tL * 0])
        pf(f'calibration: M3-M {tM:.0f}s  M3-L {tL:.0f}s  -> projected remaining (stage A+B+C, 8 procs) '
           f'{(A_wall + proj_BC) / 60:.0f} min')
        stop = (A_wall + proj_BC) > 7200
        if stop:
            pf('PROJECTED > 2 h: will stop after Stage A')
        # ---- Stage A
        run_stage(pool, [tk(g, k, 1, 'M3-M') for k in DEPTHS for g in range(3)], runs, 'A')
        meanA = {k: (np.mean([runs[(g, k, 1, 'M3-M')]['score'] for g in range(3)]),
                     np.mean([runs[(g, k, 1, 'M3-M')]['logloss'] for g in range(3)])) for k in DEPTHS}
        kstar = pick([dict(k=k, s=v[0], l=v[1]) for k, v in meanA.items()], key=lambda r: r['s'], ll=lambda r: r['l'])['k']
        pf(f'stage A mean role val score by depth: {json.dumps({k: round(float(v[0]), 4) for k, v in meanA.items()})}  -> k* = {kstar}')
        picks = dict(kstar=kstar)
        if not stop:
            # ---- Stage B
            run_stage(pool, [tk(g, kstar, lam, 'M3-M') for g in range(3) for lam in (0, 3)], runs, 'B')
            lamg = [pick([runs[(g, kstar, lam, 'M3-M')] for lam in (0, 1, 3)])['lam'] for g in range(3)]
            pf(f'stage B lam per role: {lamg}')
            # ---- Stage C
            tasks = [tk('J', kstar, tuple(lamg), s) for s in ('M3-XL', 'M3-L')]          # longest first (LPT)
            tasks += [tk(g, kstar, lamg[g], s) for s in ('M3-XL', 'M3-L', 'M3-S') for g in range(3)]
            run_stage(pool, tasks, runs, 'C')
            sizeg = [pick([runs[(g, kstar, lamg[g], s)] for s in SIZES])['size'] for g in range(3)]
            jbest = pick([runs[('J', kstar, tuple(lamg), s)] for s in ('M3-L', 'M3-XL')])
            picks.update(lam=lamg, size=sizeg)
    # ---- winners, verification, export
    names = _data(kstar)[1]['names']; win = {}
    if not stop:
        for g in range(3):
            win[g] = runs[(g, kstar, lamg[g], sizeg[g])]
        win['J'] = jbest
        for key, r in win.items():
            r['mismatch'] = verify_chip(r)
            assert r['mismatch'] == 0, (key, r['mismatch'])
            export(r, f'G{key + 1}' if key != 'J' else 'joint', names)
    # ---- report
    pf('')
    pf(f"{'role':>4s} {'k':>2s} {'lam':>9s} {'size':>7s} {'val_top1_all':>12s} {'role_score':>10s} {'logloss':>8s} {'sure%':>6s} {'gates':>6s} {'secs':>6s}")
    for key in sorted(runs, key=lambda x: (str(x[0]), x[1], str(x[2]), str(x[3]))):
        r = runs[key]
        pf(f"{str(r['role']):>4s} {r['k']:>2d} {str(r['lam']):>9s} {r['size']:>7s} {r['top1_all']:12.4f} {r['score']:10.4f} "
           f"{r['logloss']:8.4f} {100 * r['sure']:6.1f} {r['gates']:6d} {r['secs']:6.0f}"
           + (f"  by-role {[round(x, 4) for x in r['score_by_role']]}" if r['role'] == 'J' else ''))
    va = _data(kstar)[1]
    base = [float((va['m0p'][:, g].argmax(1) == va['y'])[va['can_act'][:, g] == 1].mean()) for g in range(3)]
    pf(f'M0 guard baseline role val score (same can_act rows): {[round(b, 4) for b in base]}')
    pf(f'PICKS {json.dumps(picks)}')
    if win:
        for key, r in win.items():
            pf(f"  chip {key}: size {r['size']} lam {r['lam']} gates {r['gates']} conf_t {r['conf_t']} score {r['score']:.4f} "
               f"netlist mismatches {r['mismatch']}" + ('   OVER 5800 GATES' if r['gates'] > GATE_LIMIT else ''))
        P = {g: win[g]['pred'] for g in range(3)}; ca = va['can_act'] == 1
        pf('pairwise val top-1 AGREEMENT between role chips (all val rows | rows where both can act):')
        for a in range(3):
            for b in range(a + 1, 3):
                ag = P[a] == P[b]; both = ca[:, a] & ca[:, b]
                pf(f'  G{a + 1}-G{b + 1}: {ag.mean():.4f} | {ag[both].mean():.4f} (n={int(both.sum())})')
        for g in range(3):
            ag = P[g] == win['J']['pred'][g]
            pf(f'  G{g + 1}-joint(role {g + 1}): {ag.mean():.4f} | on can_act rows {ag[ca[:, g]].mean():.4f}')
        pf(f"joint by-role scores {[round(x, 4) for x in win['J']['score_by_role']]} vs role chips {[round(win[g]['score'], 4) for g in range(3)]}")
    assert 'test' not in READ_LOG, 'TEST SPLIT WAS READ'
    pf(f'splits read: {sorted(set(READ_LOG))}   total wall {(time.time() - T0) / 60:.1f} min')
    open(os.path.join(OUTDIR, 'report.txt'), 'w').write('\n'.join(lines) + '\n')


if __name__ == '__main__':
    main(int(sys.argv[1]) if len(sys.argv) > 1 else 30)
