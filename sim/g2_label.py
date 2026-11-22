"""G2 learned-target experiment, chunk G2a: the counterfactual labeler (prereg v2 A4, A5, A9).  NEW FILE; plays/replays only, no training.

For one pre-move state (a snapshot) every candidate G2 action 0..10 (11..15 alias 0) is replayed on TURN 1 only (turn 2 = M0 G2, action 0) and scored by
    E(a) = P(c1) + E_s1[ 1(no c1) * P(c2 | s1) ]          P(at least one team catch in turns 1-2)
  * P(c1): EXACT over the hide words and place() bits (g2_target.catch_prob7 / outcomes), for the player move the candidate's view induces.
  * second term: K paired samples of the turn-1 seed (the SAME K seeds for every candidate); P(c2 | s1) exact (action 0, player move from the
    player's own rng copy continued).  Variance-reduced and unbiased, NOT exact.
  * paired: every candidate starts from identical copies of the player's rng / params / memory, and shares the K sample seeds.
  * dedupe: candidates with the same key (the player's reaction move + player state after it + every hide-word outcome plan incl. stun/near
    inputs) are evaluated once; the key subsumes the displayed look (observation), a look that does not change the player's move changes nothing.
  * all arithmetic is Fraction, so ties are exact.
label = argmax_a (E(a) - E(0)); ties -> lowest id; non-positive -> 0.   Confidence is evaluated at conf=3 (calibration is chunk G2c/val).
Replay isolation: the live snapshot objects are never touched (deepcopy of st / p / mem / pmem, rng state copies, a private brain object with its own
view cache).  The 219 chip inputs of a row come from chip_inputs(): pre-roll state only, no seed, no hide word.
"""
import os, sys, copy, json, hashlib, random, time
from fractions import Fraction
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import ref, hive3, hive6, maps, modes
import bots_modes as B
import data as D
import data_r2 as D2
import eval_modes as EM
import eval_r2 as R
import brain_p4 as BP
import g2_target as T
from hive3 import G1, G2, G3, GUARDS
from ref import ACTIVE

M, P0 = maps.HOUSE, hive3.DEFAULT
ACTS = tuple(range(11))                 # 0 = M0 G2, 1..10 = room 0..9 (11..15 alias 0, never a label)
CONF = 3
K_DEFAULT = 8
SPECIAL = ('strong', 'mode_feinter', 'feint_ctrl')
LABEL_TAG = 'outguardx-g2-label-v1'
ORDERS = EM.ORDERS
NRUNS = EM.NRUNS


# ------------------------------------------------------------------ helpers
def sample_seeds(cid, run, turn, K=K_DEFAULT):
    """K 256-bit turn-1 seeds, a pure function of the row id (shared by every candidate of the row)."""
    return [int.from_bytes(hashlib.sha256(f'{LABEL_TAG}|{cid}|{run}|{turn}|{k}'.encode()).digest(), 'big') for k in range(K)]


def choose_label(gains):
    """gains {act: Fraction gain over action 0} for acts 1..10 -> label.  Ties -> lowest id; non-positive -> 0."""
    best, bg = 0, Fraction(0)
    for a in sorted(gains):
        if a > 0 and gains[a] > bg:
            best, bg = a, gains[a]
    return best


def replay_brain(brain):
    """A private ChipsP4 sharing the (read-only) chips but with its own view cache and bit buffers."""
    rb = copy.copy(brain)
    rb.off = set(brain.off)
    rb.last_bits = [None] * 3; rb.last_out = [None] * 3
    rb._key = None; rb._val = None
    return rb


def chip_inputs(brain, M, st, nb, cs, P):
    """The 219 input bits of the G2 chip for this pre-move state: the base (M0, pre-roll) briefing only."""
    base = hive3.briefing(M, st, nb, P)
    return brain.live_bits(M, st, nb, cs, base, P, G2)


def _stun_sig(o):
    """The only way T_eff / conf_eff reach the result is the stun test (confident, placed by plan on T): keep T only where that can fire."""
    return tuple((e[0], o['T_eff'][e[0]]) for e in o['plan'] if e[0] in GUARDS and o['conf_eff'][e[0]] and e[1] == o['T_eff'][e[0]])


def _catch_from(M, st, P, outs, d):
    total = Fraction(0)
    for w, o in outs:
        safe = Fraction(1)
        for e in o['plan']:
            safe *= 1 - B._p_guard_catches(M, st, P, e, d)
        total += w * (1 - safe)
    return total


# ------------------------------------------------------------------ the labeler
def label_row(snap, K=K_DEFAULT, conf=CONF, seeds=None, acts=ACTS, dedupe=True):
    """snap: dict(M, P, brain, st, nb, cs, p, mem, pmem, rng, mode, shown, player, kind, pol, cid, run, turn) -- live objects, NOT modified.
    -> dict(label, E {act: Fraction}, P1 {act: exact turn-1 catch prob}, gain {act: Fraction}, groups [[acts...]], n_unique)."""
    M_, P = snap['M'], snap['P']
    mode, shown, kind, pol = snap['mode'], snap['shown'], snap['kind'], snap['pol']
    assert snap['ctype'] not in SPECIAL, 'labels only for pol.act player types'
    rb = replay_brain(snap['brain'])
    st = copy.deepcopy(snap['st']); nb = copy.deepcopy(snap['nb']); cs = copy.deepcopy(snap['cs'])
    p0 = copy.deepcopy(snap['p']); mem0 = copy.deepcopy(snap['mem']); pmem0 = copy.deepcopy(snap['pmem'])
    rng_state = snap['rng'].getstate()
    seeds = sample_seeds(snap['cid'], snap['run'], snap['turn'], K) if seeds is None else list(seeds)
    K = len(seeds)
    view = hive6.briefing(M_, st, nb, cs, P, rb)

    def fresh_player():
        r = random.Random(); r.setstate(rng_state)
        return copy.deepcopy(p0), copy.deepcopy(mem0), copy.deepcopy(pmem0), r

    keys = {}; order = []                                # key -> [acts]
    info = {}
    for a in acts:
        g2 = (a, conf)
        g2t = T.target_of(M_, st, view, g2)
        lk = T.look7(kind, M_, st, nb, cs, P, rb, mode, shown, g2)
        outs = T.outcomes(M_, st, view, P, mode, shown, g2t, g2[1])
        p, mem, pmem, rng = fresh_player()
        mv = pol.act(p, st, lk, nb, mem, pmem, rng)       # the player's reaction to what this candidate shows
        # key: everything the evaluation reads = the move, the player state after it (turn 2 continues from it) and every hide-word outcome
        # (weights, plan, stun/near inputs, representative words).  Equal key -> identical estimate, whatever the displayed look.
        key = (mv, rng.getstate(), repr(p), repr(mem), repr(pmem),
               tuple((w, tuple(o['plan']), _stun_sig(o), o['top_final'][G1], tuple(sorted(o['rolls'].items()))) for w, o in outs))
        if not dedupe:
            key = (a,) + key
        if key not in keys:
            keys[key] = []; order.append(key)
            info[key] = (g2, mv, (p, mem, pmem, rng), outs)
        keys[key].append(a)

    Ek = {}; P1k = {}
    for key in order:
        g2, mv, (p, mem, pmem, rng), outs = info[key]
        d = hive3.dest3(M_, st['room'], mv, st['opening'], P)
        p1 = _catch_from(M_, st, P, outs, d)
        acc = Fraction(0)
        for sd in seeds:
            st1, nb1, cs1, ev = T.resolve7(M_, st, nb, cs, mv, sd, P, rb, mode, shown, g2)
            if ev['caught'] or st1['status'] != ACTIVE:
                continue
            pk, memk, pmemk = copy.deepcopy(p), copy.deepcopy(mem), copy.deepcopy(pmem)
            rk = random.Random(); rk.setstate(rng.getstate())
            memk['k'] += 1
            shown2 = modes.shown_guard(st1, mode, snap['player'], snap['run'], sd)
            lk2 = T.look7(kind, M_, st1, nb1, cs1, P, rb, mode, shown2, T.NO_TARGET)
            mv2 = pol.act(pk, st1, lk2, nb1, memk, pmemk, rk)
            view2 = hive6.briefing(M_, st1, nb1, cs1, P, rb)
            acc += T.catch_prob7(M_, st1, view2, P, mode, shown2, mv2, None)
        Ek[key] = p1 + acc / K; P1k[key] = p1
    E = {a: Ek[k] for k in order for a in keys[k]}
    P1 = {a: P1k[k] for k in order for a in keys[k]}
    gain = {a: E[a] - E[0] for a in acts}
    return dict(label=choose_label({a: g for a, g in gain.items() if a > 0}), E=E, P1=P1, gain=gain,
                groups=[keys[k] for k in order], n_unique=len(order))


# ------------------------------------------------------------------ careers (train identities only)
def train_ids():
    """Round-2 TRAIN career ids, in manifest order.  Reads ONLY splits.train of the manifest."""
    man = json.load(open(os.path.join(D2.OUTDIR, 'manifest.json')))
    assert man['corpus_seed'] == D2.CORPUS_SEED == 20261120
    return list(man['splits']['train']['career_ids'])


def career_args(i, cid):
    """(seed, mode list) of train career at manifest position i: seed = round-2 corpus seed, orders ORDERS[i % 6] interleaved over 12 runs."""
    seed = D2.career_seed(cid)
    assert D2.CORPUS_SEED not in T.FORBIDDEN_CORPORA
    o = ORDERS[i % 6]
    return seed, [o[r % 3] for r in range(NRUNS)]


def label_brain():
    """FULL G1/G3 chips (C2 s2), G2 slot = M0 view (off) -- the labeling stack.  The G2 slot keeps a chip object only for the input layout."""
    return BP.ChipsP4(R.chipset('C3', 2), off={1})


FADE_V4 = {'easy': 'none', 'medium': 'soft', 'hard': 'full'}


def label_career(i, cid, brain, want=None, K=K_DEFAULT, with_inputs=True):
    """Replay train career i (12 runs, interleaved modes, fade v4, G2 = action 0) and label every row (or rows whose running index is in `want`).
    -> (rows, nrows).  Row = dict(cid, run, turn, mode, shown, label, n_unique, gain (float list over acts), inputs (219-char 0/1 string))."""
    seed, ml = career_args(i, cid)
    t = cid.rsplit('#', 1)[0]
    rows = []; ctr = [0]

    def on_row(snap):
        j = ctr[0]; ctr[0] += 1
        if want is not None and j not in want:
            return
        r = label_row(snap, K)
        row = dict(cid=cid, run=snap['run'], turn=snap['turn'], mode=snap['mode'], shown=snap['shown'], label=r['label'],
                   n_unique=r['n_unique'], gain=[float(r['gain'][a]) for a in ACTS])
        if with_inputs:
            row['inputs'] = ''.join(map(str, chip_inputs(snap['brain'], snap['M'], snap['st'], snap['nb'], snap['cs'], snap['P'])))
        rows.append(row)
    T.play_career_g2(cid, t, brain, ml, 'casual', D2, seed=seed, nruns=NRUNS, nbmode='mode', forget=dict(FADE_V4), on_row=on_row)
    return rows, ctr[0]


def count_career(args):
    """Rows of one train career without labeling (replay only)."""
    i, cid = args
    seed, ml = career_args(i, cid)
    t = cid.rsplit('#', 1)[0]
    n = [0]
    T.play_career_g2(cid, t, label_brain(), ml, 'casual', D2, seed=seed, nruns=NRUNS, nbmode='mode', forget=dict(FADE_V4),
                     on_row=lambda s: n.__setitem__(0, n[0] + 1))
    return n[0]
