"""Tests for train_p4 / the additive LGN.fit changes. Run: python -I test_train_p4.py  (< 3 min)
(a) fit(w=None, mu=0) is bit-identical to the pre-change fit; w and mu really change training
(b) a tiny exported chip has 0 netlist mismatches vs ref_head (and mutation: legal cols off by one -> mismatches)
(c) the loader refuses the test split and no code path slices it
"""
import os, sys
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import train as T       # noqa: E402
import train_p4 as P    # noqa: E402


def old_fit(self, X, y, mask, Xv, yv, mv, epochs, bs=256, lr=0.05, log=print):
    """verbatim copy of LGN.fit before the w/mu change"""
    step, n = 0, len(X)
    leg = T.legal_bits(mask)
    best = (-1, None, -1)
    for ep in range(epochs):
        idx = self.rng.permutation(n)
        for s in range(0, n, bs):
            bi = idx[s:s + bs]; x, t, lg = X[bi], y[bi], leg[bi]; B = len(t)
            out, cache = self.forward(x)
            z = self.counts(out) / self.tau + np.where(lg, 0.0, -1e9)
            p = T.softmax(z); p[np.arange(B), t] -= 1
            g = np.repeat((p / B / self.tau)[:, :, None], self.group, 2).reshape(B, -1)
            step += 1
            for li in range(len(self.layers) - 1, -1, -1):
                L = self.layers[li]; acts, XA, XB, a, b, Pm, Pa, Pb, E = cache[li]
                dE = np.stack([g.sum(0), (g * a).sum(0), (g * b).sum(0), (g * a * b).sum(0)], 1)
                dP = dE @ T.POLY.T
                dw = Pm * (dP - (Pm * dP).sum(1, keepdims=True))
                ga = g * (E[:, 1] + E[:, 3] * b); gb = g * (E[:, 2] + E[:, 3] * a)
                dca = (ga[:, :, None] * (XA - a[:, :, None]) * Pa).sum(0)
                dcb = (gb[:, :, None] * (XB - b[:, :, None]) * Pb).sum(0)
                if li > 0:
                    gx = np.zeros_like(acts)
                    np.add.at(gx.T, L["Ca"].ravel(), (ga[:, :, None] * Pa).reshape(B, -1).T)
                    np.add.at(gx.T, L["Cb"].ravel(), (gb[:, :, None] * Pb).reshape(B, -1).T)
                    g = gx
                self.adam(L, "w", dw, step, lr); self.adam(L, "ca", dca, step, lr); self.adam(L, "cb", dcb, step, lr)
        fz = self.freeze()
        va = (T.predict_frozen(self, fz, Xv, mv) == yv).mean()
        if va > best[0]:
            best = (va, fz, ep)
    return best


def toy(n=600, n_in=20, seed=0, leg0=0):
    """X with legal bits in columns leg0..leg0+3 and a label that depends on X; some moves illegal."""
    r = np.random.default_rng(seed)
    X = r.integers(0, 2, (n, n_in)).astype(np.float32)
    X[:, leg0:leg0 + 4] = (r.random((n, 4)) < 0.6); X[np.arange(n), leg0 + r.integers(0, 4, n)] = 1
    mask = (X[:, leg0:leg0 + 4].astype(int) << np.arange(4)).sum(1)
    sc = X[:, 4:8] * 2 + r.random((n, 4)); sc[X[:, leg0:leg0 + 4] == 0] = -9
    return X, sc.argmax(1), mask


def params(m, best):
    return [np.concatenate([L[k].ravel() for k in ('w', 'ca', 'cb')]) for L in m.layers] + [np.array([best[2]])] + \
           [np.concatenate([a.ravel() for a in f]) for f in best[1]]


def mk(): return T.LGN(20, 2, 24, 4, 4, 3)


def test_a():
    X, y, mask = toy(); sh = lambda s: (X[:s], y[:s], mask[:s])
    m1, m2 = mk(), mk()
    b1 = old_fit(m1, X, y, mask, X[:200], y[:200], mask[:200], 3, log=lambda s: None)
    b2 = m2.fit(X, y, mask, X[:200], y[:200], mask[:200], 3, log=lambda s: None)
    for a, b in zip(params(m1, b1), params(m2, b2)):
        assert np.array_equal(a, b), 'fit defaults differ from old fit (not bit-identical)'
    m3 = mk(); b3 = m3.fit(X, y, mask, X[:200], y[:200], mask[:200], 3, log=lambda s: None,
                           w=(1 + 5 * (np.arange(len(y)) % 3 == 0)).astype(np.float32))
    assert any(not np.array_equal(a, b) for a, b in zip(params(m1, b1), params(m3, b3))), 'w had no effect on training'
    m4 = mk(); b4 = m4.fit(X, y, mask, X[:200], y[:200], mask[:200], 3, log=lambda s: None, mu=0.5)
    assert any(not np.array_equal(a, b) for a, b in zip(params(m1, b1), params(m4, b4))), 'mu had no effect on training'
    print('ok   (a) defaults bit-identical; w and mu both change training')


def test_b():
    leg0 = 5; X, y, mask = toy(leg0=leg0); m = mk()
    va, fz, ep = m.fit(X, y, mask, X[:200], y[:200], mask[:200], 2, log=lambda s: None)
    cnt = T.hard_counts(m, fz, X).astype(np.int64); ct = T.pick_conf_t(cnt, mask, y)
    chip = T.compile_net(fz, 20, 4, [leg0 + i for i in range(4)], head='guard', conf_t=ct)
    mm = int((T.simulate(chip, X) != T.ref_head(m, fz, X, mask, 'guard', ct)).sum())
    assert mm == 0, f'tiny chip has {mm} netlist mismatches'
    bad = T.compile_net(fz, 20, 4, [leg0 + i + 1 for i in range(4)], head='guard', conf_t=ct)
    assert int((T.simulate(bad, X) != T.ref_head(m, fz, X, mask, 'guard', ct)).sum()) > 0, 'off-by-one legal cols undetected'
    print('ok   (b) tiny chip 0 mismatches; off-by-one legal cols detected')


def test_c():
    try:
        P.load_split(2, 'test'); raise SystemExit('FAIL loader accepted the test split')
    except ValueError:
        pass
    assert 'test' not in P.READ_LOG, 'test split was read'
    d = P.load_split(2, 'val'); assert set(d['split'] if 'split' in d else ['val']) == {'val'} and len(d['y']) > 0
    assert P.READ_LOG == ['val'], P.READ_LOG
    lc = P.legal_cols(d['names']); assert [d['names']['F'][c] for c in lc] == ['legalA', 'legalR', 'legalS', 'legalH'], 'legal_cols do not point at legalA/R/S/H'
    print('ok   (c) loader refuses test; only val read; legal cols resolve to legalA/R/S/H')


if __name__ == '__main__':
    test_a(); test_b(); test_c(); print('ALL PASS')
