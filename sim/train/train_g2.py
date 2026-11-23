"""G2c trainer head 'act' for the G2 learned-target chip (prereg runs/s23/g2-prereg.txt v2 A6/A7, scope g2-scope.txt s2 + s5).  NEW FILE; train.py is untouched
(existing heads bit-identical: test_train*.py stay green).  Builds + tests the head, 1-epoch smoke only.  The 5 seeds are G2d.

DECLARED BEFORE ANY TRAINING (frozen by this header; changes only by a dated note):
  CLASSES   C_ACT = 11, class c IS the action code c (0 = chase, 1..10 = target room c-1; HOUSE rooms 0..9).  Order fixed; group c of the last layer = class c.
  OUTPUT    6 bits LSB first = [act0 act1 act2 act3 conf0 conf1]  (g2_target.decode_packed: act = out & 15, conf = out >> 4).  act 11..15 are never emitted.
  ARGMAX    4-bit tournament over class keys, strict '>' so ties go to the LOWEST class (= numpy argmax first).  Key = count (+ optional legal bit as MSB; production: no
            legal bit, every action is always legal; the bit exists so a class can be masked by an input column, and is covered by a toy test).
  CONF      conf = #{t in conf_t : count[top] - count[second] >= t} in 0..3 (thermometer -> 2-bit binary), second = best class other than top (ties -> lowest).
            conf_t = (t1, t2, t3), t3 = 2*t2, t1 = max(1, t2 // 2); t2 picked on VALIDATION ONLY = the margin that maximises the validation sum of the chip's REALISED
            gain (labels' gain[top], 0 for chase); no margin with positive total -> the chip is never confident (conf_t = (group+1,)*3, above the max POSSIBLE margin).  A branch, never a revert.
  LOSS      softmax cross-entropy over count/tau on the G2b labels, row weight  w = CHASE_W if label == 0 else 1.
            CHASE_W = 0.25.  Reason: label 0 ('non-positive gain -> chase') is the large majority (the G2b STOP rule only guarantees >= 2% non-chase), so an unweighted loss
            is minimised by predicting chase everywhere; 0.25 lifts the minority rooms without discarding the chase signal.  Chosen from this reasoning alone, not from
            any trained result; no second-guess term (mu = 0).
  CHECKPOINT best epoch = highest VALIDATION mean realised gain of the hard argmax (gain[top]); ties -> earlier epoch.  Val is read for checkpoint + conf only.
  GATE CAP  GATE_CAP = 4100 (prereg A7), asserted when a chip is compiled and again when it is emitted.
  LEAKS     only 'train' rows feed the gradient; only 'val' (or the smoke stand-in 'smoke_val') feed checkpoint + conf; 'test' / holdout are refused by the loader.
G2d additions (s28): `train` = one (arch, seed) run on the FULL train labels, checkpoint + conf_t on the VAL labels (g2_label.run_full split='val'); `valesc` = escape of
FULL_G2L on the round-2 VAL careers (reuses eval_step5.run_career for the FULL reference and mirrors it with g2_target.play_career_g2 + ChipsG2L for the chips).
usage (from sim/train):  python -I train_g2.py gen <rows.jsonl> [ncareers=55]   label a SMALL train-career sample with g2_label (smoke data, NOT the full run)
                         python -I train_g2.py smoke <rows.jsonl> <outdir>      1 epoch on <= 2000 rows, compile, verify, emit
                         python -I train_g2.py train <arch> <seed> <outdir> [--train-dir D] [--val-dir D] [--epochs N] [--max-train N]
                         python -I train_g2.py valesc <chip.json ...> [--procs N] [--ncareers N] [--reps N=5]
                         python -I train_g2.py archscreen <seed-1 chip per arch ...> [same options]
                         python -I train_g2.py captable                         gate counts of candidate architectures (random init, indicative)
LOCAL ONLY."""
import os, sys, json, glob, time, hashlib
for _v in ('OMP_NUM_THREADS', 'OPENBLAS_NUM_THREADS', 'MKL_NUM_THREADS'):
    os.environ.setdefault(_v, '1')
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
SIM = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import train as T                                              # noqa: E402
import data_r2 as D2                                           # noqa: E402

C_ACT = 11
ACT_BITS = 4
N_OUT = 6
CHASE_W = 0.25
GATE_CAP = 4100
LEGAL_MSB = 128                                                # > any popcount, as train.py
TRAIN_SPLITS = ('train',)
CONF_SPLITS = ('val', 'smoke_val')                             # splits that may pick checkpoint / conf threshold
ALL_TAGS = ('train', 'val', 'smoke_val')
LOADABLE_SPLITS = ('train', 'val')                             # what load_split may read from label shards (never test / holdout)
FORBIDDEN_SEEDS = (20261121, 20261122, 20261125, 20261127)
READ_LOG = []                                                  # every split ever accepted by load_split


# ---------------------------------------------------------------- labeled data containers + leak guards
class Labeled:
    """X (n, n_in) uint8, y (n,) label 0..10, gain (n, 11) float (gain[:,0] == 0), cid (n,) str; tagged with the split it came from."""

    def __init__(self, split, X, y, gain, cid):
        # if the tag is not one of train / val / smoke_val, then refuse: a test / holdout container must never exist on this path (a stop, not a branch).
        if split not in ALL_TAGS:
            raise ValueError(f'split {split!r} refused')
        self.split, self.X, self.y, self.gain, self.cid = split, X, np.asarray(y, np.int64), np.asarray(gain, np.float64), np.asarray(cid)
        assert len(X) == len(self.y) == len(self.gain) == len(self.cid)
        assert self.gain.shape[1] == C_ACT and (self.gain[:, 0] == 0).all()
        assert ((self.y >= 0) & (self.y < C_ACT)).all()

    def __len__(self):
        return len(self.y)

    def legal(self, cols):
        """(n, 11) bool legality from input columns, or None when every class is always legal."""
        return None if cols is None else self.X[:, list(cols)].astype(bool)

    def take(self, idx, split=None):
        return Labeled(split or self.split, self.X[idx], self.y[idx], self.gain[idx], self.cid[idx])


def _need(d, tags, what):
    # if the container's split tag is not allowed for this use, then refuse (training on val, or picking a threshold on train, would leak).
    if d.split not in tags:
        raise ValueError(f'{what} must come from {tags}, got {d.split!r}')


def from_rows(rows, split):
    """label rows (g2_label.label_career dicts: inputs 219-char 0/1 string, label, gain list, cid) -> Labeled."""
    X = (np.frombuffer(''.join(r['inputs'] for r in rows).encode(), np.uint8) - 48).reshape(len(rows), -1)
    assert ((X == 0) | (X == 1)).all()
    return Labeled(split, X, [r['label'] for r in rows], [r['gain'] for r in rows], [r['cid'] for r in rows])


def corpus_manifest(manifest_path=None):
    """data_r2/manifest.json, trusted only if its OWN corpus_seed is the round-2 corpus 20261120 and not forbidden (shared by train and val readers; Codex r87/r88)."""
    man = json.load(open(manifest_path or os.path.join(D2.OUTDIR, 'manifest.json')))
    seed = man.get('corpus_seed')
    # if the LOADED manifest's corpus seed is not the round-2 corpus, or is a forbidden seed, then its id lists cannot be trusted: refuse.
    if seed != 20261120 or seed in FORBIDDEN_SEEDS:
        raise ValueError(f'manifest corpus_seed {seed!r} is not the round-2 corpus 20261120')
    return man


def load_split(shard_dir, split):
    """Read the shards of a COMPLETE label run (manifest.json present) for split 'train' or 'val'.  Refuses test / holdout, a manifest of another corpus or split, and
    any row whose career is not in that split's career list of data_r2/manifest.json.  Appends to READ_LOG only after every check passed."""
    # if the requested split is not train or val (test, holdout, anything else), then refuse before opening a file.
    if split not in LOADABLE_SPLITS:
        raise ValueError(f'split {split!r} refused: only {LOADABLE_SPLITS} are trainer-readable')
    man = json.load(open(os.path.join(shard_dir, 'manifest.json')))
    # if the label run's corpus seed is a forbidden seed or is not the round-2 corpus 20261120, or it labelled another split, then refuse.
    if man['corpus_seed'] in FORBIDDEN_SEEDS or man['corpus_seed'] != D2.CORPUS_SEED or man.get('split') != split:
        raise ValueError(f"label run is corpus {man['corpus_seed']} split {man.get('split')!r}, wanted {D2.CORPUS_SEED} {split!r}")
    ids = set(corpus_manifest()['splits'][split]['career_ids'])
    declared = man['shards']
    # if the directory holds a shard file the manifest does not declare, then refuse: an undeclared shard would feed rows the reported digest does not cover (Codex r88).
    on_disk = {os.path.basename(f) for f in glob.glob(os.path.join(shard_dir, 'shard-*.jsonl'))}
    if on_disk != set(declared):
        raise ValueError(f'shard files differ from the manifest: undeclared {sorted(on_disk - set(declared))} missing {sorted(set(declared) - on_disk)}')
    # if the digest over the declared shard hashes is not the manifest's dataset_sha256, then the declaration itself was edited: refuse.
    if hashlib.sha256(''.join(declared[k] for k in sorted(declared)).encode()).hexdigest() != man['dataset_sha256']:
        raise ValueError('manifest shard hashes do not add up to its dataset_sha256')
    rows = []
    for name in sorted(declared):
        raw = open(os.path.join(shard_dir, name), 'rb').read()
        # if this shard file's bytes do not hash to the manifest's declared sha256, then it is not the labelled shard: refuse.
        if hashlib.sha256(raw).hexdigest() != declared[name]:
            raise ValueError(f'shard {name} sha256 differs from the manifest')
        for line in raw.decode().splitlines():
            r = json.loads(line)
            # if this row's career is not in the requested split's career list, then it is a foreign row: refuse.
            if r['cid'] not in ids:
                raise ValueError(f"row of career {r['cid']!r} is not in split {split!r}")
            rows.append(r)
    # if the rows read are not the manifest's row count, then shards were swapped or truncated consistently with their hashes: refuse.
    if len(rows) != man['rows']:
        raise ValueError(f"read {len(rows)} rows, manifest declares {man['rows']}")
    d = from_rows(rows, split)
    d.dataset_sha256 = man['dataset_sha256']                          # the digest VERIFIED above; reported as-is (never re-read from disk later; Codex r89)
    READ_LOG.append(split)
    return d


def split_by_career(d, every=4):
    """SMOKE ONLY.  Stand-in for train/val: careers whose first-seen index % every == 0 become the 'smoke_val' container, the rest 'train'.  Never by row."""
    order = {}
    for c in d.cid:
        order.setdefault(str(c), len(order))
    k = np.array([order[str(c)] % every == 0 for c in d.cid])
    return d.take(~k, 'train'), d.take(k, 'smoke_val')


def chase_weights(y):
    """Declared loss weight: CHASE_W for label 0 (chase), 1 for every room label."""
    return np.where(np.asarray(y) == 0, CHASE_W, 1.0).astype(np.float32)


# ---------------------------------------------------------------- model: LGN with 11 classes (copy of train.LGN with C -> C_ACT; train.py untouched)
class LGNAct(T.LGN):
    def __init__(self, n_in, layers, width, group, K, seed):
        # same rng draw order as T.LGN, so layer i < last is identical for the same seed; only the last layer is group * C_ACT wide.
        self.rng = np.random.default_rng(seed)
        self.n_in, self.group = n_in, group
        self.tau = group / 3.0
        widths = [width] * (layers - 1) + [group * C_ACT]
        self.layers, prev = [], n_in
        for w in widths:
            L = {"Ca": self.rng.integers(0, prev, (w, K)), "Cb": self.rng.integers(0, prev, (w, K))}
            for name, shape in (("w", (w, 16)), ("ca", (w, K)), ("cb", (w, K))):
                L[name] = self.rng.normal(0, 1, shape).astype(np.float32)
                L["m" + name] = np.zeros(shape, np.float32); L["v" + name] = np.zeros(shape, np.float32)
            self.layers.append(L); prev = w

    def counts(self, out):
        return out.reshape(len(out), C_ACT, self.group).sum(2)

    def fit(self, tr, va, epochs, leg_cols=None, bs=256, lr=0.05, log=print, w=None, keep_params=False, cap=GATE_CAP, hist=None):
        """Train on `tr` (split 'train') ; checkpoint = best validation mean realised gain on `va` ('val' / 'smoke_val').  -> (score, fz, epoch)."""
        _need(tr, TRAIN_SPLITS, 'training rows'); _need(va, CONF_SPLITS, 'checkpoint rows')
        X = tr.X.astype(np.float32); y = tr.y; n = len(X)
        w = chase_weights(y) if w is None else w
        leg = tr.legal(leg_cols); legv = va.legal(leg_cols); Xv = va.X
        step, best = 0, (-np.inf, None, -1)
        for ep in range(epochs):
            idx = self.rng.permutation(n)
            for s in range(0, n, bs):
                bi = idx[s:s + bs]; x, t = X[bi], y[bi]; B = len(t)
                out, cache = self.forward(x)
                z = self.counts(out) / self.tau
                if leg is not None:
                    z = z + np.where(leg[bi], 0.0, -1e9)
                p = T.softmax(z); p[np.arange(B), t] -= 1
                wb = w[bi].astype(np.float32); pw = p * (wb / wb.sum())[:, None] / self.tau
                g = np.repeat(pw[:, :, None], self.group, 2).reshape(B, -1)
                step += 1
                for li in range(len(self.layers) - 1, -1, -1):
                    L = self.layers[li]; acts, XA, XB, a, b, P, Pa, Pb, E = cache[li]
                    dE = np.stack([g.sum(0), (g * a).sum(0), (g * b).sum(0), (g * a * b).sum(0)], 1)
                    dP = dE @ T.POLY.T
                    dw = P * (dP - (P * dP).sum(1, keepdims=True))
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
            pred = predict_act(self, fz, Xv, legv)
            score = float(va.gain[np.arange(len(pred)), pred].mean())
            log(f"  epoch {ep:3d} val realised gain {score:+.6f}  label acc {(pred == va.y).mean():.4f}")
            gates = epoch_gates(self, fz, va, leg_cols)
            log(f"    compiled gates {gates} (cap {cap})")
            if hist is not None:
                hist.append(dict(epoch=ep, val_gain=score, label_acc=float((pred == va.y).mean()), gates=gates, within_cap=bool(gates <= cap)))
            # if this epoch is under-or-at the gate cap AND its validation score is strictly higher than the best so far, then keep it (ties keep the earlier epoch).
            if gates <= cap and score > best[0]:
                best = (score, fz, ep)
                if keep_params:
                    self.best_params = self.get_params()
        # if no epoch compiled within the cap, then refuse (prereg A7: choose among cap-compliant checkpoints; there is none).
        if best[1] is None:
            raise ValueError(f'no epoch compiled to <= {cap} gates')
        return best


def init_model(n_in, layers, width, group, K, seed, params=None):
    if params is None:
        return LGNAct(n_in, layers, width, group, K, seed)
    return LGNAct.from_params(n_in, layers, width, group, K, seed, params)


# ---------------------------------------------------------------- numpy reference of the head
def _top_sec(cnt, leg):
    """top, second, diff of the chip rule: key = count + legal*128; top = argmax (ties lowest); second = argmax with top excluded (ties lowest)."""
    cnt = cnt.astype(np.int64)
    key = cnt if leg is None else cnt + leg * LEGAL_MSB
    top = key.argmax(1)
    k2 = key + 256; k2[np.arange(len(top)), top] -= 256
    sec = k2.argmax(1)
    diff = cnt[np.arange(len(top)), top] - cnt[np.arange(len(top)), sec]
    return top, sec, diff


def predict_act(model, fz, X, leg):
    """The chip's act (0..10) per row."""
    return _top_sec(T.hard_counts(model, fz, X.astype(np.float32)), leg)[0]


def ref_act(model, fz, X, leg, conf_t):
    """Float-model reference of head 'act', packed like simulate(): act | conf << 4."""
    top, _, diff = _top_sec(T.hard_counts(model, fz, X.astype(np.float32)), leg)
    conf = sum((diff >= t).astype(np.int64) for t in conf_t)
    return top | (conf << ACT_BITS)


def pick_conf_t_act(model, fz, va, leg_cols=None):
    """conf_t from VALIDATION only (see header).  -> (t1, t2, t3)."""
    _need(va, CONF_SPLITS, 'conf-threshold rows')
    top, _, diff = _top_sec(T.hard_counts(model, fz, va.X.astype(np.float32)), va.legal(leg_cols))
    real = va.gain[np.arange(len(top)), top]               # realised gain of the chip's act, 0 for chase
    # the largest margin any input can ever have is `group` (top count = group, second = 0), NOT the largest margin seen in validation.
    mmax = int(model.group)
    cmax = int(diff.max()) if len(diff) else 0
    assert cmax <= mmax, (cmax, mmax)
    best_t, best_s = None, 0.0
    for t in range(1, cmax + 1):
        s = float(real[diff >= t].sum())
        # if confident-at-margin-t rows have a strictly higher total realised gain than every smaller margin, then t is the new best (ties keep the smaller t).
        if s > best_s:
            best_t, best_s = t, s
    # if no margin has a positive total validation gain, then the chip is NEVER confident on ANY input: the threshold is above the max possible margin (a branch, never a revert).
    if best_t is None:
        return (mmax + 1,) * 3
    # best_t <= cmax <= mmax, so 2*best_t <= 2*mmax; compile_act adds t to a count in nb+2 bits (2^(nb+2) > 4*group), so every threshold here is encodable.
    return (max(1, best_t // 2), best_t, 2 * best_t)


# ---------------------------------------------------------------- compiler
def epoch_gates(model, fz, va, leg_cols=None):
    """Gate count of the chip this checkpoint would be emitted as (conf_t picked on validation exactly as at emit time)."""
    conf_t = pick_conf_t_act(model, fz, va, leg_cols)
    return len(compile_act(fz, model.n_in, model.group, conf_t, leg_cols, cap=10 ** 9)['gates'])


def check_cap(chip, cap=GATE_CAP):
    """Revert (offline build step) if the netlist has more gates than the declared cap."""
    # if the gate count is above the cap, then this chip may not be built (prereg A7): stop.
    if len(chip['gates']) > cap:
        raise ValueError(f"chip has {len(chip['gates'])} gates > cap {cap}")
    return chip


def _finalize(net, outs, n_in):
    """train.compile_net's tail, verbatim: two inverters per output (outputs = the last gates, in order), prune unreachable gates."""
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
    return gates, final


def compile_act(fz, n_in, group, conf_t, legal_cols=None, cap=GATE_CAP):
    """-> chip dict(n_in, gates, outputs, head='act', nb, conf_t).  Outputs LSB first: act0..act3 (the 4-bit argmax code of the class with the largest popcount, ties ->
    lowest class), conf0, conf1 (binary of #{t in conf_t: count[top] >= count[second] + t}).  legal_cols: 11 input columns (class c is eligible iff that input bit is 1)
    or None (every class always eligible, production)."""
    assert len(conf_t) == 3 and list(conf_t) == sorted(conf_t) and conf_t[0] >= 1, conf_t
    assert legal_cols is None or len(legal_cols) == C_ACT
    net = T.Net(n_in)
    sig = [2 + i for i in range(n_in)]
    for ks, ia, ib in fz:
        sig = [net.op(int(k), sig[a], sig[b]) for k, a, b in zip(ks, ia, ib)]
    assert len(sig) == group * C_ACT, (len(sig), group)
    counts = [T.popcount(net, sig[c * group:(c + 1) * group]) for c in range(C_ACT)]      # class c = group c = act code c
    nb = max(len(p) for p in counts)
    counts = [p + [0] * (nb - len(p)) for p in counts]
    keys = [p + ([] if legal_cols is None else [2 + legal_cols[c]]) for c, p in enumerate(counts)]    # legal bit = MSB
    top, best = T.argmax_keys(net, keys, idxb=ACT_BITS)
    is_top = []
    for c in range(C_ACT):
        e = 1
        for i in range(ACT_BITS):
            bit = top[i] if (c >> i) & 1 else net.NOT(top[i])
            e = net.AND(e, bit)
        is_top.append(e)
    keys2 = [k + [net.NOT(is_top[c])] for c, k in enumerate(keys)]         # not-top = new MSB, above the legal bit
    _, best2 = T.argmax_keys(net, keys2, idxb=ACT_BITS)
    ct, cs = best[:nb], best2[:nb]                                         # count of the top / of the second (low nb bits of the winning keys)
    w = nb + 2
    ge = [net.NOT(T.gt(net, T.add_const(net, cs, t, w), ct + [0] * (w - nb))) for t in conf_t]
    c1 = ge[1]                                                             # thermometer -> binary
    c0 = net.OR(net.AND(ge[0], net.NOT(ge[1])), ge[2])
    gates, final = _finalize(net, list(top) + [c0, c1], n_in)
    assert len(final) == N_OUT
    return check_cap(dict(n_in=n_in, gates=gates, outputs=final, head='act', nb=nb, conf_t=tuple(conf_t)), cap)


def chip_json(name, chip, feature_names, **extra):
    d = dict(name=name, head='act', conf_t=list(chip['conf_t']), nIn=chip['n_in'], nOut=len(chip['outputs']), gates=len(chip['gates']),
             netlist=T.tap02_hex(chip), feature_names=list(feature_names), classes=C_ACT, gate_cap=GATE_CAP, chase_w=CHASE_W)
    d.update(extra)
    assert d['nIn'] == len(d['feature_names'])
    return d


def load_act_chip(path):
    """JSON -> chip dict usable by brain_m3l.eval_chip / brain_p4.ChipsP4 (brain_m3l.load_chip itself only accepts head 'guard')."""
    b = json.load(open(path))
    # if the file is not an 'act' chip with 6 outputs, then refuse: loading a guard chip into the G2 action slot would misread its bits.
    if b['head'] != 'act' or b['nOut'] != N_OUT:
        raise ValueError(f"not an act chip: head {b['head']!r} nOut {b['nOut']}")
    # if the chip has more gates than the cap, then refuse at intake: an over-cap chip must never be evaluated or selected (prereg A7; Codex r88).
    if b['gates'] > GATE_CAP:
        raise ValueError(f"chip has {b['gates']} gates > cap {GATE_CAP}")
    raw = bytes.fromhex(b['netlist'][2:])
    assert len(raw) == 7 * b['gates']
    gates = []
    for i in range(b['gates']):
        rec = raw[7 * i:7 * i + 7]
        assert rec[0] == 0
        gates.append((int.from_bytes(rec[1:4], 'big'), int.from_bytes(rec[4:7], 'big')))
    last = 1 + b['nIn'] + len(gates)
    return dict(n_in=b['nIn'], gates=gates, outputs=list(range(last - b['nOut'] + 1, last + 1)), conf_t=tuple(b['conf_t']),
                feature_names=b['feature_names'])


def verify_act(chip, model, fz, conf_t, sets, leg_cols=None):
    """Mismatches netlist (train.simulate) vs the float model, over every Labeled in `sets`."""
    mism = 0
    for d in sets:
        for s in range(0, len(d), 20000):
            x = d.X[s:s + 20000]
            leg = None if leg_cols is None else x[:, list(leg_cols)].astype(bool)
            mism += int((T.simulate(chip, x) != ref_act(model, fz, x, leg, conf_t)).sum())
    return mism


def emit_act(path, name, model, fz, group, conf_t, feature_names, sets, leg_cols=None, cap=GATE_CAP, **extra):
    """compile -> cap check -> verify == 0 on every set -> write chip JSON.  -> (chip, mismatches)."""
    chip = compile_act(fz, model.n_in, group, conf_t, leg_cols, cap)
    mism = verify_act(chip, model, fz, conf_t, sets, leg_cols)
    assert mism == 0, (name, mism)
    json.dump(chip_json(name, chip, feature_names, **extra), open(path, 'w'))
    return chip, mism


# ---------------------------------------------------------------- candidate architectures (cap study; G2d picks among cap-compliant on VALIDATION)
CONFIGS_ACT = {   # name: (layers, width, group, K)
    'A-S': (3, 160, 8, 8), 'A-M': (3, 240, 8, 8), 'A-M2': (3, 240, 12, 8), 'A-L': (4, 240, 8, 8), 'A-L2': (4, 300, 8, 8), 'A-XL': (3, 320, 10, 8),
    'A-L3': (4, 240, 12, 8), 'A-L4': (4, 300, 12, 8),   # s28: added on Rahul's request (near-cap chips, like G1 4,095 / G3 4,090), declared before training
}


def captable(n_in=219, seed=0):
    """Gate counts of random-init frozen nets (indicative only: a trained net's op mix differs).  -> {name: gates}."""
    out = {}
    for name, (layers, width, group, K) in CONFIGS_ACT.items():
        m = init_model(n_in, layers, width, group, K, seed)
        fz = m.freeze()
        out[name] = len(compile_act(fz, n_in, group, (1, 2, 3), cap=10 ** 9)['gates'])
    return out


# ---------------------------------------------------------------- smoke
def gen_sample(path, ncareers=55):
    """Label ncareers train careers spread over the manifest (g2_label.label_career, K=8, 1 proc) into a jsonl.  NOT the full run."""
    sys.path.insert(0, SIM)
    import g2_label as GL
    ids = GL.train_ids(); t0 = time.time(); n = 0
    brain = GL.label_brain()
    with open(path, 'w') as f:
        for p in GL.spread_positions(ncareers, len(ids)):
            rows, _ = GL.label_career(p, ids[p], brain, K=GL.K_DEFAULT)
            for r in rows:
                f.write(json.dumps(r, sort_keys=True) + '\n'); n += 1
            print(f'career #{p} rows {len(rows)} total {n} {time.time() - t0:.0f}s', flush=True)
    return n


def check_train_rows(rows, manifest_path=None):
    """Rows read from a file must be train careers (round-2 manifest, corpus 20261120): any other cid (val / test / holdout / foreign) -> refuse."""
    man = corpus_manifest(manifest_path)
    ids = set(man['splits']['train']['career_ids'])
    assert D2.CORPUS_SEED == 20261120 and D2.CORPUS_SEED not in FORBIDDEN_SEEDS
    for r in rows:
        # if this row's career is not in the manifest's train list, then it is a val / test / foreign row: refuse.
        if r['cid'] not in ids:
            raise ValueError(f"row of career {r['cid']!r} is not a train career")
    return rows


def smoke(rows_path, outdir, epochs=1, nrows=2000, cfg=(3, 160, 8, 8), seed=1):
    """1 epoch on <= nrows rows of the sample, compile, verify on train + val rows, emit.  Feature names = the existing G2 chip layout."""
    rows = check_train_rows([json.loads(l) for l in open(rows_path)])
    tr, va = split_by_career(from_rows(rows, 'train'))
    tr = tr.take(np.arange(min(nrows, len(tr))))
    layers, width, group, K = cfg
    names = json.load(open(os.path.join(HERE, 'results_r2', 'chip_C3_G2_s2.json')))['feature_names']
    assert tr.X.shape[1] == len(names) == 219
    model = init_model(tr.X.shape[1], layers, width, group, K, seed)
    t0 = time.time()
    score, fz, ep = model.fit(tr, va, epochs, keep_params=True)
    t_fit = time.time() - t0
    conf_t = pick_conf_t_act(model, fz, va)
    os.makedirs(outdir, exist_ok=True)
    chip, mism = emit_act(os.path.join(outdir, 'chip_act_smoke.json'), 'ACT_smoke', model, fz, group, conf_t, names, [tr, va])
    assert set(READ_LOG) <= {'train'}, READ_LOG
    top = predict_act(model, fz, va.X, None)
    return dict(rows_train=len(tr), rows_val=len(va), label_nonchase_train=float((tr.y != 0).mean()), fit_s=round(t_fit, 1), val_score=score, epoch=ep,
                conf_t=conf_t, gates=len(chip['gates']), mismatches=mism, cap=GATE_CAP, val_pred_nonchase=float((top != 0).mean()))


# ---------------------------------------------------------------- G2d: training driver (5 seeds x one arch, val picks checkpoint + conf only)
RUNS_ROOT = '/Users/router/work/router/prep/7-hackathons/2026-11-dec-sprint/okx-xlayer-tapeout/runs'
TRAIN_LABELS = os.path.join(RUNS_ROOT, 's27', 'work', 'g2b-run-data')
VAL_LABELS = os.path.join(RUNS_ROOT, 's28', 'work', 'g2d-val-labels')


def sha256_file(p):
    import hashlib
    return hashlib.sha256(open(p, 'rb').read()).hexdigest()


def train_run(arch, seed, outdir, train_dir=TRAIN_LABELS, val_dir=VAL_LABELS, epochs=30, max_train=None, log=print):
    """One (arch, seed) run: gradient rows = TRAIN labels only (check_train_rows on every row), checkpoint + conf_t on the VAL labels, chip JSON + run JSON in outdir."""
    # if the architecture is not a captable entry, then refuse (G2d picks among the declared candidates only).
    if arch not in CONFIGS_ACT:
        raise ValueError(f'arch {arch!r} is not a captable entry {sorted(CONFIGS_ACT)}')
    del READ_LOG[:]
    t0 = time.time()
    tr = load_split(train_dir, 'train')
    check_train_rows([{'cid': c} for c in tr.cid])                     # every row's career must be a train career
    va = load_split(val_dir, 'val')
    tr_sha, va_sha = tr.dataset_sha256, va.dataset_sha256                # digests verified at load time
    # if the val labels contain any career that the train labels also contain, then the split is broken: refuse (split by career, never by row).
    if set(map(str, tr.cid)) & set(map(str, va.cid)):
        raise ValueError('train and val label sets share a career')
    if max_train is not None:
        tr = tr.take(np.arange(min(max_train, len(tr))))
    layers, width, group, K = CONFIGS_ACT[arch]
    names = json.load(open(os.path.join(HERE, 'results_r2', 'chip_C3_G2_s2.json')))['feature_names']
    assert tr.X.shape[1] == len(names) == 219
    model = init_model(219, layers, width, group, K, seed)
    hist = []
    score, fz, ep = model.fit(tr, va, epochs, log=log, hist=hist)
    t_fit = time.time() - t0
    conf_t = pick_conf_t_act(model, fz, va)
    os.makedirs(outdir, exist_ok=True)
    cpath = os.path.join(outdir, f'chip_act_{arch}_s{seed}.json')
    chip, mism = emit_act(cpath, f'ACT_{arch}_s{seed}', model, fz, group, conf_t, names, [tr, va], seed=seed, arch=arch, epoch=ep, val_gain=score)
    # if anything other than train / val labels was read, then refuse: the run is void.
    assert set(READ_LOG) <= {'train', 'val'}, READ_LOG
    out = dict(seed=seed, arch=arch, epoch=ep, epochs_run=epochs, conf_t=list(conf_t), gates=len(chip['gates']), mismatches=mism, val_gain=score,
               sha256=sha256_file(cpath), chip=os.path.basename(cpath), history=hist, rows_train=len(tr), rows_val=len(va), READ_LOG=list(READ_LOG),
               train_dataset_sha256=tr_sha, val_dataset_sha256=va_sha, wall_s=round(time.time() - t0, 1), fit_s=round(t_fit, 1))
    json.dump(out, open(os.path.join(outdir, f'run_{arch}_s{seed}.json'), 'w'), indent=1)
    return out


# ---------------------------------------------------------------- G2d: validation escape (selection)
_BR = {}


def _g2l_brain(chip_path):
    """ChipsG2L = FULL (C3 s2) G1/G3 chips + the act chip in the G2 slot (as test_j; slot 1 = G2).  Cached per process, keyed by path AND file sha256
    (a rewritten chip file is a different brain; Codex r89)."""
    key = (chip_path, sha256_file(chip_path))
    if key not in _BR:
        import g2_target as GT, brain_m3l as B, eval_r2 as R
        loaded = load_act_chip(chip_path)
        chips = list(R.chipset('C3', 2)); chips[1] = loaded
        _BR[key] = GT.ChipsG2L(chips, lambda bits, c=loaded: B.eval_chip(c, bits))
    return _BR[key]


def run_career_g2l(args):
    """Mirror of eval_step5.run_career (setting C_FULL: casual, fade v4, nbmode 'mode', no forfeit) with the closed loop g2_target.play_career_g2 + provider learned.
    args = (chip_path, cid, t, orderidx, seed, reps).  -> dict(escaped runs, runs, per-mode escaped / runs)."""
    import g2_target as GT, eval_modes as EM, eval_r2 as R, data_r2 as D2_
    import g2_label as GL
    chip_path, cid, t, k, seed, reps = args
    ml = [EM.ORDERS[k][r % 3] for r in range(EM.NRUNS)]
    esc = 0; pm = {m: [0, 0] for m in EM.MODES3}
    for r in range(reps):
        e, n, _, per = GT.play_career_g2(cid, t, _g2l_brain(chip_path), ml, 'casual', D2_, seed=seed, nruns=EM.NRUNS, goff=r * R.REP_STEP, nbmode='mode',
                                         forget=dict(GL.FADE_V4), provider=GT.learned, detail=True)
        esc += e
        for m, b in per:
            pm[m][0] += int(b); pm[m][1] += 1
    return dict(esc=esc, runs=EM.NRUNS * reps, pm=pm)


def run_career_full(args):
    """FULL (no G2L) reference: eval_step5.run_career itself, setting 'C_FULL'.  -> same dict as run_career_g2l (counts re-derived from the per-career means)."""
    import eval_step5 as ES, g2_label as GL
    _, cid, t, k, seed, reps = args
    r = ES.run_career(('C_FULL', ES.CONF_SETTINGS['C_FULL'], cid, t, k * 10, seed, reps, dict(GL.FADE_V4)))
    n = ES.NRUNS * reps
    pm = {m: [round(r[m] * (ES.NRUNS // 3) * reps), (ES.NRUNS // 3) * reps] for m in ES.MODES3}
    return dict(esc=round(r['mean'] * n), runs=n, pm=pm)


def val_jobs(chip_path, ncareers=None, reps=1, split='val'):
    """Job tuples over the round-2 VAL careers (first ncareers in manifest order when given).  Refuses any split but 'val' and any forbidden corpus seed."""
    sys.path.insert(0, SIM)
    import g2_label as GL
    # if the split is not 'val', or the corpus seed is a forbidden / non-round-2 seed, then refuse: selection runs on the round-2 validation careers only.
    if split != 'val' or D2.CORPUS_SEED in FORBIDDEN_SEEDS or D2.CORPUS_SEED != 20261120:
        raise ValueError(f'valesc refuses split {split!r} / corpus {D2.CORPUS_SEED}')
    ids = GL.split_ids('val'); n = len(ids) if ncareers is None else min(ncareers, len(ids))
    jobs = []
    for i in range(n):
        seed, _ = GL.career_args(i, ids[i], 'val')                      # leak guard (val position i)
        jobs.append((chip_path, ids[i], ids[i].rsplit('#', 1)[0], i % 6, seed, reps))
    return jobs


def summarize_esc(rows):
    esc = sum(r['esc'] for r in rows); runs = sum(r['runs'] for r in rows)
    pm = {}
    for r in rows:
        for m, (e, n) in r['pm'].items():
            a = pm.setdefault(m, [0, 0]); a[0] += e; a[1] += n
    return dict(esc=esc, runs=runs, rate=esc / runs, per_mode={m: v[0] / v[1] for m, v in pm.items()})


def select_seed(results):
    """results: [(seed, escaped_runs)] (every chip played the SAME runs) -> the seed with the lowest val escape; ties -> lower seed (prereg 4).  Integer compare, no float ties."""
    return min(results, key=lambda r: (r[1], r[0]))[0]


SEEDS5 = (1, 2, 3, 4, 5)


def _intake(chip_paths):
    """Cap check on every chip (load_act_chip raises when over cap) -> [(seed, arch)] from the chip files."""
    out = []
    for p in chip_paths:
        load_act_chip(p)
        b = json.load(open(p))
        out.append((b.get('seed'), b.get('arch')))
    return out


def _play_all(chip_paths, procs, ncareers, reps, log, with_full=True):
    assert 1 <= procs <= 3, 'at most 3 processes'
    from multiprocessing import Pool
    t0 = time.time(); out = dict(chips={})
    def play(fn, jobs):
        if procs == 1:
            return [fn(j) for j in jobs]
        with Pool(procs) as pool:
            return pool.map(fn, jobs, chunksize=1)
    if with_full:
        out['full'] = summarize_esc(play(run_career_full, val_jobs('FULL', ncareers, reps)))
        log(f'FULL (no G2L): escape {100 * out["full"]["rate"]:.2f}%  per mode {out["full"]["per_mode"]}  [{time.time() - t0:.0f}s]')
    for p in chip_paths:
        s = summarize_esc(play(run_career_g2l, val_jobs(p, ncareers, reps)))
        b = json.load(open(p))
        out['chips'][p] = dict(s, seed=b.get('seed'), arch=b.get('arch'), gates=b['gates'])
        log(f'FULL_G2L {os.path.basename(p)} arch {b.get("arch")} seed {b.get("seed")} gates {b["gates"]}: escape {100 * s["rate"]:.2f}% ({s["esc"]}/{s["runs"]}) per mode {s["per_mode"]}  [{time.time() - t0:.0f}s]')
    return out


def valesc(chip_paths, procs=1, ncareers=None, reps=5, log=print):
    """Escape of FULL (reference) and of FULL_G2L per chip on the VAL careers.  -> dict(full=..., chips={path: ...}[, selected=seed]).
    'selected' is announced ONLY for a production selection: every chip within the cap, seeds exactly {1..5} (distinct), one arch, the full val population (ncareers None)."""
    info = _intake(chip_paths)
    out = _play_all(chip_paths, procs, ncareers, reps, log)
    seeds = [sd for sd, _ in info]
    # if the seeds are not exactly 1..5 once each, or the chips mix archs (or have none), or only a subset of val careers was played, then print numbers but select nothing.
    ok = sorted(seeds, key=lambda x: (x is None, x)) == list(SEEDS5) and len({ar for _, ar in info}) == 1 and info[0][1] is not None and ncareers is None
    if ok:
        out['selected'] = select_seed([(out['chips'][p]['seed'], out['chips'][p]['esc']) for p in chip_paths])
        log(f'SELECTED seed {out["selected"]} (lowest val escape, ties -> lower seed)')
    else:
        log(f'no selection: needs 5 distinct seeds {SEEDS5} of ONE arch on the full val population (got seeds {seeds}, ncareers {ncareers})')
    return out


def select_arch(results):
    """results: [(arch, gates, escaped_runs)] (same runs) -> arch with the lowest escape; ties -> fewer gates, then arch name."""
    return min(results, key=lambda r: (r[2], r[1], r[0]))[0]


def archscreen(chip_paths, procs=1, ncareers=None, reps=5, log=print):
    """One seed-1 chip per arch on the VAL careers -> lowest escape (ties: fewer gates, then name).  'selected_arch' only for the full val population."""
    info = _intake(chip_paths)
    # if a chip is not seed 1, or two chips share an arch, then refuse: the screen is one seed-1 chip per arch.
    if any(sd != 1 for sd, _ in info) or any(ar is None for _, ar in info) or len({ar for _, ar in info}) != len(info):
        raise ValueError(f'archscreen needs one seed-1 chip per arch, got {info}')
    out = _play_all(chip_paths, procs, ncareers, reps, log, with_full=False)
    if ncareers is None:
        out['selected_arch'] = select_arch([(c['arch'], c['gates'], c['esc']) for c in out['chips'].values()])
        log(f'SELECTED arch {out["selected_arch"]} (lowest val escape, ties -> fewer gates, then name)')
    else:
        log('no selection: ncareers given (subset of val)')
    return out


def _opt(argv, name, default, cast=str):
    return cast(argv[argv.index(name) + 1]) if name in argv else default


if __name__ == '__main__':
    cmd = sys.argv[1] if len(sys.argv) > 1 else ''
    if cmd == 'gen':
        print('rows', gen_sample(sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 55))
    elif cmd == 'smoke':
        print(json.dumps(smoke(sys.argv[2], sys.argv[3]), indent=1))
    elif cmd == 'train':
        a = sys.argv
        r = train_run(a[2], int(a[3]), a[4], _opt(a, '--train-dir', TRAIN_LABELS), _opt(a, '--val-dir', VAL_LABELS), _opt(a, '--epochs', 30, int), _opt(a, '--max-train', None, int))
        print(json.dumps({k: v for k, v in r.items() if k != 'history'}, indent=1))
    elif cmd in ('valesc', 'archscreen'):
        a = sys.argv[2:]
        paths = []
        skip = False
        for i, x in enumerate(a):
            if skip:
                skip = False
            elif x.startswith('--'):
                skip = True
            else:
                paths.append(x)
        (valesc if cmd == 'valesc' else archscreen)(paths, _opt(a, '--procs', 1, int), _opt(a, '--ncareers', None, int), _opt(a, '--reps', 5, int))
    elif cmd == 'captable':
        print(json.dumps(captable(), indent=1))
    else:
        sys.exit(__doc__)
