"""Tests for train_g2 (G2c head 'act').  Run from sim/train:  python -I test_train_g2.py
Every test is a named function; the runner prints ok / FAIL per name (mutation runs look at the FAIL names) and exits 1 on any failure."""
import os, sys, json, tempfile, traceback, random, shutil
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


def write_run(d, cids, split='train', seed=D2.CORPUS_SEED):
    """A consistent label run in d: one shard of len(cids) rows + manifest (corpus_seed, split, rows, shards hashes, dataset_sha256)."""
    import hashlib
    p = os.path.join(d, 'shard-000.jsonl')
    with open(p, 'w') as f:
        for c in cids:
            f.write(json.dumps(dict(cid=c, label=0, gain=[0.0] * 11, inputs='01' * 109 + '1')) + '\n')
    h = hashlib.sha256(open(p, 'rb').read()).hexdigest()
    json.dump(dict(corpus_seed=seed, split=split, rows=len(cids), shards={'shard-000.jsonl': h}, dataset_sha256=hashlib.sha256(h.encode()).hexdigest()),
              open(os.path.join(d, 'manifest.json'), 'w'))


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
        write_run(d, cids, split, seed)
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

_VAL = []


def tiny_val_dir():
    """2 val careers labelled with K=1 through g2_label.run_full(split='val') (cached; temp dir outside the repo)."""
    if not _VAL:
        import g2_label as GL
        d = tempfile.mkdtemp(prefix='g2d-tinyval-')
        GL.run_full(os.path.join(d, 'val'), K=1, procs=1, chunk=1, split='val', limit=2)
        _VAL.append(os.path.join(d, 'val'))
    return _VAL[0]


def raises(fn, exc=ValueError, needle=None):
    try:
        fn()
    except exc as e:
        assert needle is None or needle in str(e), e
        return
    raise AssertionError('did not raise')


def test_o_train_run_guards():
    """train_run refuses: an arch outside the captable; a val dir that is a TRAIN label run; a train dir that is a VAL label run (split is read from each manifest)."""
    with tempfile.TemporaryDirectory() as d:
        raises(lambda: G.train_run('A-ZZ', 1, d, G.TRAIN_LABELS, tiny_val_dir(), 1), ValueError, 'captable')
        raises(lambda: G.train_run('A-S', 1, d, G.TRAIN_LABELS, G.TRAIN_LABELS, 1, 100), ValueError, 'split')          # val_dir holds train labels
        raises(lambda: G.train_run('A-S', 1, d, tiny_val_dir(), tiny_val_dir(), 1, 100), ValueError, 'split')          # train_dir holds val labels
        assert not os.listdir(d), 'a refused run wrote output'
    # the manifest's own split tag is checked independently of the career ids: val-career shards whose manifest says 'train' are refused as val, and vice versa
    import shutil
    with tempfile.TemporaryDirectory() as d2:
        for tag, want in (('train', 'val'), ('val', 'train')):
            dd = os.path.join(d2, tag); shutil.copytree(tiny_val_dir(), dd)
            mp = os.path.join(dd, 'manifest.json'); m = json.load(open(mp)); m['split'] = tag; json.dump(m, open(mp, 'w'))
            raises(lambda: G.load_split(dd, want), ValueError, 'label run is')
        dd = os.path.join(d2, 'ok'); shutil.copytree(tiny_val_dir(), dd)
        assert G.load_split(dd, 'val').split == 'val'


def test_p_train_run_tiny_end_to_end():
    """Tiny real run: train labels (first 400 rows) + 2 val careers, 2 epochs, A-S: chip + run json written, 0 mismatches, READ_LOG exactly train+val, gates <= cap,
    the chip loads via load_act_chip, run json fields match the chip file (sha256, seed, arch), history has 2 epochs."""
    d = tempfile.mkdtemp(prefix='g2d-p-')                                  # kept: test_s reads the chip
    if True:
        r = G.train_run('A-S', 7, d, G.TRAIN_LABELS, tiny_val_dir(), 2, 400, log=lambda s: None)
        assert r['mismatches'] == 0 and r['gates'] <= G.GATE_CAP and r['READ_LOG'] == ['train', 'val'] and r['rows_train'] == 400 and r['rows_val'] > 0
        cp = os.path.join(d, r['chip']); assert G.sha256_file(cp) == r['sha256']
        b = json.load(open(cp)); assert b['seed'] == 7 and b['arch'] == 'A-S' and b['epoch'] == r['epoch'] and b['head'] == 'act'
        assert len(r['history']) == 2 and [h['epoch'] for h in r['history']] == [0, 1] and all(h['within_cap'] for h in r['history'])
        assert json.load(open(os.path.join(d, 'run_A-S_s7.json')))['sha256'] == r['sha256']
        assert G.load_act_chip(cp)['conf_t'] == tuple(r['conf_t'])
        assert set(G.READ_LOG) <= {'train', 'val'}
        CHIPS.append(cp)


CHIPS = []


def test_w_verified_digest_and_brain_cache():
    """Codex r89: (1) the run JSON reports the val digest VERIFIED at load, even if the manifest on disk changes during the fit;
    (2) the ChipsG2L cache is keyed by file content: a rewritten chip file at the same path yields a new brain."""
    src = tiny_val_dir(); d = tempfile.mkdtemp(prefix='g2d-w-'); vd = os.path.join(d, 'val'); shutil.copytree(src, vd)
    mp = os.path.join(vd, 'manifest.json'); orig = json.load(open(mp))['dataset_sha256']; hit = []
    def log(msg):
        if not hit:                                                        # first log line comes from inside the fit, after load_split verified the manifest
            m = json.load(open(mp)); m['dataset_sha256'] = '0' * 64; json.dump(m, open(mp, 'w')); hit.append(1)
    r = G.train_run('A-S', 8, os.path.join(d, 'out'), G.TRAIN_LABELS, vd, 1, 300, log=log)
    assert hit and r['val_dataset_sha256'] == orig != '0' * 64, (r['val_dataset_sha256'], orig)
    cp = os.path.join(d, 'c.json'); shutil.copy(os.path.join(d, 'out', r['chip']), cp)
    b1 = G._g2l_brain(cp)
    assert G._g2l_brain(cp) is b1                                          # same bytes -> cached
    b = json.load(open(cp)); b['conf_t'] = [100, 100, 100]; json.dump(b, open(cp, 'w'))
    assert G._g2l_brain(cp) is not b1                                      # new bytes at the same path -> new brain


def test_q_valesc_refusals():
    """val_jobs: only split 'val' and the round-2 corpus; jobs are val careers at their manifest positions, never train ids; forbidden corpus seeds refused."""
    import g2_label as GL
    for sp in ('test', 'train', 'holdout', None):
        raises(lambda: G.val_jobs('FULL', 3, 1, split=sp), ValueError, 'valesc refuses')
    jobs = G.val_jobs('FULL', 5, 1)
    va = GL.split_ids('val'); tr = set(GL.train_ids())
    assert [j[1] for j in jobs] == va[:5] and not {j[1] for j in jobs} & tr and [j[3] for j in jobs] == [i % 6 for i in range(5)]
    assert [j[4] for j in jobs] == [D2.career_seed(c) for c in va[:5]]
    old = D2.CORPUS_SEED
    try:
        for sd in G.FORBIDDEN_SEEDS:
            D2.CORPUS_SEED = sd
            raises(lambda: G.val_jobs('FULL', 3, 1), ValueError, 'valesc refuses')
    finally:
        D2.CORPUS_SEED = old
    assert G.FORBIDDEN_SEEDS == (20261121, 20261122, 20261125, 20261127)


def test_r_select_seed():
    """Lowest escape wins; ties -> LOWER seed whatever the list order; the lowest escape is NOT the lowest seed in the first case (discriminates)."""
    base = [(1, 50), (2, 40), (3, 40), (4, 90), (5, 40)]
    assert G.select_seed(base) == 2
    assert G.select_seed(base[::-1]) == 2 and G.select_seed([base[i] for i in (2, 4, 0, 1, 3)]) == 2
    assert G.select_seed([(3, 7), (1, 7)]) == 1 and G.select_seed([(5, 3), (1, 9)]) == 5


def test_s_valesc_tiny():
    """valesc on 2 val careers, 1 rep: FULL and a trained chip both play 2 x 12 runs; per-mode runs 8 each; escapes are integers <= runs; selected = that chip's seed;
    FULL's count equals eval_step5.run_career on the same career (reuse proof); the chip path is deterministic (two calls equal)."""
    assert CHIPS, 'needs test_p'
    import eval_step5 as ES, g2_label as GL
    out = G.valesc(CHIPS, 1, 2, 1, log=lambda s: None); out2 = G.valesc(CHIPS, 1, 2, 1, log=lambda s: None)
    assert out == out2
    f = out['full']; c = out['chips'][CHIPS[0]]
    assert f['runs'] == c['runs'] == 24 and 0 <= f['esc'] <= 24 and 0 <= c['esc'] <= 24 and 'selected' not in out
    va = GL.split_ids('val')[:2]; tot = 0
    for i, cid in enumerate(va):
        seed, _ = GL.career_args(i, cid, 'val')
        tot += round(ES.run_career(('C_FULL', ES.CONF_SETTINGS['C_FULL'], cid, cid.rsplit('#', 1)[0], 10 * (i % 6), seed, 1, dict(GL.FADE_V4)))['mean'] * 12)
    assert tot == f['esc'], (tot, f['esc'])


def test_t_valesc_g2l_chip_matters():
    """The G2L path really reads the chip: a hand-crafted chip that is confident about room 0 every turn (act 1, conf 3) changes the escapes of at least one of 6 val careers vs a
    chase-only chip (conf never reached), i.e. valesc is not insensitive to the chip."""
    import g2_label as GL
    names = json.load(open(os.path.join(HERE, 'results_r2', 'chip_C3_G2_s2.json')))['feature_names']
    # two trained chips with opposite label sets: always room 0 (confident) vs chase with a never-confident threshold (group + 1 = 7 > max margin 6).
    tr = toy_labeled(600, 219, 1); tr.y[:] = 1; tr.gain[:, 1] = 1.0
    va = toy_labeled(100, 219, 2, 'smoke_val'); va.y[:] = 1; va.gain[:, 1] = 1.0
    always1 = G.init_model(219, 3, 40, 6, 4, 0); sc, fz, ep = always1.fit(tr, va, 6, log=lambda s: None)
    tr0 = toy_labeled(600, 219, 1); tr0.y[:] = 0
    chase = G.init_model(219, 3, 40, 6, 4, 0); sc0, fz0, ep0 = chase.fit(tr0, va, 6, log=lambda s: None)
    with tempfile.TemporaryDirectory() as d:
        pa = os.path.join(d, 'a.json'); pb = os.path.join(d, 'b.json')
        G.emit_act(pa, 'a', always1, fz, 6, (1, 2, 3), names, [va], seed=1)
        G.emit_act(pb, 'b', chase, fz0, 6, (7, 7, 7), names, [va], seed=2)
        out = G.valesc([pa, pb], 1, 6, 1, log=lambda s: None)
    a, b = out['chips'][pa], out['chips'][pb]
    assert a['esc'] != b['esc'] or a['per_mode'] != b['per_mode'], (a, b)


def test_u_load_split_declared_shards_and_corpus_manifest():
    """Codex r88: undeclared shard / altered shard bytes / wrong row count / edited dataset digest -> refused; a data_r2 manifest of another corpus is not trusted for val either."""
    import shutil
    va_ids = json.load(open(os.path.join(D2.OUTDIR, 'manifest.json')))['splits']['val']['career_ids']
    with tempfile.TemporaryDirectory() as d:
        write_run(d, va_ids[:2], 'val'); assert len(G.load_split(d, 'val')) == 2
        shutil.copy(os.path.join(d, 'shard-000.jsonl'), os.path.join(d, 'shard-001.jsonl'))           # an undeclared shard of valid val rows
        raises(lambda: G.load_split(d, 'val'), ValueError, 'undeclared')
        os.remove(os.path.join(d, 'shard-001.jsonl'))
        with open(os.path.join(d, 'shard-000.jsonl'), 'a') as f:                                       # bytes changed after labelling
            f.write(json.dumps(dict(cid=va_ids[2], label=1, gain=[0.0] * 11, inputs='01' * 109 + '1')) + '\n')
        raises(lambda: G.load_split(d, 'val'), ValueError, 'sha256 differs')
        write_run(d, va_ids[:2], 'val'); mp = os.path.join(d, 'manifest.json'); m = json.load(open(mp))
        m['rows'] = 3; json.dump(m, open(mp, 'w')); raises(lambda: G.load_split(d, 'val'), ValueError, 'manifest declares')
        m['rows'] = 2; m['dataset_sha256'] = '0' * 64; json.dump(m, open(mp, 'w')); raises(lambda: G.load_split(d, 'val'), ValueError, 'dataset_sha256')
        write_run(d, va_ids[:2], 'val')
        bad = json.load(open(os.path.join(D2.OUTDIR, 'manifest.json'))); bad['corpus_seed'] = 20261125
        bp = os.path.join(d, 'corpus.json'); json.dump(bad, open(bp, 'w'))
        raises(lambda: G.corpus_manifest(bp), ValueError, 'not the round-2 corpus')
        old = G.D2.OUTDIR
        os.makedirs(os.path.join(d, 'c')); json.dump(bad, open(os.path.join(d, 'c', 'manifest.json'), 'w'))
        try:
            G.D2.OUTDIR = os.path.join(d, 'c')
            raises(lambda: G.load_split(d, 'val'), ValueError, 'not the round-2 corpus')
        finally:
            G.D2.OUTDIR = old


def test_v_cap_intake_and_selection_rules():
    """Codex r88: an over-cap chip is refused at load_act_chip; valesc selects only for seeds {1..5} of one arch on the full val population; archscreen ties -> fewer gates then name."""
    assert CHIPS, 'needs test_p'
    b = json.load(open(CHIPS[0]))
    with tempfile.TemporaryDirectory() as d:
        pad = os.path.join(d, 'pad.json'); b2 = dict(b, gates=G.GATE_CAP + 1, netlist='0x' + '00' * 7 * (G.GATE_CAP + 1)); json.dump(b2, open(pad, 'w'))
        raises(lambda: G.load_act_chip(pad), ValueError, 'cap')
        raises(lambda: G.valesc([pad], 1, 1, 1, log=lambda s: None), ValueError, 'cap')
        raises(lambda: G.archscreen([pad], 1, 1, 1, log=lambda s: None), ValueError, 'cap')
        mk = lambda n, seed, arch: (json.dump(dict(b, seed=seed, arch=arch), open(os.path.join(d, n), 'w')), os.path.join(d, n))[1]
        five = [mk(f's{i}.json', i, 'A-S') for i in (1, 2, 3, 4, 5)]
        calls = []
        orig = G._play_all
        def fake(paths, procs, nc, reps, log, with_full=True):
            calls.append(reps)
            return dict(chips={p: dict(esc=10 + i, runs=100, rate=.1, per_mode={}, seed=json.load(open(p))['seed'], arch=json.load(open(p))['arch'], gates=json.load(open(p))['gates'])
                               for i, p in enumerate(paths)}, full={})
        G._play_all = fake
        try:
            assert G.valesc(five, 1, None, log=lambda s: None)['selected'] == 1 and calls == [5]                  # default 5 reps, full population
            assert 'selected' not in G.valesc(five, 1, 2, 1, log=lambda s: None)                                  # subset of careers
            assert 'selected' not in G.valesc(five[:1], 1, None, 1, log=lambda s: None)                           # one chip
            assert 'selected' not in G.valesc(five[:4] + [five[0]], 1, None, 1, log=lambda s: None)               # duplicate seed
            assert 'selected' not in G.valesc(five + [five[0]], 1, None, 1, log=lambda s: None)                   # all 5 seeds + a duplicate (6 chips): a set compare would pass it
            assert 'selected' not in G.valesc(five[:4] + [mk('x.json', 5, 'A-M')], 1, None, 1, log=lambda s: None)  # mixed arch
            raises(lambda: G.archscreen(five[:2], 1, None, 1, log=lambda s: None), ValueError, 'one seed-1 chip per arch')
        finally:
            G._play_all = orig
    assert G.select_arch([('A-M', 3000, 5), ('A-S', 2000, 5), ('A-L', 100, 6)]) == 'A-S'
    assert G.select_arch([('A-S', 2000, 5), ('A-M', 2000, 5)]) == 'A-M' and G.select_arch([('A-M', 2000, 5), ('A-S', 2000, 4)]) == 'A-S'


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
