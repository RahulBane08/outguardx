"""Tests for train_g2 (G2c head 'act').  Run from sim/train:  python -I test_train_g2.py
Every test is a named function; the runner prints ok / FAIL per name (mutation runs look at the FAIL names) and exits 1 on any failure."""
import os, sys, json, tempfile, traceback, random
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.dirname(HERE))
import train as T            # noqa: E402
import train_g2 as G         # noqa: E402
import data_r2 as D2         # noqa: E402

GROUP = 4                                                        # crafted chips: counts 0..4 -> margin 0..3 reachable
NIN_C = GROUP * G.C_ACT


# ---------------------------------------------------------------- helpers
def identity_fz(n):
    """One frozen layer whose gates are op 3 ('a'): signal i = input i, so a class count = popcount of its input slice."""
    return [(np.full(n, 3), np.arange(n), np.arange(n))]


def crafted_model(group=GROUP):
    return G.LGNAct(group * G.C_ACT, 1, 8, group, 2, 0)


def counts_to_bits(counts, group=GROUP):
    x = np.zeros(group * G.C_ACT, np.uint8)
    for c, k in enumerate(counts):
        x[c * group:c * group + k] = 1
    return x


def expect(counts, conf_t, legal=None):
    """Independent plain-python rule: key = count (+128 if legal), top = lowest class with the max key, second = lowest class != top with the max key."""
    key = [k + (128 if legal is not None and legal[c] else 0) for c, k in enumerate(counts)]
    top = min(c for c in range(len(key)) if key[c] == max(key))
    rest = [c for c in range(len(key)) if c != top]
    sec = min(c for c in rest if key[c] == max(key[r] for r in rest))
    diff = counts[top] - counts[sec]
    return top, sum(diff >= t for t in conf_t)


def crafted_chip(conf_t=(1, 2, 3), legal_cols=None):
    m = crafted_model()
    fz = identity_fz(NIN_C)
    return m, fz, G.compile_act(fz, NIN_C, GROUP, conf_t, legal_cols)


def toy_labeled(n, n_in, seed, split='train', classes=G.C_ACT):
    rng = np.random.default_rng(seed)
    X = rng.integers(0, 2, (n, n_in)).astype(np.uint8)
    y = (X[:, :4] @ np.array([1, 2, 4, 8]) % classes).astype(np.int64)
    gain = rng.normal(0, 0.1, (n, G.C_ACT)); gain[:, 0] = 0
    return G.Labeled(split, X, y, gain, np.array([f'toy#{i // 5}' for i in range(n)]))


# ---------------------------------------------------------------- tests
def test_a_copy_fidelity():
    """LGNAct == T.LGN except the last layer (11 groups): same seed -> identical earlier layers; counts() is (n, 11)."""
    a = T.LGN(30, 3, 20, 5, 3, 7); b = G.LGNAct(30, 3, 20, 5, 3, 7)
    for k in ('Ca', 'Cb', 'w', 'ca', 'cb'):
        assert (a.layers[0][k] == b.layers[0][k]).all() and (a.layers[1][k] == b.layers[1][k]).all(), k
    assert len(b.layers[2]['Ca']) == 5 * G.C_ACT and len(a.layers[2]['Ca']) == 5 * T.C
    out, _ = b.forward(np.random.default_rng(0).integers(0, 2, (6, 30)).astype(np.float32), hard=True)
    assert b.counts(out).shape == (6, G.C_ACT)


def test_b_roundtrip_all_64_words():
    """Identity netlist emits every 6-bit word; decode_packed gives act = w & 15, conf = w >> 4 for all 64; acts 11..15 are no-target for every conf."""
    import g2_target as GT
    from hive3 import G2
    net = T.Net(6)
    gates, final = G._finalize(net, [2 + i for i in range(6)], 6)
    chip = dict(n_in=6, gates=gates, outputs=final)
    x = ((np.arange(64)[:, None] >> np.arange(6)) & 1).astype(np.uint8)
    words = T.simulate(chip, x)
    assert (words == np.arange(64)).all()
    st = {'stun': [False, False, False]}; view = {'thr': 2}
    for w in range(64):
        act, conf = GT.decode_packed(int(words[w]))
        assert (act, conf) == (w & 15, w >> 4)
        tgt = GT.target_of(None, st, view, (act, conf))
        if act >= 11 or act == 0 or conf < 2:
            assert tgt is None, (act, conf)
        else:
            assert tgt == act - 1, (act, conf, tgt)


def test_c_crafted_all_acts_and_margins():
    """Counts crafted so class `a` wins with margin m over class (a+3)%11: the chip's word decodes to (a, conf = #{t<=m}); incl. ties and every act 0..10."""
    m, fz, chip = crafted_chip()
    seen = set()
    for a in range(G.C_ACT):
        for margin in range(0, 4):
            for other in ((a + 3) % G.C_ACT, (a + 7) % G.C_ACT):
                counts = [0] * G.C_ACT
                counts[a] = 4; counts[other] = 4 - margin
                top, conf = expect(counts, (1, 2, 3))
                w = int(T.simulate(chip, counts_to_bits(counts)[None])[0])
                assert (w & 15, w >> 4) == (top, conf), (counts, w, top, conf)
                if margin > 0:
                    assert top == a
                seen.add((top, conf))
    assert {a for a, _ in seen} == set(range(G.C_ACT)) and {c for _, c in seen} == {0, 1, 2, 3}
    assert all(a <= 10 for a, _ in seen)


def test_c2_never_emits_invalid_act():
    """Random counts over 5000 vectors: act <= 10 always (classes 11..15 do not exist in the tournament)."""
    m, fz, chip = crafted_chip()
    rng = np.random.default_rng(3)
    X = rng.integers(0, 2, (5000, NIN_C)).astype(np.uint8)
    w = T.simulate(chip, X)
    assert ((w & 15) <= 10).all() and (w >> 4 <= 3).all()
    cnt = X.reshape(5000, G.C_ACT, GROUP).sum(2)
    for i in range(0, 5000, 50):
        assert (int(w[i] & 15), int(w[i] >> 4)) == expect(list(cnt[i]), (1, 2, 3))


def test_d_netlist_equals_float_model():
    """Trained toy net (1 epoch): netlist word == numpy reference on every train and val row, for two conf_t."""
    tr = toy_labeled(600, 40, 1); va = toy_labeled(200, 40, 2, 'smoke_val')
    model = G.init_model(40, 3, 24, 5, 3, 0)
    score, fz, ep = model.fit(tr, va, 2, log=lambda s: None)
    for conf_t in ((1, 2, 3), (2, 4, 8), (1, 1, 2)):          # (1,1,2) = what pick_conf yields for t2 = 1
        chip = G.compile_act(fz, 40, 5, conf_t)
        assert G.verify_act(chip, model, fz, conf_t, [tr, va]) == 0
        assert (T.simulate(chip, tr.X) & 15).max() <= 10


def test_d2_legal_bit_masks_class():
    """With legal_cols, a class whose input legal bit is 0 can never be top even if its count is the largest (toy: 11 legal columns appended)."""
    legal_cols = list(range(NIN_C, NIN_C + G.C_ACT))
    m = G.LGNAct(NIN_C + G.C_ACT, 1, 8, GROUP, 2, 0)
    fz = identity_fz(NIN_C)
    fz = [(np.concatenate([fz[0][0], np.full(0, 3)]), fz[0][1], fz[0][2])]
    chip = G.compile_act(fz, NIN_C + G.C_ACT, GROUP, (1, 2, 3), legal_cols)
    counts = [0] * G.C_ACT; counts[4] = 4; counts[6] = 3; counts[9] = 1
    for legal in ([1] * 11, [1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1], [1, 1, 1, 1, 0, 1, 0, 1, 1, 0, 1]):
        x = np.concatenate([counts_to_bits(counts), np.array(legal, np.uint8)])
        w = int(T.simulate(chip, x[None])[0])
        top, conf = expect(counts, (1, 2, 3), legal)
        assert (w & 15, w >> 4) == (top, conf), (legal, w, top, conf)
    assert expect(counts, (1, 2, 3), [1, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1])[0] == 6      # class 4 is masked, so class 6 wins


def test_e_gate_cap():
    """compile_act raises when the netlist is over the cap; the real cap is 4100; check_cap is an exact '>' (cap itself is allowed)."""
    m = crafted_model(); fz = identity_fz(NIN_C)
    n = len(G.compile_act(fz, NIN_C, GROUP, (1, 2, 3))['gates'])
    assert G.GATE_CAP == 4100 and n < G.GATE_CAP
    G.compile_act(fz, NIN_C, GROUP, (1, 2, 3), cap=n)                      # exactly at the cap: allowed
    try:
        G.compile_act(fz, NIN_C, GROUP, (1, 2, 3), cap=n - 1)
    except ValueError as e:
        assert 'cap' in str(e)
    else:
        raise AssertionError('over-cap chip was built')
    try:
        tr = toy_labeled(100, 40, 1); va = toy_labeled(50, 40, 2, 'smoke_val')
        model = G.init_model(40, 2, 24, 5, 3, 0); _, fz2, _ = model.fit(tr, va, 1, log=lambda s: None)
        with tempfile.TemporaryDirectory() as d:
            G.emit_act(os.path.join(d, 'c.json'), 'x', model, fz2, 5, (1, 2, 3), ['f%d' % i for i in range(40)], [tr], cap=10)
    except ValueError:
        pass
    else:
        raise AssertionError('emit_act wrote an over-cap chip')


def test_f_conf_threshold_by_hand_on_val_only():
    """Hand numbers: realised gains by margin -> t2 = 3 (totals t1 -0.15, t2 +0.05, t3 +0.10, t4 0.00); all-negative -> never confident (5,5,5);
    a train-tagged container is refused."""
    m = crafted_model(); fz = identity_fz(NIN_C)
    def row(top, top_c, sec, sec_c, gain_top):
        c = [0] * G.C_ACT; c[top] = top_c; c[sec] = sec_c
        g = np.zeros(G.C_ACT); g[top] = gain_top
        return counts_to_bits(c), g
    rows = [row(3, 4, 8, 1, +0.10), row(3, 4, 8, 2, -0.05), row(5, 4, 9, 3, -0.20), row(0, 4, 1, 0, 0.0)]
    X = np.stack([r[0] for r in rows]); gain = np.stack([r[1] for r in rows])
    va = G.Labeled('val', X, np.zeros(4), gain, np.array(['v#0', 'v#1', 'v#2', 'v#3']))
    assert G.pick_conf_t_act(m, fz, va) == (1, 3, 6)                       # margin 3 wins: t1 = 3 // 2 = 1, t3 = 6
    gain2 = gain.copy(); gain2[0, 3] = -0.10
    va2 = G.Labeled('smoke_val', X, np.zeros(4), gain2, va.cid)
    assert G.pick_conf_t_act(m, fz, va2) == (5, 5, 5)                      # cmax = 4: no margin has a positive total -> never confident
    tr = G.Labeled('train', X, np.zeros(4), gain, va.cid)
    try:
        G.pick_conf_t_act(m, fz, tr)
    except ValueError:
        pass
    else:
        raise AssertionError('conf threshold was picked on a train container')
    # a never-confident chip really emits conf 0 for every margin
    chip = G.compile_act(fz, NIN_C, GROUP, (5, 5, 5))
    w = T.simulate(chip, X)
    assert (w >> 4 == 0).all()


def test_g_chase_weighting_declared():
    y = np.array([0, 0, 3, 10, 0])
    assert G.CHASE_W == 0.25 and chase_list(y) == [0.25, 0.25, 1.0, 1.0, 0.25]
    assert 'CHASE_W = 0.25' in open(os.path.join(HERE, 'train_g2.py')).read().split('"""')[1]      # declared in the header text


def chase_list(y):
    return [float(v) for v in G.chase_weights(y)]


def test_h_leak_guards():
    """Loader refuses test / holdout / foreign rows / wrong manifest; fit refuses val as training data and train as checkpoint data; READ_LOG never shows test."""
    for bad in ('test', 'holdout', 'final', ''):
        try:
            G.load_split('/nonexistent', bad)
        except ValueError:
            pass
        else:
            raise AssertionError(bad)
        try:
            G.Labeled(bad, np.zeros((0, 3), np.uint8), [], np.zeros((0, 11)), [])
        except ValueError:
            pass
        else:
            raise AssertionError(bad)
    man = json.load(open(os.path.join(D2.OUTDIR, 'manifest.json')))['splits']
    tr_ids, va_ids = man['train']['career_ids'], man['val']['career_ids']
    def write(d, cids, split='train', seed=D2.CORPUS_SEED):
        json.dump(dict(corpus_seed=seed, split=split), open(os.path.join(d, 'manifest.json'), 'w'))
        with open(os.path.join(d, 'shard-000.jsonl'), 'w') as f:
            for c in cids:
                f.write(json.dumps(dict(cid=c, label=0, gain=[0.0] * 11, inputs='01' * 109 + '1')) + '\n')
    before = len(G.READ_LOG)
    with tempfile.TemporaryDirectory() as d:
        write(d, tr_ids[:3]); got = G.load_split(d, 'train')
        assert got.split == 'train' and len(got) == 3 and G.READ_LOG[before:] == ['train']
        for args, why in ((('val',), 'val manifest on train run'), ):
            try:
                G.load_split(d, 'val')
            except ValueError:
                pass
            else:
                raise AssertionError(why)
        write(d, tr_ids[:2] + [va_ids[0]])                                  # a val career inside a train shard
        try:
            G.load_split(d, 'train')
        except ValueError:
            pass
        else:
            raise AssertionError('foreign (val) row accepted as train')
        write(d, tr_ids[:2], seed=20261125)                                 # holdout corpus seed
        try:
            G.load_split(d, 'train')
        except ValueError:
            pass
        else:
            raise AssertionError('holdout corpus seed accepted')
        write(d, va_ids[:2], split='val'); gv = G.load_split(d, 'val'); assert gv.split == 'val'
    assert G.READ_LOG[before:] == ['train', 'val'] and 'test' not in G.READ_LOG and 'holdout' not in G.READ_LOG
    tr = toy_labeled(80, 40, 1); va = toy_labeled(40, 40, 2, 'val')
    model = G.init_model(40, 2, 16, 4, 3, 0)
    for a, b in ((va, va), (tr, tr), (va, tr)):
        try:
            model.fit(a, b, 1, log=lambda s: None)
        except ValueError:
            pass
        else:
            raise AssertionError('fit accepted a wrongly tagged container')
    model.fit(tr, va, 1, log=lambda s: None)                                # the allowed pair works


def test_i_val_never_trains():
    """Changing the validation labels cannot change the gradient path: same seed + same train data, different val data -> identical continuous params after 1 epoch."""
    tr = toy_labeled(300, 40, 1)
    outs = []
    for vs in (2, 3):
        va = toy_labeled(100, 40, vs, 'smoke_val')
        m = G.init_model(40, 2, 16, 4, 3, 5); m.fit(tr, va, 1, log=lambda s: None, keep_params=False)
        outs.append([L['w'].copy() for L in m.layers])
    assert all((a == b).all() for a, b in zip(*outs))


def test_j_chipsg2l_200_rows():
    """Emitted chip JSON -> load_act_chip -> ChipsG2L.g2_action on live states == simulate() of the in-memory netlist on the same live_bits(g=1) vector, 200 rows."""
    import g2_target as GT, g2_label as GL, brain_m3l as B, eval_r2 as R, brain_p4 as BP, hive3
    from hive3 import G2
    names = json.load(open(os.path.join(HERE, 'results_r2', 'chip_C3_G2_s2.json')))['feature_names']
    tr = toy_labeled(500, 219, 1); va = toy_labeled(100, 219, 2, 'smoke_val')
    model = G.init_model(219, 3, 40, 6, 4, 0)
    score, fz, ep = model.fit(tr, va, 2, log=lambda s: None)
    conf_t = (1, 2, 3)
    with tempfile.TemporaryDirectory() as d:
        p = os.path.join(d, 'act.json')
        chip, mism = G.emit_act(p, 'toy', model, fz, 6, conf_t, names, [tr, va])
        loaded = G.load_act_chip(p)
    assert mism == 0 and loaded['gates'] == chip['gates'] and loaded['outputs'] == chip['outputs']
    chips = list(R.chipset('C3', 2)); chips[1] = loaded
    brain = GT.ChipsG2L(chips, lambda bits: B.eval_chip(loaded, bits))
    ids = GL.train_ids(); rows = []; words = set()

    def provider(M, st, nb, cs, P, br, view, mode, shown):
        bits = br.live_bits(M, st, nb, cs, hive3.briefing(M, st, nb, P), P, G2)
        assert len(bits) == 219
        w = int(T.simulate(chip, np.array([bits], np.uint8))[0])
        act_conf = GT.learned(M, st, nb, cs, P, br, view, mode, shown)
        assert act_conf == GT.decode_packed(w), (act_conf, w)
        rows.append(w); words.add(w)
        return act_conf
    i = 0
    while len(rows) < 200:
        seed, ml = GL.career_args(i, ids[i]); t = ids[i].rsplit('#', 1)[0]
        GT.play_career_g2(ids[i], t, brain, ml[:3], 'casual', D2, seed=seed, nruns=3, nbmode='mode', forget=dict(GL.FADE_V4), provider=provider)
        i += 1
    assert len(rows) >= 200 and len(words) >= 2, len(words)                 # the check is not a constant word


def test_k_labels_rows_roundtrip():
    """from_rows parses the g2_label row format (219-char inputs string, gain list over 11 acts)."""
    rows = [dict(cid='aware#1', label=2, gain=[0.0, 0.0, 0.3] + [0.0] * 8, inputs='1' * 219),
            dict(cid='aware#1', label=0, gain=[0.0] * 11, inputs='0' * 219)]
    d = G.from_rows(rows, 'train')
    assert d.X.shape == (2, 219) and d.X[0].all() and not d.X[1].any() and d.y.tolist() == [2, 0] and d.gain[0, 2] == 0.3


def test_l_never_confident_above_max_possible_margin():
    """Codex r86 probe: val has one class-1 row at margin 1 with gain -0.1 (no positive margin).  Unseen rows at margin 2 and at the max possible margin (GROUP)
    must emit conf 0 (target None); the threshold is group + 1, not the largest margin seen in val."""
    import g2_target as GT
    m = crafted_model(); fz = identity_fz(NIN_C)
    c = [0] * G.C_ACT; c[1] = 2; c[2] = 1                                  # top class 1, margin 1
    g = np.zeros(G.C_ACT); g[1] = -0.1
    va = G.Labeled('val', counts_to_bits(c)[None], np.zeros(1), g[None], np.array(['v#0']))
    conf_t = G.pick_conf_t_act(m, fz, va)
    assert conf_t == (GROUP + 1,) * 3, conf_t
    chip = G.compile_act(fz, NIN_C, GROUP, conf_t)
    for top_c, sec_c in ((2, 0), (3, 0), (GROUP, 0)):                      # margins 2, 3 and the maximum possible
        c = [0] * G.C_ACT; c[1] = top_c; c[2] = sec_c
        w = int(T.simulate(chip, counts_to_bits(c)[None])[0])
        assert w >> 4 == 0 and GT.decode_packed(w)[1] == 0, (top_c, w)
        assert w & 15 == 1                                                 # the act code is still class 1 (conf 0 is what blocks the target)
    # the found branch stays encodable: margin-4 winner -> (2,4,8): 2*best_t = 8 > max margin, compiles, conf thermometer works
    chip2 = G.compile_act(fz, NIN_C, GROUP, (2, 4, 8))
    c = [0] * G.C_ACT; c[1] = 4
    assert int(T.simulate(chip2, counts_to_bits(c)[None])[0]) >> 4 == 2


def test_m_checkpoint_only_among_cap_compliant():
    """Two epochs: epoch 0 scores higher but compiles to 4,101 gates, epoch 1 scores lower at 4,100 -> epoch 1 is kept.  All over cap -> raise."""
    tr = toy_labeled(300, 40, 1); va = toy_labeled(100, 40, 2, 'smoke_val')
    va.gain[:, 1:] = 0.5                                                   # act 1.. all pay; act 0 (chase) pays 0
    calls = {'n': 0}
    orig_pred, orig_gates = G.predict_act, G.epoch_gates
    def fake_pred(model, fz, X, leg):                                      # epoch 0 -> act 1 (score 0.5), epoch 1 -> chase (score 0.0)
        k = calls['n']; calls['n'] += 1
        return np.full(len(X), 1 if k == 0 else 0)
    try:
        G.predict_act = fake_pred
        for gates, want in (([4101, 4100], 1), ([4100, 4100], 0)):
            seq = iter(gates); calls['n'] = 0
            G.epoch_gates = lambda model, fz, v, leg_cols=None: next(seq)
            model = G.init_model(40, 2, 24, 5, 3, 0)
            score, fz, ep = model.fit(tr, va, 2, log=lambda s: None)
            assert ep == want, (gates, ep)
        assert score == 0.5                                                # both compliant: higher score (epoch 0) wins
        seq = iter([4101, 4102]); calls['n'] = 0
        G.epoch_gates = lambda model, fz, v, leg_cols=None: next(seq)
        try:
            G.init_model(40, 2, 24, 5, 3, 0).fit(tr, va, 2, log=lambda s: None)
        except ValueError:
            pass
        else:
            raise AssertionError('an over-cap-only run returned a checkpoint')
    finally:
        G.predict_act, G.epoch_gates = orig_pred, orig_gates


def test_n_smoke_rows_must_be_train_careers():
    """Rows read from a file are checked against the manifest train list; a val-career row -> raise; train rows pass."""
    man = json.load(open(os.path.join(D2.OUTDIR, 'manifest.json')))
    tid = man['splits']['train']['career_ids'][0]; vid = man['splits']['val']['career_ids'][0]
    ok = dict(cid=tid, label=0, gain=[0.0] * 11, inputs='0' * 219)
    assert G.check_train_rows([ok]) == [ok]
    try:
        G.check_train_rows([ok, dict(ok, cid=vid)])
    except ValueError:
        pass
    else:
        raise AssertionError('a val-career row passed the smoke guard')
    with tempfile.TemporaryDirectory() as d:                               # and the smoke entry point itself refuses before training
        p = os.path.join(d, 'r.jsonl'); open(p, 'w').write(json.dumps(dict(ok, cid=vid)) + '\n')
        try:
            G.smoke(p, d)
        except ValueError:
            pass
        else:
            raise AssertionError('smoke accepted a val row')
    with tempfile.TemporaryDirectory() as d:                               # a manifest whose own corpus_seed is not 20261120 is refused even for a train id (Codex r87)
        for bad_seed in (20261125, 20261121, None):
            mp = os.path.join(d, 'm.json'); json.dump(dict(man, corpus_seed=bad_seed), open(mp, 'w'))
            try:
                G.check_train_rows([ok], mp)
            except ValueError:
                pass
            else:
                raise AssertionError(f'manifest with corpus_seed {bad_seed} was trusted')
        mp = os.path.join(d, 'm.json'); json.dump(man, open(mp, 'w'))
        assert G.check_train_rows([ok], mp) == [ok]                        # the real seed still passes


TESTS = [v for k, v in sorted(globals().items()) if k.startswith('test_')]

if __name__ == '__main__':
    bad = 0
    for t in TESTS:
        try:
            t(); print('ok  ', t.__name__, flush=True)
        except Exception:
            bad += 1; print('FAIL', t.__name__, flush=True); traceback.print_exc(limit=3)
    print('RESULT', 'RED' if bad else 'GREEN', f'{len(TESTS) - bad}/{len(TESTS)}')
    sys.exit(1 if bad else 0)
