"""Tests for train_r2 / LGN params. Run: python -I test_train_r2.py [train_r2 dir]   (smoke on a tiny subsample, M3-S, scratch dir)"""
import os, sys, json, tempfile, builtins, pickle
import numpy as np
HERE = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import train as T       # noqa: E402
import train_r2 as R    # noqa: E402
import data_r2 as D     # noqa: E402
import test_train_p4 as TP   # noqa: E402  (toy)
ok = lambda s: print('ok  ', s, flush=True)

# (a) fine-tune from params reproduces the source net's hard predictions before any step
X, y, mask = TP.toy(600, 20)
src = T.LGN(20, 3, 32, 8, 3, 1)
best = src.fit(X, y, mask, X, y, mask, 3, log=lambda s: None, keep_params=True)
p0 = dict(params=src.best_params)
new = R.T.LGN.from_params(20, 3, 32, 8, 3, 99, src.best_params)          # different seed: init must NOT matter
fz = new.freeze()
assert all((a[0] == b[0]).all() and (a[1] == b[1]).all() and (a[2] == b[2]).all() for a, b in zip(fz, best[1]))
assert (T.predict_frozen(new, fz, X, mask) == T.predict_frozen(src, best[1], X, mask)).all()
rnd = T.LGN(20, 3, 32, 8, 3, 99)
assert not (T.predict_frozen(rnd, rnd.freeze(), X, mask) == T.predict_frozen(src, best[1], X, mask)).all()
assert all(not L[k].any() for L in new.layers for k in ('mw', 'vw', 'mca', 'vca', 'mcb', 'vcb'))
ok('(a) from_params reproduces source hard predictions, moments reset, random init differs')
# R.init_model is what run() uses for C2
m2 = R.init_model(20, 'M3-S', 5, None)
pp = dict(params=m2.get_params()); m3 = R.init_model(20, 'M3-S', 77, pp)
assert all((a[0] == b[0]).all() and (a[1] == b[1]).all() for a, b in zip(m2.freeze(), m3.freeze()))
ok('(a2) R.init_model(p0) == p0 net regardless of seed')

# (b) C3 weights on a hand-built case: G1 bad,G3 bad / G1 bad,G3 ok / G1 ok,G3 bad / both ok; can_act1 = 1,0,1,0
ca1 = np.array([1, 0, 1, 0]); b1 = np.array([1, 1, 0, 0], bool); b3 = np.array([1, 0, 1, 0], bool)
w = R.c3_weights(ca1, b1, b3)
assert w.tolist() == [1 + 3 + 2, 1, 1 + 3, 1], w
ok('(b) c3_weights = 1 + 3*can_act + 2*(bad1 AND bad3)')
# bad_rows: counts (A,R,S,H), conf_t (1,2,3); all legal
cnt = np.array([[5, 1, 0, 0],      # top A diff 4 -> conf 3, y=A  -> good
                [5, 4, 0, 0],      # diff 1 -> conf 1 (<2)        -> bad (not confident)
                [5, 1, 0, 0],      # confident but y=R            -> bad (wrong)
                [2, 2, 2, 2]])     # tie -> A, diff 0 conf 0      -> bad
yy = np.array([0, 0, 1, 0]); assert R.bad_rows(cnt, np.full(4, 15), yy, (1, 2, 3)).tolist() == [False, True, True, True]
ok('(b2) bad_rows = wrong OR conf<2 under the deployed guard head')
# alert>=2 lowers the threshold to 1 (row 1 becomes confident); a stunned guard is never confident (row 0 becomes bad)
assert R.bad_rows(cnt, np.full(4, 15), yy, (1, 2, 3), alert2=[0, 1, 0, 0], stun=[1, 0, 0, 0]).tolist() == [True, False, True, True]
import hive3
assert R.CONF_OK == hive3.DEFAULT['thr']
ok('(b3) bad_rows follows the deployed rule: alert>=2 -> thr 1, stunned -> not confident')

# (c) train path never opens test.pkl
opened = []; _open = builtins.open
builtins.open = lambda f, *a, **k: (opened.append(str(f)), _open(f, *a, **k))[1]
try:
    R._CACHE.clear(); R._data(D.OUTDIR, 200)
finally:
    builtins.open = _open
assert opened and not any(p.endswith('test.pkl') for p in opened), opened
assert 'test' not in D.READ_LOG
try:
    D.load_r2('test'); raise SystemExit('FAIL: load_r2(test) allowed')
except ValueError:
    pass
ok(f'(c) loader opened {[os.path.basename(p) for p in opened]}, never test.pkl')

# (d) smoke end-to-end C0/C1/C2/C3 in a scratch dir
opened.clear(); builtins.open = lambda f, *a, **k: (opened.append(str(f)), _open(f, *a, **k))[1]
out = tempfile.mkdtemp(prefix='r2smoke_')
try:
    base = dict(out=out, limit=300, size='M3-S', epochs=1)
    r0 = R.run(dict(base, cand='C0', role='J', seed=1))
    for g in (0, 1, 2):
        R.run(dict(base, cand='C1', role=g, seed=1))
        R.run(dict(base, cand='C2', role=g, seed=1))
    R.run(dict(base, cand='C3', role=1, seed=1))
finally:
    builtins.open = _open
for cand, g in [('C0', 'J'), ('C1', 'G1'), ('C1', 'G2'), ('C1', 'G3'), ('C2', 'G1'), ('C2', 'G2'), ('C2', 'G3'), ('C3', 'G2')]:
    j = json.load(open(os.path.join(out, f'chip_{cand}_{g}_s1.json')))
    assert j['gates'] > 0 and j['nIn'] == len(j['feature_names']), (cand, g)
    assert j['nIn'] == len(json.load(open(os.path.join(out, 'chip_C0_J_s1.json')))['feature_names']), 'same joint layout'
assert not any(p.endswith('test.pkl') for p in opened) and 'test' not in D.READ_LOG
ok(f'(d) smoke C0,C1x3,C2x3,C3 -> verified chip JSONs (mismatch 0 asserted in run) in {out}')
print('ALL PASS')
