"""Tests for the trained-predictor benchmark. Run: python -I test_train.py [DATADIR]

1. the career split has no leakage (no career id, and no decision, in two splits);
2. the featurizer's replay of the guards' notebooks equals the game's (sim) and the logged ones (real);
3. compiled NAND netlist == numpy model on every vector (a tiny net trained here, plus every saved
   model in DATADIR if given);
4. mutation: rewiring one 2-input gate of the netlist makes the comparison report mismatches > 0;
5. guard-slot (top/second/conf, 6 bits) and planner-score adapters == numpy reference, + mutation;
6. simulated careers use no decay between runs (deployed hive3-nodecay).
"""
import os, sys, pickle, tempfile
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import data as D       # noqa: E402
import train as T      # noqa: E402

FAILS = []


def check(cond, msg):
    print(('ok   ' if cond else 'FAIL ') + msg)
    if not cond:
        FAILS.append(msg)


def mismatches(chip, model, fz, X, mask):
    return int((T.simulate(chip, X) != T.predict_frozen(model, fz, X, mask)).sum())


def last_output_driver(chip):
    """Index of the 2-input gate (a != b) that drives the move-index LSB: outputs are NOT(NOT(x)),
    so walk back from the output through the two inverters to x, the last MUX's NAND."""
    n_in = chip['n_in']
    s = chip['outputs'][0]
    for _ in range(3):
        i = s - 2 - n_in
        a, b = chip['gates'][i]
        if a != b:
            return i
        s = a
    raise AssertionError('no 2-input driver found')


def mutate(chip, i):
    g = list(chip['gates']); a, b = g[i]
    assert a != b
    g[i] = (a, a)                       # NAND(a,b) -> NAND(a,a): drop input b
    return dict(chip, gates=g)


def main():
    careers = D.sim_corpus(10, seed=99, procs=4)
    sp = D.split_careers(careers)
    ids = {k: {c['id'] for c in v} for k, v in sp.items()}
    check(not (ids['train'] & ids['val']) and not (ids['train'] & ids['test']) and not (ids['val'] & ids['test']),
          'no career id in two splits')
    check(sum(len(v) for v in ids.values()) == len(careers), 'every career in exactly one split')
    st = {k: D.stack(v) for k, v in sp.items()}
    check(not (set(st['train']['cid']) & set(st['test']['cid'])), 'no decision of a test career in train')
    check(all(st[k]['nb_ok'].all() for k in st), 'featurizer notebook replay == game notebooks (sim)')
    for k in st:
        check(set(st[k]['ctype']) == set(D.TYPES), f'{k}: all {len(D.TYPES)} player types present')
    real = D.stack(D.real_corpus())
    check(real['nb_ok'].all(), 'featurizer notebook replay == logged notebooks_before (real hive3 logs)')
    check(bool((((real['mask'] >> real['y']) & 1) == 1).all()), 'every real label is legal under its logged mask')
    # deterministic split leak test that must FAIL when leakage is injected
    bad = dict(sp); bad['test'] = sp['test'] + sp['train'][:1]
    leak = {c['id'] for c in bad['train']} & {c['id'] for c in bad['test']}
    check(len(leak) == 1, 'leak detector catches an injected leaked career')

    # tiny trained net -> compile -> compare
    X = st['train']['F'].astype(np.float32)
    model = T.LGN(X.shape[1], 2, 48, 6, 8, seed=3)
    _, fz, _ = model.fit(X, st['train']['y'], st['train']['mask'], X, st['train']['y'],
                         st['train']['mask'], epochs=6, log=lambda s: None)
    chip = T.compile_net(fz, X.shape[1], model.group, D.LEGAL_COLS)
    allX = np.concatenate([st[k]['F'] for k in st] + [real['F']]); allM = np.concatenate([st[k]['mask'] for k in st] + [real['mask']])
    mm0 = mismatches(chip, model, fz, allX, allM)
    check(mm0 == 0, f'tiny net: netlist == model on {len(allX)} vectors')
    pred = T.predict_frozen(model, fz, allX, allM)
    check(len(set(pred.tolist())) >= 3, f'tiny net is not constant (predicts {sorted(set(pred.tolist()))})')
    i = last_output_driver(chip)
    mm = mismatches(mutate(chip, i), model, fz, allX, allM)
    check(mm > 0, f'mutation (gate {i} NAND(a,b)->NAND(a,a)) detected: {mm} mismatches')
    rng = np.random.default_rng(0); two = [k for k, (a, b) in enumerate(chip['gates']) if a != b]
    caught = sum(mismatches(mutate(chip, k), model, fz, allX, allM) > 0 for k in rng.choice(two, 30, replace=False))
    print(f'info random single-gate mutations detected: {caught}/30')
    # adapters: guard slot (top, second, conf; 6 bits) and planner scores (4 popcounts)
    for head, ct in (('guard', (1, 2, 4)), ('guard', (2, 3, 5)), ('scores', (1, 2, 3))):
        ch = T.compile_net(fz, X.shape[1], model.group, D.LEGAL_COLS, head=head, conf_t=ct)
        want = T.ref_head(model, fz, allX, allM, head, ct)
        got = T.simulate(ch, allX)
        check(int((got != want).sum()) == 0, f'{head} head conf_t={ct}: netlist ({len(ch["gates"])} gates, '
              f'{len(ch["outputs"])} outputs) == numpy reference on {len(allX)} vectors')
        if head == 'guard':
            top, sec, conf = want & 3, (want >> 2) & 3, want >> 4
            check(bool((top != sec).all()) and len(set(conf.tolist())) >= 3,
                  f'guard head: second != top always, conf takes {sorted(set(conf.tolist()))}')
            check(bool((((allM >> sec) & 1) == 1).all()), 'guard head: second is always a legal move')
        k = len(ch['gates']) - 3          # a 2-input gate just before the output inverters
        while ch['gates'][k][0] == ch['gates'][k][1]:
            k -= 1
        bad = int((T.simulate(mutate(ch, k), allX) != want).sum())
        check(bad > 0, f'{head} head: mutation of gate {k} detected ({bad} mismatches)')
    check(D.DECAY_BETWEEN_RUNS is False and all(c['decay'] is False for c in careers),
          'simulated careers use NO decay between runs (deployed hive3-nodecay)')

    # saved models
    if len(sys.argv) > 1:
        d = sys.argv[1]
        blob = pickle.load(open(os.path.join(d, 'data.pkl'), 'rb'))['data']
        for n in T.CONFIGS:
            if not os.path.exists(os.path.join(d, f'model_{n}.pkl')):
                continue
            info, m = T.load_model(d, n)
            tot = 0; nv = 0
            for k in ('train', 'val', 'test', 'real'):
                Xk = T.inputs(blob[k], info['cfg'][0])
                tot += mismatches(info['chip'], m, info['fz'], Xk, blob[k]['mask']); nv += len(Xk)
            check(tot == 0, f'{n}: netlist ({len(info["chip"]["gates"])} gates) == model on {nv} vectors')
            Xt = T.inputs(blob['test'], info['cfg'][0])
            mm = mismatches(mutate(info['chip'], last_output_driver(info['chip'])), m, info['fz'], Xt, blob['test']['mask'])
            check(mm > 0, f'{n}: output-driver mutation detected ({mm} mismatches on test)')
    # SURE_TARGET calibration: smallest t2 whose validation sure-accuracy >= SURE_TARGET
    # diff d -> (n, n_correct): 2:(20,10) 3:(10,5) 4:(10,7) 5:(10,10); cumulative acc >=2 .64, >=3 .733, >=4 .85
    rows = []
    for dd, n, c in ((2, 20, 10), (3, 10, 5), (4, 10, 7), (5, 10, 10)):
        rows += [(dd, 0 if i < c else 1) for i in range(n)]
    cnt_s = np.zeros((len(rows), 4), dtype=np.int64); cnt_s[:, 0] = [r[0] for r in rows]
    y_s = np.array([r[1] for r in rows]); mask_s = np.full(len(rows), 15)
    want_t2 = next(t for t in range(2, 6) if (cnt_s[:, 0] >= t).any() and (y_s[cnt_s[:, 0] >= t] == 0).mean() >= T.SURE_TARGET)
    got = T.pick_conf_t(cnt_s, mask_s, y_s)
    check(T.SURE_TARGET == 0.75, f'SURE_TARGET is the pre-registered 0.75 (got {T.SURE_TARGET})')
    check(got[1] == want_t2 == 4 and got == (2, 4, 8),
          f'pick_conf_t returns smallest t2 with val sure-acc >= SURE_TARGET: t2=4 expected, got {got}')
    check(T.pick_conf_t(cnt_s, mask_s, y_s, target=0.6)[1] == 2, 'pick_conf_t target=0.6 gives t2=2 (inputs discriminate)')
    if len(sys.argv) > 1:
        import io, contextlib
        with contextlib.redirect_stdout(io.StringIO()):
            res = T.report(sys.argv[1])
        check('PASS' not in res['verdict'], 'verdict has no overall PASS key')
        check('sim_pass' in res['verdict'] and 'real_point_not_lose' in res['verdict'], 'verdict keeps per-leg results')
        check(res['verdict']['note'].startswith('real-data non-inferiority NOT shown;'), 'verdict note says non-inferiority not shown')
    print('ALL PASS' if not FAILS else f'{len(FAILS)} FAILED')
    sys.exit(1 if FAILS else 0)


if __name__ == '__main__':
    main()
