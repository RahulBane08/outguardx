"""Trained next-move predictor vs the guards' habit counters (18 Nov 2026). LOCAL ONLY.

Models (all predict the next move among LEGAL moves):
  M0  each guard's 2-bit habit counters, online over the career exactly as hive3 (G1/G2/G3 apart)
  M1  backoff n-gram per player, online (3 moves -> 2 -> 1 -> room -> all)
  M2  learned-wiring logic-gate net (spike/ml/lgn_lw.py approach), offline-trained on the simulated
      corpus, frozen; inputs = on-chain features (data.FEATURE_NAMES)
  M3  M2's features + the player's personal 2-bit notebooks (data.PERSONAL_NAMES) = "two-level"
Chip head: popcount per class, key = (legal bit as MSB, count), argmax ties -> lowest move
(= ref.predict's ranking rule). Compiled to TAP-02 NAND (2-input NAND list), simulated bit-exactly.

usage: python -I train.py DATADIR [epochs=30]   (DATADIR holds data.pkl from data.py)
"""
import os, sys, json, pickle, time
for _v in ('OMP_NUM_THREADS', 'OPENBLAS_NUM_THREADS', 'MKL_NUM_THREADS'):
    os.environ.setdefault(_v, '1')
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import data as D                                   # noqa: E402

C = 4
POLY = np.array([
    [0, 0, 0, 0], [0, 0, 0, 1], [0, 1, 0, -1], [0, 1, 0, 0],
    [0, 0, 1, -1], [0, 0, 1, 0], [0, 1, 1, -2], [0, 1, 1, -1],
    [1, -1, -1, 1], [1, -1, -1, 2], [1, 0, -1, 0], [1, 0, -1, 1],
    [1, -1, 0, 0], [1, -1, 0, 1], [1, 0, 0, -1], [1, 0, 0, 0]], np.float32)


def softmax(z, ax=-1):
    z = z - z.max(ax, keepdims=True); e = np.exp(z); return e / e.sum(ax, keepdims=True)


def onehot_argmax(z):
    o = np.zeros_like(z); o[np.arange(len(z)), z.argmax(1)] = 1; return o


def legal_bits(mask):
    return ((mask[:, None] >> np.arange(4)) & 1).astype(bool)


class LGN:
    """Logic-gate net with learned wiring (lgn_lw.py, refactored into a class + legal-move masking)."""

    def __init__(self, n_in, layers, width, group, K, seed):
        self.rng = np.random.default_rng(seed)
        self.n_in, self.group = n_in, group
        self.tau = group / 3.0
        widths = [width] * (layers - 1) + [group * C]
        self.layers, prev = [], n_in
        for w in widths:
            L = {"Ca": self.rng.integers(0, prev, (w, K)), "Cb": self.rng.integers(0, prev, (w, K))}
            for name, shape in (("w", (w, 16)), ("ca", (w, K)), ("cb", (w, K))):
                L[name] = self.rng.normal(0, 1, shape).astype(np.float32)
                L["m" + name] = np.zeros(shape, np.float32); L["v" + name] = np.zeros(shape, np.float32)
            self.layers.append(L); prev = w

    def forward(self, x, hard=False, frozen=None):
        acts, cache = x, []
        for li, L in enumerate(self.layers):
            if frozen is not None:                      # frozen = [(ks, ia, ib)] -> exact Boolean gates
                ks, ia, ib = frozen[li]
                a, b = acts[:, ia], acts[:, ib]
                E = POLY[ks]
                acts = E[:, 0] + E[:, 1] * a + E[:, 2] * b + E[:, 3] * a * b
                continue
            if hard:
                P, Pa, Pb = (onehot_argmax(L[k]) for k in ("w", "ca", "cb"))
            else:
                P = softmax(L["w"]); Pa = softmax(L["ca"]); Pb = softmax(L["cb"])
            XA, XB = acts[:, L["Ca"]], acts[:, L["Cb"]]
            a = (XA * Pa).sum(-1); b = (XB * Pb).sum(-1)
            E = P @ POLY
            out = E[:, 0] + E[:, 1] * a + E[:, 2] * b + E[:, 3] * a * b
            cache.append((acts, XA, XB, a, b, P, Pa, Pb, E))
            acts = out
        return acts, cache

    def counts(self, out):
        return out.reshape(len(out), C, self.group).sum(2)

    def freeze(self):
        fz = []
        for L in self.layers:
            ks = L["w"].argmax(1); r = np.arange(len(ks))
            fz.append((ks, L["Ca"][r, L["ca"].argmax(1)], L["Cb"][r, L["cb"].argmax(1)]))
        return fz

    @staticmethod
    def adam(L, name, g, step, lr, b1=0.9, b2=0.999):
        L["m" + name] = b1 * L["m" + name] + (1 - b1) * g
        L["v" + name] = b2 * L["v" + name] + (1 - b2) * g * g
        mh = L["m" + name] / (1 - b1 ** step); vh = L["v" + name] / (1 - b2 ** step)
        L[name] -= lr * mh / (np.sqrt(vh) + 1e-8)

    def fit(self, X, y, mask, Xv, yv, mv, epochs, bs=256, lr=0.05, log=print, w=None, mu=0.0, keep_params=False):
        """w: optional per-row loss weight (batch-normalised by w.sum()). mu: second-guess term, on rows
        where the argmax != y add mu * CE over the legal classes with the argmax class removed."""
        step, n = 0, len(X)
        leg = legal_bits(mask)
        best = (-1, None, -1)
        for ep in range(epochs):
            idx = self.rng.permutation(n)
            for s in range(0, n, bs):
                bi = idx[s:s + bs]; x, t, lg = X[bi], y[bi], leg[bi]; B = len(t)
                out, cache = self.forward(x)
                z = self.counts(out) / self.tau + np.where(lg, 0.0, -1e9)
                p = softmax(z); p[np.arange(B), t] -= 1
                if mu:
                    am = z.argmax(1); z2 = z.copy(); z2[np.arange(B), am] = -1e9
                    q = softmax(z2); q[np.arange(B), t] -= 1
                    p += mu * q * (am != t)[:, None]
                if w is None:
                    pw = p / B / self.tau
                else:
                    wb = w[bi].astype(np.float32); pw = p * (wb / wb.sum())[:, None] / self.tau
                g = np.repeat(pw[:, :, None], self.group, 2).reshape(B, -1)
                step += 1
                for li in range(len(self.layers) - 1, -1, -1):
                    L = self.layers[li]; acts, XA, XB, a, b, P, Pa, Pb, E = cache[li]
                    dE = np.stack([g.sum(0), (g * a).sum(0), (g * b).sum(0), (g * a * b).sum(0)], 1)
                    dP = dE @ POLY.T
                    dw = P * (dP - (P * dP).sum(1, keepdims=True))
                    ga = g * (E[:, 1] + E[:, 3] * b); gb = g * (E[:, 2] + E[:, 3] * a)
                    dca = (ga[:, :, None] * (XA - a[:, :, None]) * Pa).sum(0)
                    dcb = (gb[:, :, None] * (XB - b[:, :, None]) * Pb).sum(0)
                    if li > 0:
                        gx = np.zeros_like(acts)
                        np.add.at(gx.T, L["Ca"].ravel(), (ga[:, :, None] * Pa).reshape(B, -1).T)
                        np.add.at(gx.T, L["Cb"].ravel(), (gb[:, :, None] * Pb).reshape(B, -1).T)
                        g = gx
                    self.adam(L, "w", dw, step, lr); self.adam(L, "ca", dca, step, lr)
                    self.adam(L, "cb", dcb, step, lr)
            fz = self.freeze()
            va = (predict_frozen(self, fz, Xv, mv) == yv).mean()
            log(f"  epoch {ep:3d} hard val acc {va:.4f}")
            if va > best[0]:
                best = (va, fz, ep)
                if keep_params:
                    self.best_params = self.get_params()
        return best

    def get_params(self):
        """Deep copy of the continuous params + wiring of every layer (no Adam moments)."""
        return [{k: L[k].copy() for k in ("Ca", "Cb", "w", "ca", "cb")} for L in self.layers]

    def set_params(self, params):
        """Load saved params; Adam moments are reset to zero."""
        assert len(params) == len(self.layers)
        for L, P in zip(self.layers, params):
            for k in ("Ca", "Cb", "w", "ca", "cb"):
                assert L[k].shape == P[k].shape, k
                L[k] = P[k].copy()
            for k in ("w", "ca", "cb"):
                L["m" + k] = np.zeros_like(L[k]); L["v" + k] = np.zeros_like(L[k])
        return self

    @classmethod
    def from_params(cls, n_in, layers, width, group, K, seed, params):
        return cls(n_in, layers, width, group, K, seed).set_params(params)


def hard_counts(model, fz, X):
    out, _ = model.forward(X.astype(np.float32), frozen=fz)
    return model.counts(out)


def predict_frozen(model, fz, X, mask):
    """The exact chip rule: argmax of (legal << 7) + count, ties -> lowest move index."""
    cnt = hard_counts(model, fz, X)
    return (cnt + legal_bits(mask) * 128).argmax(1)


def net_probs(model, fz, X, mask, temp):
    cnt = hard_counts(model, fz, X)
    return softmax(cnt * temp + np.where(legal_bits(mask), 0.0, -1e9))


# ---------------------------------------------------------------- NAND compiler (lgn_lw.py scheme)
class Net:
    def __init__(s, n_in): s.n_in, s.g, s.cache = n_in, [], {}

    def _new(s, a, b):
        k = (a, b)
        if k not in s.cache:
            s.g.append((a, b)); s.cache[k] = 1 + s.n_in + len(s.g)
        return s.cache[k]

    def nand(s, a, b):
        if a > b: a, b = b, a
        if a == 0: return 1
        if a == 1: return s.NOT(b)
        return s._new(a, b)

    def NOT(s, a):
        if a in (0, 1): return 1 - a
        return s._new(a, a)

    def AND(s, a, b): return s.NOT(s.nand(a, b))
    def OR(s, a, b): return s.nand(s.NOT(a), s.NOT(b))

    def XOR(s, a, b):
        if a in (0, 1): return b if a == 0 else s.NOT(b)
        if b in (0, 1): return a if b == 0 else s.NOT(a)
        n = s.nand(a, b); return s.nand(s.nand(a, n), s.nand(b, n))

    def op(s, k, a, b):
        return [lambda: 0, lambda: s.AND(a, b), lambda: s.AND(a, s.NOT(b)), lambda: a,
                lambda: s.AND(s.NOT(a), b), lambda: b, lambda: s.XOR(a, b), lambda: s.OR(a, b),
                lambda: s.NOT(s.OR(a, b)), lambda: s.NOT(s.XOR(a, b)), lambda: s.NOT(b),
                lambda: s.nand(s.NOT(a), b), lambda: s.NOT(a), lambda: s.nand(a, s.NOT(b)),
                lambda: s.nand(a, b), lambda: 1][k]()

    def MUX(s, sel, x1, x0): return s.nand(s.nand(sel, x1), s.nand(s.NOT(sel), x0))

    def FA(s, a, b, c):
        x = s.XOR(a, b); return s.XOR(x, c), s.OR(s.AND(a, b), s.AND(c, x))

    def HA(s, a, b): return s.XOR(a, b), s.AND(a, b)


def popcount(net, bits):
    cols = {0: list(bits)}; j = 0
    while j in cols:
        c = cols[j]
        while len(c) > 1:
            if len(c) >= 3: a, b, d_ = c.pop(), c.pop(), c.pop(); s_, cy = net.FA(a, b, d_)
            else: a, b = c.pop(), c.pop(); s_, cy = net.HA(a, b)
            c.insert(0, s_); cols.setdefault(j + 1, []).append(cy)
        j += 1
    return [cols[i][0] if cols[i] else 0 for i in range(j)]


def gt(net, x, y):
    res = 0
    for xi, yi in zip(x, y):
        res = net.OR(net.AND(xi, net.NOT(yi)), net.AND(net.NOT(net.XOR(xi, yi)), res))
    return res


def add_const(net, x, t, width):
    """x + constant t (LSB-first bit lists), result width bits (no overflow by construction)."""
    out, carry = [], 0
    xs = x + [0] * (width - len(x))
    for i in range(width):
        tb = (t >> i) & 1
        s_, carry = net.FA(xs[i], tb, carry)
        out.append(s_)
    return out


def argmax_keys(net, keys, idxb=2):
    """Tournament over LSB-first keys; strict > so ties go to the lowest class (= ref.predict)."""
    best, bidx = keys[0], [0] * idxb
    for c in range(1, len(keys)):
        take = gt(net, keys[c], best)
        best = [net.MUX(take, x1, x0) for x1, x0 in zip(keys[c], best)]
        bidx = [net.MUX(take, (c >> i) & 1, ob) for i, ob in enumerate(bidx)]
    return bidx, best


def compile_net(fz, n_in, group, legal_cols, head='top', conf_t=(1, 2, 3)):
    """-> dict(n_in, gates, outputs, head). Heads (outputs LSB first):
      top    : 2 bits  = argmax over key (legal bit MSB, count); ties -> lowest move
      guard  : 6 bits  = top0 top1 second0 second1 conf0 conf1 (brain_circuit order). second = the
               argmax with top excluded (same ranking); conf = #{t in conf_t : count[top] >= count[second] + t}
               (0..3), i.e. a 2-bit confidence the hive3 thresholds (thr 2, thr 1 at alert 2) can read.
      scores : 4 x nb bits = each move's popcount (planner input; legality is already an input bit)."""
    net = Net(n_in)
    sig = [2 + i for i in range(n_in)]
    for ks, ia, ib in fz:
        sig = [net.op(int(k), sig[a], sig[b]) for k, a, b in zip(ks, ia, ib)]
    counts = [popcount(net, sig[c * group:(c + 1) * group]) for c in range(C)]
    nb = max(len(p) for p in counts)
    counts = [p + [0] * (nb - len(p)) for p in counts]
    keys = [p + [2 + legal_cols[c]] for c, p in enumerate(counts)]          # legal = MSB
    if head == 'scores':
        outs = [b for p in counts for b in p]
    else:
        top, _ = argmax_keys(net, keys)
        outs = list(top)
        if head == 'guard':
            is_top = []
            for c in range(C):
                e = 1
                for i in range(2):
                    bit = top[i] if (c >> i) & 1 else net.NOT(top[i])
                    e = net.AND(e, bit)
                is_top.append(e)
            keys2 = [k + [net.NOT(is_top[c])] for c, k in enumerate(keys)]     # not-top = new MSB
            sec, _ = argmax_keys(net, keys2)
            def sel(idx):        # count of the move whose 2-bit index is idx
                lo = [[net.MUX(idx[0], x1, x0) for x1, x0 in zip(counts[2 * h + 1], counts[2 * h])] for h in range(2)]
                return [net.MUX(idx[1], x1, x0) for x1, x0 in zip(lo[1], lo[0])]
            ct, cs = sel(top), sel(sec)
            w = nb + 2
            ge = [net.NOT(gt(net, add_const(net, cs, t, w), ct + [0] * (w - nb))) for t in conf_t]
            c1 = ge[1]                                                      # thermometer -> binary
            c0 = net.OR(net.AND(ge[0], net.NOT(ge[1])), ge[2])
            outs += list(sec) + [c0, c1]
    inv = []
    for o in outs:
        if o in (0, 1):
            o = net._new(0, 0) if o == 1 else net._new(1, 1)
        net.g.append((o, o)); inv.append(1 + net.n_in + len(net.g))
    final = []
    for n1 in inv:
        net.g.append((n1, n1)); final.append(1 + net.n_in + len(net.g))
    need = set(final); keep = [False] * len(net.g)
    for i in range(len(net.g) - 1, -1, -1):
        if 2 + n_in + i in need:
            keep[i] = True; a, b = net.g[i]; need.add(a); need.add(b)
    remap = {0: 0, 1: 1, **{2 + i: 2 + i for i in range(n_in)}}
    gates = []
    for i, (a, b) in enumerate(net.g):
        if keep[i]:
            gates.append((remap[a], remap[b])); remap[2 + n_in + i] = 1 + n_in + len(gates)
    final = [remap[o] for o in final]
    assert final == list(range(2 + n_in + len(gates) - len(final), 2 + n_in + len(gates)))
    return dict(n_in=n_in, gates=gates, outputs=final, head=head, nb=nb, conf_t=tuple(conf_t))


def ref_head(model, fz, X, mask, head='top', conf_t=(1, 2, 3)):
    """numpy reference of each head, as integers (outputs packed LSB first like simulate())."""
    cnt = hard_counts(model, fz, X).astype(np.int64)
    leg = legal_bits(mask)
    key = cnt + leg * 128
    top = key.argmax(1)
    if head == 'top':
        return top
    if head == 'scores':
        nb = int(np.ceil(np.log2(model.group + 1)))
        return sum(cnt[:, c] << (nb * c) for c in range(C))
    k2 = key + 256; k2[np.arange(len(top)), top] -= 256
    sec = k2.argmax(1)
    diff = cnt[np.arange(len(top)), top] - cnt[np.arange(len(top)), sec]
    conf = sum((diff >= t).astype(np.int64) for t in conf_t)
    return top | (sec << 2) | (conf << 4)


def simulate(chip, bits):
    n = len(bits)
    s = [np.zeros(n, bool), np.ones(n, bool)] + [bits[:, i].astype(bool) for i in range(chip['n_in'])]
    for a, b in chip['gates']:
        s.append(~(s[a] & s[b]))
    o = np.stack([s[f] for f in chip['outputs']], 1).astype(np.int64)
    return (o << np.arange(o.shape[1], dtype=np.int64)).sum(1)


def tap02_hex(chip):
    return "0x" + b"".join(b"\x00" + a.to_bytes(3, "big") + b.to_bytes(3, "big")
                           for a, b in chip['gates']).hex()


# ---------------------------------------------------------------- metrics
def logloss(p, y):
    return float(-np.log(np.clip(p[np.arange(len(y)), y], 1e-9, 1)).mean())


def fit_temp(cnt, mask, y):
    best = None
    for t in np.exp(np.linspace(np.log(0.01), np.log(5), 80)):
        ll = logloss(softmax(cnt * t + np.where(legal_bits(mask), 0.0, -1e9)), y)
        if best is None or ll < best[0]:
            best = (ll, t)
    return float(best[1])


def boot_diff(correct_a, correct_b, groups, n=2000, seed=0):
    """95% CI of mean(a) - mean(b), resampling whole groups (careers / runs)."""
    rng = np.random.default_rng(seed)
    ug, inv = np.unique(groups, return_inverse=True)
    da = np.bincount(inv, correct_a.astype(float)); db = np.bincount(inv, correct_b.astype(float))
    nn = np.bincount(inv)
    out = []
    for _ in range(n):
        k = rng.integers(0, len(ug), len(ug))
        out.append((da[k].sum() - db[k].sum()) / nn[k].sum())
    return float(np.percentile(out, 2.5)), float(np.percentile(out, 97.5))


def evaluate(name, p, y, sure=None):
    pred = p.argmax(1); ok = pred == y
    if sure is None:
        sure = p.max(1) >= 0.6
    return dict(model=name, acc=float(ok.mean()), logloss=logloss(p, y), sure_share=float(sure.mean()),
                sure_acc=float(ok[sure].mean()) if sure.any() else None), ok


# ---------------------------------------------------------------- experiment
CONFIGS = {   # name: (inputs, layers, width, group, K)
    'M2-S': ('F', 2, 48, 6, 8), 'M2-M': ('F', 3, 240, 16, 8), 'M2-L': ('F', 4, 768, 32, 8),
    'M3-S': ('FP', 2, 48, 6, 8), 'M3-M': ('FP', 3, 240, 16, 8), 'M3-L': ('FP', 4, 768, 32, 8),
}


def inputs(d, kind):
    return d['F'] if kind == 'F' else np.concatenate([d['F'], d['PF']], 1)


def train_one(args):
    name, datadir, epochs, seed = args
    blob = pickle.load(open(os.path.join(datadir, 'data.pkl'), 'rb'))['data']
    kind, layers, width, group, K = CONFIGS[name]
    Xtr = inputs(blob['train'], kind).astype(np.float32); Xv = inputs(blob['val'], kind).astype(np.float32)
    model = LGN(Xtr.shape[1], layers, width, group, K, seed)
    logf = open(os.path.join(datadir, f'log_{name}.txt'), 'w')
    t0 = time.time()
    va, fz, ep = model.fit(Xtr, blob['train']['y'], blob['train']['mask'], Xv, blob['val']['y'],
                           blob['val']['mask'], epochs, log=lambda s: (logf.write(s + '\n'), logf.flush()))
    temp = fit_temp(hard_counts(model, fz, Xv), blob['val']['mask'], blob['val']['y'])
    chip = compile_net(fz, Xtr.shape[1], group, D.LEGAL_COLS)
    logf.write(f'best epoch {ep} val {va:.4f} temp {temp:.3f} gates {len(chip["gates"])} '
               f'{time.time() - t0:.0f}s\n'); logf.close()
    res = dict(name=name, cfg=CONFIGS[name], fz=fz, temp=temp, val_acc=float(va), epoch=ep, chip=chip,
               n_in=Xtr.shape[1])
    pickle.dump(res, open(os.path.join(datadir, f'model_{name}.pkl'), 'wb'))
    return name


def load_model(datadir, name):
    r = pickle.load(open(os.path.join(datadir, f'model_{name}.pkl'), 'rb'))
    kind, layers, width, group, K = r['cfg']
    m = LGN(r['n_in'], layers, width, group, K, 0)
    return r, m


# pre-registered 18 Nov 2026 (before results seen): chosen on VALIDATION only, then frozen into conf_t
SURE_TARGET = 0.75


def pick_conf_t(cnt, mask, y, target=SURE_TARGET):
    """Guard-adapter thresholds from VALIDATION: t2 = smallest margin whose 'confident' (conf >= 2)
    accuracy reaches target; t1 = t2 // 2 (>= 1), t3 = 2 * t2."""
    leg = legal_bits(mask); key = cnt + leg * 128; top = key.argmax(1)
    k2 = key + 256; k2[np.arange(len(top)), top] -= 256; sec = k2.argmax(1)
    diff = cnt[np.arange(len(top)), top] - cnt[np.arange(len(top)), sec]
    ok = top == y; t2 = None
    for t in range(2, int(cnt.max()) + 1):
        if (diff >= t).any() and ok[diff >= t].mean() >= target:
            t2 = t; break
    t2 = t2 or 2
    return (max(1, t2 // 2), t2, 2 * t2)


ALERT2_COL = (D.FEATURE_NAMES + D.PERSONAL_NAMES).index('alert>=2')


def report(datadir):
    blob = pickle.load(open(os.path.join(datadir, 'data.pkl'), 'rb'))['data']
    names = [n for n in CONFIGS if os.path.exists(os.path.join(datadir, f'model_{n}.pkl'))]
    sets = {'val': blob['val'], 'sim_test': blob['test'], 'real': blob['real']}
    res = {'sizes': {k: dict(decisions=int(len(v['y'])), careers=int(len(v['nb_ok']))) for k, v in blob.items()},
           'tables': {}, 'chips': {}, 'per_type': {}, 'verify_top': {}}
    oks = {}; models = {n: load_model(datadir, n) for n in names}
    for sname, d in sets.items():
        rows = []; oks[sname] = {}
        for g in range(3):
            r, ok = evaluate(f'M0-G{g + 1}', d['m0p'][:, g], d['y'], d['m0sure'][:, g]); rows.append(r)
            oks[sname][r['model']] = ok
        r, ok = evaluate('M1', d['m1p'], d['y']); rows.append(r); oks[sname]['M1'] = ok
        for n in names:
            info, m = models[n]
            X = inputs(d, info['cfg'][0])
            p = net_probs(m, info['fz'], X, d['mask'], info['temp'])
            hw = predict_frozen(m, info['fz'], X, d['mask'])
            assert (p.argmax(1) == hw).all()
            r, ok = evaluate(n, p, d['y']); r['gates'] = len(info['chip']['gates']); rows.append(r)
            oks[sname][n] = ok
            res['verify_top'][n] = res['verify_top'].get(n, 0) + int((simulate(info['chip'], X) != hw).sum())
            res['chips'][n] = dict(gates=len(info['chip']['gates']), gas_est=2400 * len(info['chip']['gates']),
                                   val_acc=info['val_acc'], epoch=info['epoch'], temp=info['temp'])
        res['tables'][sname] = rows
        pt = {}
        for t in sorted(set(d['ctype'])):
            s_ = d['ctype'] == t
            pt[t] = dict(n=int(s_.sum()), **{k: float(v[s_].mean()) for k, v in oks[sname].items()})
        res['per_type'][sname] = pt
    for n in names:                                  # netlist == model on train vectors too
        info, m = models[n]; X = inputs(blob['train'], info['cfg'][0])
        res['verify_top'][n] += int((simulate(info['chip'], X) != predict_frozen(m, info['fz'], X, blob['train']['mask'])).sum())
    def acc(s_, k): return float(oks[s_][k].mean())
    base = ['M0-G1', 'M0-G2', 'M0-G3', 'M1']
    # ---- SELECTION ON VALIDATION ONLY, then frozen
    best_base = max(base, key=lambda k: acc('val', k))
    best_net = max(names, key=lambda k: acc('val', k))
    res['selection'] = dict(rule='baseline and net = highest top-1 on the VALIDATION careers; test/real untouched',
                            best_base=best_base, best_net=best_net,
                            val={k: acc('val', k) for k in base + names})
    grp = {'sim_test': blob['test']['cid'],
           'real': np.array(blob['real']['cid'])}      # real bootstrap clusters = career only
    verdict = {}
    def comp(s_, sub=None):
        a_, b_, g_ = oks[s_][best_net], oks[s_][best_base], grp[s_]
        if sub is not None:
            a_, b_, g_ = a_[sub], b_[sub], g_[sub]
        lo, hi = boot_diff(a_, b_, g_)
        return dict(n=int(len(a_)), net=best_net, net_acc=float(a_.mean()), base=best_base, base_acc=float(b_.mean()),
                    diff=float(a_.mean() - b_.mean()), ci95=(lo, hi))
    verdict['sim_test'] = comp('sim_test')
    verdict['real_all'] = comp('real')
    ct = blob['real']['ctype']
    verdict['real_humans'] = comp('real', np.isin(ct, ['human_hive3', 'human_old']))
    verdict['real_agents'] = comp('real', np.isin(ct, ['agent_v2', 'agent_v3']))
    verdict['sim_pass'] = bool(verdict['sim_test']['diff'] >= 0.05)
    verdict['real_point_not_lose'] = bool(verdict['real_all']['diff'] >= 0)
    verdict['note'] = ('real-data non-inferiority NOT shown; real-log leg is a point estimate on n=432 (123 human) decisions; its CI cannot establish '
                       'non-inferiority, and the human-only slice is far too small to call a pass')
    res['verdict'] = verdict
    # ---- guard-slot and planner adapters for the selected net (thresholds from VALIDATION)
    info, m = models[best_net]
    Xv = inputs(blob['val'], info['cfg'][0])
    conf_t = pick_conf_t(hard_counts(m, info['fz'], Xv).astype(np.int64), blob['val']['mask'], blob['val']['y'])
    group = info['cfg'][3]; nin = info['n_in']
    adapters = {}
    for head in ('top', 'guard', 'scores'):
        chip = compile_net(info['fz'], nin, group, D.LEGAL_COLS, head=head, conf_t=conf_t)
        mm = 0
        for k in ('train', 'val', 'test', 'real'):
            Xk = inputs(blob[k], info['cfg'][0])
            mm += int((simulate(chip, Xk) != ref_head(m, info['fz'], Xk, blob[k]['mask'], head, conf_t)).sum())
        adapters[head] = dict(gates=len(chip['gates']), gas_est=2400 * len(chip['gates']), outputs=len(chip['outputs']),
                              mismatches=mm)
        json.dump(dict(name=best_net, head=head, conf_t=conf_t, nIn=nin, nOut=len(chip['outputs']),
                       gates=len(chip['gates']), netlist=tap02_hex(chip),
                       feature_names=D.FEATURE_NAMES + (D.PERSONAL_NAMES if info['cfg'][0] == 'FP' else [])),
                  open(os.path.join(datadir, f'chip_{best_net}_{head}.json'), 'w'))
    ctype_real = blob['real']['ctype']
    subsets = {'val': None, 'sim_test': None, 'real': None,
               'real_humans': np.isin(ctype_real, ['human_hive3', 'human_old']),
               'real_agents': np.isin(ctype_real, ['agent_v2', 'agent_v3'])}
    for s_, sub in subsets.items():        # the adapter's 'confident' (conf >= 2); NOT the benchmark-table 'sure'
        d = sets['real' if s_.startswith('real') else s_]; X = inputs(d, info['cfg'][0])
        out = ref_head(m, info['fz'], X, d['mask'], 'guard', conf_t)
        lvl = out >> 4; ok = (out & 3) == d['y']
        a2 = X[:, ALERT2_COL].astype(bool)
        for key, sure in (('guard_confident', lvl >= 2),                       # normal threshold
                          ('guard_confident_deployed', (lvl >= 2) | ((lvl >= 1) & a2))):   # deployed rule: thr 1 at alert>=2
            s2, o2 = (sure[sub], ok[sub]) if sub is not None else (sure, ok)
            adapters.setdefault(key, {})[s_] = dict(n=int(len(s2)), n_sure=int(s2.sum()), share=float(s2.mean()),
                                                    acc=float(o2[s2].mean()) if s2.any() else None)
    adapters['conf_t'] = conf_t
    res['adapters'] = adapters
    json.dump(res, open(os.path.join(datadir, 'results.json'), 'w'), indent=1, default=float)
    lines = []
    for sname, rows in res['tables'].items():
        lines.append(f"== {sname}  (n={len(sets[sname]['y'])})")
        lines.append(f"{'model':8s} {'top1':>6s} {'logloss':>8s} {'sure%':>6s} {'sureAcc':>8s} {'gates':>6s}")
        for r in rows:
            sa = '-' if r['sure_acc'] is None else f"{r['sure_acc']:.3f}"
            lines.append(f"{r['model']:8s} {r['acc']:6.3f} {r['logloss']:8.3f} {100 * r['sure_share']:6.1f} "
                         f"{sa:>8s} {r.get('gates', ''):>6}")
    for sname, pt in res['per_type'].items():
        if sname == 'val':
            continue
        lines.append(f"== per type top-1 ({sname})")
        ks = list(next(iter(pt.values())).keys())
        lines.append(f"{'type':12s} " + ' '.join(f'{k:>7s}' for k in ks))
        for t, v in pt.items():
            lines.append(f"{t:12s} " + ' '.join(f'{v[k]:7.3f}' if k != 'n' else f'{v[k]:7d}' for k in ks))
    lines.append('== netlist(top) vs model mismatches, all vectors: ' + json.dumps(res['verify_top']))
    lines.append('== selection ' + json.dumps(res['selection'], default=float))
    lines.append('== adapters ' + json.dumps(adapters, default=float))
    for k, v in verdict.items():
        lines.append(f'== verdict {k}: ' + json.dumps(v, default=float))
    txt = '\n'.join(lines)
    open(os.path.join(datadir, 'report.txt'), 'w').write(txt)
    print(txt)
    return res


if __name__ == '__main__':
    datadir = sys.argv[1]
    epochs = int(sys.argv[2]) if len(sys.argv) > 2 else 30
    only = sys.argv[3].split(',') if len(sys.argv) > 3 else list(CONFIGS)
    if epochs > 0:
        from multiprocessing import Pool
        with Pool(min(6, len(only))) as pool:
            for n in pool.imap_unordered(train_one, [(n, datadir, epochs, 1) for n in only]):
                print('trained', n, flush=True)
    report(datadir)
