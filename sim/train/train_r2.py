"""P4 round 2 W2: C0 joint / C1 scratch / C2 fine-tune-from-joint / C3 (G2 with G1&G3-failure weights).
All chips k=6, lam=3, JOINT input layout joint_input(d, g). Train/val only (data_r2.load_r2 refuses test).
usage: python -I train_r2.py wave1 | wave2 [seeds] | wave3 [seeds] | export     (seeds like 1,2,3; default 1-5)
LOCAL ONLY."""
import os, sys, json, pickle, time
for _v in ('OMP_NUM_THREADS', 'OPENBLAS_NUM_THREADS', 'MKL_NUM_THREADS'):
    os.environ.setdefault(_v, '1')
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import train as T                                              # noqa: E402
import train_p4 as P                                           # noqa: E402
import data_r2 as D                                            # noqa: E402

OUT = os.path.join(HERE, 'results_r2')
LAM = 3
SIZE = {'C0': {'J': 'M3-L'}, 'C1': {0: 'M3-S', 1: 'M3-L', 2: 'M3-L'}, 'C2': 'M3-L', 'C3': 'M3-L'}
EPOCHS = {'C0': 30, 'C1': 30, 'C2': 10, 'C3': 10}
LR = {'C0': 0.05, 'C1': 0.05, 'C2': 0.02, 'C3': 0.02}
CONF_OK = 2                                                    # deployed P["thr"] (hive3.DEFAULT); -1 at alert>=2
GN = lambda role: 'J' if role == 'J' else f'G{role + 1}'
_CACHE = {}


def _load(split, datadir):
    return D.load_r2(split, datadir)


def _data(datadir=D.OUTDIR, limit=None):
    key = (datadir, limit)
    if key not in _CACHE:
        _CACHE.clear(); out = []
        for split in ('train', 'val'):
            d = _load(split, datadir); t = d['table']
            n = len(t['y']); rows = np.arange(n) if not limit else np.arange(0, n, max(1, n // limit))
            s = {k: np.asarray(t[k])[rows] for k in P.SPLIT_KEYS}; s['names'] = d['feature_names']
            out.append(s)
        _CACHE[key] = tuple(out)
    return _CACHE[key]


def tname(cand, role, seed):
    return f'{cand}_{GN(role)}_s{seed}'


def _pp(out, name):
    return os.path.join(out, 'params', f'{name}.pkl')


def stack_j(d):
    return (np.concatenate([P.joint_input(d, g) for g in range(3)]), np.tile(d['y'], 3), np.tile(d['mask'], 3))


def c0_weights(d):
    return np.concatenate([1 + LAM * d['can_act'][:, g] for g in range(3)]).astype(np.float32)


def role_weights(d, g):
    return (1 + LAM * d['can_act'][:, g]).astype(np.float32)


def bad_rows(cnt, mask, y, conf_t, alert2=None, stun=None):
    """wrong OR not confident under the chip's own deployed guard head: top move, conf = #{t: diff>=t};
    confident = conf >= thr and not stunned, thr = max(1, P_THR - [alert>=2]) (brain_m3l.thr_for / decide)."""
    cnt = cnt.astype(np.int64); key = cnt + T.legal_bits(mask) * 128; top = key.argmax(1)
    k2 = key + 256; k2[np.arange(len(top)), top] -= 256; sec = k2.argmax(1)
    diff = cnt[np.arange(len(top)), top] - cnt[np.arange(len(top)), sec]
    conf = sum((diff >= t).astype(np.int64) for t in conf_t)
    n = len(top)
    a2 = np.zeros(n, bool) if alert2 is None else np.asarray(alert2).astype(bool)
    sn = np.zeros(n, bool) if stun is None else np.asarray(stun).astype(bool)
    thr = np.maximum(1, CONF_OK - a2.astype(np.int64))
    return (top != y) | (conf < thr) | sn


def c3_weights(can_act1, bad1, bad3):
    """w = 1 + 3*can_act[:,1] + 2*[G1 chip AND G3 chip are each wrong-or-not-confident]."""
    return (1 + LAM * can_act1 + 2 * (bad1 & bad3)).astype(np.float32)


def _shape(size):
    layers, width, group, K = P.SIZES[size]
    return layers, width, group, K


def init_model(n_in, size, seed, p0=None):
    layers, width, group, K = _shape(size)
    if p0 is None:
        return T.LGN(n_in, layers, width, group, K, seed)
    return T.LGN.from_params(n_in, layers, width, group, K, seed, p0['params'])


def _chip_bad(out, cand, g, seed, d):
    """bad_rows of the saved (cand, G{g}) chip on joint_input(d, g)."""
    p = pickle.load(open(_pp(out, tname(cand, g, seed)), 'rb'))
    m = init_model(p['n_in'], p['size'], 0)
    X = P.joint_input(d, g)
    col = lambda nm: d['F'][:, d['names']['F'].index(nm)]
    return bad_rows(T.hard_counts(m, p['fz'], X), d['mask'], d['y'], p['conf_t'], col('alert>=2'), col(f'stun{g + 1}'))


def verify(chip, fz, size, n_in, conf_t, roles, tr, va):
    m = init_model(n_in, size, 0); mism = 0
    for d in (tr, va):
        for g in roles:
            X = P.joint_input(d, g)
            for s in range(0, len(X), 20000):
                x, mk = X[s:s + 20000], d['mask'][s:s + 20000]
                mism += int((T.simulate(chip, x) != T.ref_head(m, fz, x, mk, 'guard', conf_t)).sum())
    return mism


def run(task):
    """task = dict(cand, role ('J' or 0..2), seed, [size, epochs, limit, out, datadir]). Trains, verifies, exports."""
    cand, role, seed = task['cand'], task['role'], task['seed']
    out = task.get('out', OUT); datadir = task.get('datadir', D.OUTDIR)
    t0 = time.time(); os.makedirs(os.path.join(out, 'params'), exist_ok=True)
    tr, va = _data(datadir, task.get('limit'))
    size = task.get('size') or (SIZE[cand][role] if cand in ('C0', 'C1') else SIZE[cand])
    epochs = task.get('epochs') or EPOCHS[cand]; lr = LR[cand]
    joint = role == 'J'
    if joint:
        assert cand == 'C0'
        Xt, yt, mt = stack_j(tr); Xv, yv, mv = stack_j(va); wt = c0_weights(tr); mu = 0.0
    else:
        Xt, yt, mt = P.joint_input(tr, role), tr['y'], tr['mask']
        Xv, yv, mv = P.joint_input(va, role), va['y'], va['mask']
        mu = P.MU[role]
        wt = c3_weights(tr['can_act'][:, 1], _chip_bad(out, 'C2', 0, seed, tr), _chip_bad(out, 'C2', 2, seed, tr)) \
            if cand == 'C3' else role_weights(tr, role)
        if cand == 'C3':
            assert role == 1
    p0 = pickle.load(open(_pp(out, tname('C0', 'J', seed)), 'rb')) if cand in ('C2', 'C3') else None
    model = init_model(Xt.shape[1], size, seed, p0)
    vacc, fz, ep = model.fit(Xt, yt, mt, Xv, yv, mv, epochs, lr=lr, log=lambda s: None, w=wt, mu=mu, keep_params=True)
    cnt = T.hard_counts(model, fz, Xv).astype(np.int64); nv = len(va['y'])
    if joint:
        ca_all = np.concatenate([va['can_act'][:, g] for g in range(3)]).astype(bool)
        parts = [P._score(cnt[g * nv:(g + 1) * nv], va['mask'], va['y'], va['can_act'][:, g].astype(bool)) for g in range(3)]
        top1 = [p['score'] for p in parts]; ll = float(np.mean([p['logloss'] for p in parts]))
        conf_t = T.pick_conf_t(cnt[ca_all], mv[ca_all], yv[ca_all]); roles = (0, 1, 2)
    else:
        ca = va['can_act'][:, role].astype(bool); s = P._score(cnt, mv, yv, ca)
        top1 = [s['score']]; ll = s['logloss']; conf_t = T.pick_conf_t(cnt[ca], mv[ca], yv[ca]); roles = (role,)
    n_in = int(Xt.shape[1]); name = tname(cand, role, seed)
    pickle.dump(dict(params=model.best_params, fz=fz, conf_t=conf_t, n_in=n_in, size=size, epoch=ep, cand=cand,
                     role=role, seed=seed), open(_pp(out, name), 'wb'))
    rec = emit(out, name, cand, role, seed, fz, conf_t, n_in, size, va['names'], tr, va, roles)
    rec.update(val_top1=top1, logloss=ll, epoch=ep, conf_t=conf_t, secs=time.time() - t0, epochs=epochs)
    assert 'test' not in D.READ_LOG and 'test' not in P.READ_LOG, D.READ_LOG
    print(f"  [{name}] val top1 {[round(x, 4) for x in top1]} ll {ll:.4f} gates {rec['gates']} conf_t {conf_t} "
          f"ep {ep} mism {rec['mismatch']} {rec['secs']:.0f}s", flush=True)
    return rec


def emit(out, name, cand, role, seed, fz, conf_t, n_in, size, names, tr, va, roles):
    group, lc = _shape(size)[2], P.legal_cols(names)
    chip = T.compile_net(fz, n_in, group, lc, head='guard', conf_t=conf_t)
    mism = verify(chip, fz, size, n_in, conf_t, roles, tr, va)
    assert mism == 0, (name, mism)
    d = dict(name=name, head='guard', conf_t=list(conf_t), nIn=n_in, nOut=len(chip['outputs']), gates=len(chip['gates']),
             netlist=T.tap02_hex(chip), feature_names=P.input_names(names, 'J'), role=GN(role), depth=D.K if hasattr(D, 'K') else 6,
             lam=LAM, mu=P.MU[role] if role != 'J' else 0.0, size=size, legal_cols=lc, cand=cand, seed=seed)
    assert d['nIn'] == len(d['feature_names'])
    json.dump(d, open(os.path.join(out, f'chip_{name}.json'), 'w'))
    return dict(cand=cand, role=role, seed=seed, gates=len(chip['gates']), mismatch=mism, size=size)


# ---------------------------------------------------------------- phases
def lpt(times, procs=8):
    load = [0.0] * procs
    for t in sorted(times, reverse=True):
        load[load.index(min(load))] += t
    return max(load)


def _runs(out):
    f = os.path.join(out, 'runs.pkl')
    return pickle.load(open(f, 'rb')) if os.path.exists(f) else {}


def run_tasks(tasks, out=OUT, procs=8):
    from multiprocessing import Pool
    os.makedirs(out, exist_ok=True); runs = _runs(out)
    todo = [t for t in tasks if (t['cand'], t['role'], t['seed']) not in runs
            or not os.path.exists(os.path.join(out, f"chip_{tname(t['cand'], t['role'], t['seed'])}.json"))]
    print(f'{len(tasks)} tasks, {len(todo)} to run', flush=True); T0 = time.time()
    if todo:
        with Pool(min(procs, len(todo))) as pool:
            for r in pool.imap_unordered(run, todo):
                runs[(r['cand'], r['role'], r['seed'])] = r
                pickle.dump(runs, open(os.path.join(out, 'runs.pkl'), 'wb'))
    print(f'wall {time.time() - T0:.0f}s', flush=True)
    return runs, time.time() - T0


def wave1(seeds=(1, 2, 3, 4, 5)):
    tasks = [dict(cand='C0', role='J', seed=s) for s in seeds] + [dict(cand='C1', role=g, seed=1) for g in (1, 2, 0)]
    runs, wall = run_tasks(tasks)
    c1 = [runs[('C1', g, 1)]['secs'] for g in (1, 2)]; c0 = [runs[('C0', 'J', s)]['secs'] for s in seeds]
    e_role = np.mean(c1) / EPOCHS['C1']                          # secs per role-chip epoch (L), 8 procs busy
    c2 = e_role * EPOCHS['C2'] + 60
    print(f'wave1 wall {wall:.0f}s; C0 mean {np.mean(c0):.0f}s ({np.mean(c0) / 30:.1f}s/epoch), C1-L mean {np.mean(c1):.0f}s')
    print(f'PROJECTION wave2 (15 C2 runs, 8 procs): ~{lpt([c2] * 15) / 60:.0f} min; wave3 (5 C3 runs): ~{lpt([c2] * 5) / 60:.0f} min',
          flush=True)


def _seeds(a):
    return tuple(int(x) for x in a.split(',')) if a else (1, 2, 3, 4, 5)


def wave2(seeds):
    run_tasks([dict(cand='C2', role=g, seed=s) for s in seeds for g in (1, 2, 0)])


def wave3(seeds):
    run_tasks([dict(cand='C3', role=1, seed=s) for s in seeds])


def export_all(out=OUT):
    """Rebuild + verify + rewrite every chip JSON from saved params, and print the summary table."""
    tr, va = _data(D.OUTDIR); names = va['names']
    print(f"{'name':>10s} {'size':>6s} {'gates':>6s} {'mism':>5s} {'conf_t':>10s}")
    for f in sorted(os.listdir(os.path.join(out, 'params'))):
        p = pickle.load(open(os.path.join(out, 'params', f), 'rb'))
        role = p['role']; name = tname(p['cand'], role, p['seed'])
        r = emit(out, name, p['cand'], role, p['seed'], p['fz'], p['conf_t'], p['n_in'], p['size'], names, tr, va,
                 (0, 1, 2) if role == 'J' else (role,))
        print(f"{name:>10s} {r['size']:>6s} {r['gates']:6d} {r['mismatch']:5d} {str(p['conf_t']):>10s}", flush=True)
    assert 'test' not in D.READ_LOG


if __name__ == '__main__':
    ph = sys.argv[1] if len(sys.argv) > 1 else ''
    arg = sys.argv[2] if len(sys.argv) > 2 else None
    if ph == 'wave1': wave1()
    elif ph == 'wave2': wave2(_seeds(arg))
    elif ph == 'wave3': wave3(_seeds(arg))
    elif ph == 'export': export_all()
    else: sys.exit(__doc__)
