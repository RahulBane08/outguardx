"""M3LBrain tests. Run: <venv>/bin/python -I test_brain_m3l.py <this folder>   (exit 1 on failure)

1. Feature parity: sim careers (data.py generator) replayed using the original hive3 training rules while the brain computes
   features each step == data.featurize F+PF, every decision.
2. Output parity: brain chip outputs == train.simulate on those rows and on blob['real'] rows.
3. Closed-loop smoke: 200 careers, M3LBrain on G2, planners hive3/hive5: no assert, tops legal, G1/G3 == M0.
4. Unit: confident threshold (2, or 1 when alert >= 2).
"""
import os, sys, pickle, random
HERE = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import ref, hive3, hive6, maps
import data as D
import train as T
import brain_m3l as B
from hive6 import M0, G1, G2, G3

BLOB = os.environ.get('OUTGUARDX_DATA_PKL') or (sys.argv[2] if len(sys.argv) > 2 else None)
HAVE_BLOB = BLOB is not None and os.path.exists(BLOB)
FAILS = []; OLD2 = []
def check(cond, msg):
    print(('ok   ' if cond else 'FAIL ') + msg)
    if not cond: FAILS.append(msg)

M, P = maps.HOUSE, hive3.DEFAULT
chip = B.load_chip()
tchip = dict(n_in=chip['n_in'], gates=chip['gates'], outputs=chip['outputs'])
NAMES = D.FEATURE_NAMES + D.PERSONAL_NAMES
check(NAMES == eval(chip['feature_names']) if isinstance(chip['feature_names'], str) else list(chip['feature_names']) == NAMES,
      'chip feature_names == data.FEATURE_NAMES + PERSONAL_NAMES')
check(len(NAMES) == chip['n_in'] == 186, 'n_in 186')


def replay(ptype, cid, seed, brain):
    """Rebuild sim_career(ptype,cid,seed) using the original hive3 training rules; return (career, brain rows, [chip outs])."""
    career = D.sim_career(ptype, cid, seed)
    rows, outs = [], []
    cs = brain.new_state(); nb = hive6.new_nb(); i = 0; run = -1
    for rec in career['recs']:
        if rec['run'] != run:
            run = rec['run']; st = hive6.new_run(M); grng = random.Random(seed * 1000 + run)
        base = hive3.briefing(M, st, nb, P)
        assert (st['room'], st['opening'], st['turn'], st['catches'], st['alert'], tuple(st['pos']),
                tuple(st['stun']), st['hist'], tuple(st['last4'])) == \
               (rec['room'], rec['opening'], rec['turn'], rec['catches'], rec['alert'], rec['pos'], rec['stun'],
                rec['hist'], rec['last']), 'replay diverged from career'
        bits = B.features(M, st, nb, cs, base, P)
        rows.append(bits); OLD2.append(base['second'][G2])
        outs.append(B.eval_chip(chip, bits) if len(bits) == chip['n_in'] else -1)
        cs = brain.learn(M, st, cs, rec['label'])      # M0 plays the game; the M3L brain only observes
        # The historical training corpus used hive3 capture rules. Only the closed-loop
        # checks below use the live rules, which now protect Cell Hold.
        st, nb, _ = hive3.resolve(M, st, nb, rec['label'], grng.getrandbits(256))
        st['last4'] = (*st['last4'], rec['label'])[-4:]
    return career, rows, outs


# ---- 1/2 parity on sim careers
def parity():
    brain = B.M3LBrain(); bad = n = 0; allrows, allouts, allmask = [], [], []
    ti = 0
    for k in range(24):
        t = D.BASE[k % len(D.BASE)] if k % 3 else 'mixture'
        career, rows, outs = replay(t, f'{t}#{k}', 1000 + 31 * k, brain)
        fz = D.featurize(career)
        want = np.concatenate([fz['F'], fz['PF']], 1)
        ok = all(len(r) == want.shape[1] for r in rows)
        n += len(want)
        if not ok or not (np.array(rows, np.uint8) == want).all():
            bad += len(want)
        else:
            allrows.append(want); allouts += outs; allmask.append(fz['mask'])
    return bad, n, allrows, allouts, allmask

bad, n, allrows, allouts, allmask = parity()
check(bad == 0 and n > 500, f'1. feature parity: {n} decisions in 24 careers, {bad} mismatching')
X = np.concatenate(allrows)
sim_out = T.simulate(tchip, X)
check((sim_out == np.array(allouts)).all(), f'2. chip outputs == train.simulate on {len(X)} sim rows')
if HAVE_BLOB:
    blob = pickle.load(open(BLOB, 'rb'))['data']['real']
    Xr = np.concatenate([blob['F'], blob['PF']], 1)
    got = np.array([B.eval_chip(chip, r) for r in Xr])
    check((got == T.simulate(tchip, Xr)).all(), f'2. chip outputs == train.simulate on {len(Xr)} real rows')
    check(len(set(got.tolist())) > 3, 'real rows give varied outputs (discriminating)')
else:
    print('SKIP: data.pkl not given (set OUTGUARDX_DATA_PKL)')

# ---- 3 closed loop
for planner in ('hive3', 'hive5'):
    rng = random.Random(7); nturns = 0; err = None; diffs = 0; chg = 0; sec_bad = 0; sec_new = 0
    try:
        for c in range(200):
            brain = B.M3LBrain(); cs = brain.new_state(); nb = hive6.new_nb()
            for run in range(rng.randint(2, 4)):
                st = hive6.new_run(M)
                while st['status'] == ref.ACTIVE:
                    mk = M.legal_mask(st['room']); L = [m for m in range(4) if (mk >> m) & 1]
                    vb = hive6.briefing(M, st, nb, cs, P, brain); v0 = hive6.briefing(M, st, nb, None, P, M0)
                    assert all((vb['mask'] >> vb['top'][g]) & 1 for g in range(3)), 'illegal top'
                    for g in (G1, G3):
                        for k in ('top', 'second', 'conf', 'confident', 'T'):
                            diffs += vb[k][g] != v0[k][g]
                    chg += vb['top'][G2] != v0['top'][G2] or vb['confident'][G2] != v0['confident'][G2]
                    sec_bad += vb['second'][G2] != (brain.last_out >> 2) & 3
                    sec_new += vb['second'][G2] != v0['second'][G2]
                    st, nb, cs, ev = hive6.resolve(M, st, nb, cs, rng.choice(L), rng.getrandbits(256),
                                                   brain=brain, planner=planner)
                    nturns += 1
    except AssertionError as e:
        err = repr(e)
    check(err is None, f'3. closed loop {planner}: 200 careers, {nturns} turns, no assert ({err})')
    check(diffs == 0, f'3. {planner}: G1/G3 views identical to M0')
    check(chg > 0, f'3. {planner}: chip actually changes G2 view ({chg} decisions)')
    check(sec_bad == 0, f'3. {planner}: view() G2 second == chip second ({sec_bad} wrong)')
    check(sec_new > 0, f'3. {planner}: chip second differs from old second somewhere ({sec_new})')

# ---- 4 unit: threshold rule
P2 = hive3.DEFAULT
check(B.thr_for(P2, 0) == 2 and B.thr_for(P2, 1) == 2, 'thr==2 below alert 2')
check(B.thr_for(P2, 2) == 1 and B.thr_for(P2, 3) == 1, 'thr==1 at alert>=2')
brain = B.M3LBrain()
for alert, conf, stun, want in ((0, 1, False, False), (0, 2, False, True), (2, 1, False, True),
                                (2, 0, False, False), (3, 1, False, True), (3, 3, True, False)):
    out = 0 | (conf << 4)
    top, sec, c, cf = brain.decide(out, alert, stun, P2)
    check(cf is want and c == conf, f'4. alert={alert} conf={conf} stun={stun} -> confident {want}')
st = hive6.new_run(M); st['alert'] = 2
v = brain.view(M, st, hive6.new_nb(), brain.new_state(), hive3.briefing(M, st, hive6.new_nb(), P2), P2)
want = (v['conf'][G2] >= 1) and not st['stun'][G2]
check(v['confident'][G2] == want, '4. view(): confident follows thr at alert 2')

if HAVE_BLOB:
    # ---- 5 decoded (top, second, conf) == train.ref_head('guard') on the same sim + real rows; mutation: old second -> RED
    import json as _json
    _dd = os.path.dirname(BLOB)
    _r, _m = T.load_model(_dd, 'M3-L')
    _ct = tuple(_json.load(open(B.CHIP_PATH))['conf_t'])
    def decoded(outs):
        return np.array([(o & 3, (o >> 2) & 3, (o >> 4) & 3) for o in outs])
    def refdec(Xa, mask):
        o = T.ref_head(_m, _r['fz'], Xa, mask, 'guard', _ct)
        return decoded(o)
    mask_sim = np.concatenate(allmask)
    dec_sim = np.array([(*B.M3LBrain.decide(None, o, 0, False, P)[:3],) for o in sim_out]) if False else decoded(sim_out)
    check((dec_sim == refdec(X, mask_sim)).all(), f'5. decoded (top, second, conf) == ref_head on {len(X)} sim rows')
    dec_real = decoded(got)
    check((dec_real == refdec(Xr, np.array(pickle.load(open(BLOB, 'rb'))['data']['real']['mask']))).all(),
          f'5. decoded (top, second, conf) == ref_head on {len(Xr)} real rows')
    leg2 = [(int(mk) >> int(sc)) & 1 for mk, sc in zip(mask_sim, dec_sim[:, 1])]
    multi = [bin(int(mk)).count('1') >= 2 for mk in mask_sim]
    check(all(l for l, mu in zip(leg2, multi) if mu), '5. second is legal whenever >= 2 legal moves')
    check(all(int(s) != int(t) for s, t in zip(dec_sim[:, 1], dec_sim[:, 0])), '5. second != top')
    old2 = np.array(OLD2)[-0:] if False else None
    # mutation: old counters' second cannot reproduce ref_head second -> comparison goes RED
    mut_old = np.array(OLD2)
    check(len(mut_old) >= len(dec_sim), '5. old seconds collected')
    _sel = [i for i in range(len(dec_sim))]
    _first = len(dec_sim)
    print('INFO sim rows where chip second != old counters second (M0 G2 view, replay):',
          int((np.array(OLD2)[-_first:] != dec_sim[:, 1]).sum()) if len(OLD2) >= _first else 'n/a', 'of', _first)
    check(not (np.array(OLD2)[-_first:] == refdec(X, mask_sim)[:, 1]).all(), '5. MUTATION: old second != ref_head second somewhere (keeping old would be RED)')

print('FAILS:', len(FAILS))
sys.exit(1 if FAILS else 0)
