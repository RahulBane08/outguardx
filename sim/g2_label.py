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


def replay_step(rb, M_, st, nb, cs, mv, sd, P, mode, shown, g2):
    """One replayed turn: the v5-G2 resolve on the labeler's PRIVATE copies of st / nb / cs and its private brain `rb` (resolve7 is pure)."""
    return T.resolve7(M_, st, nb, cs, mv, sd, P, rb, mode, shown, g2)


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
        # key: everything the evaluation reads = the move, the displayed look (observations), the player state after it (turn 2 continues from it) and every hide-word outcome
        # (weights, plan, stun/near inputs, representative words).  Equal key -> identical estimate, whatever the displayed look.
        key = (mv, repr(lk), rng.getstate(), repr(p), repr(mem), repr(pmem),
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
            st1, nb1, cs1, ev = replay_step(rb, M_, st, nb, cs, mv, sd, P, mode, shown, g2)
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
LABEL_SPLITS = ('train', 'val')          # the only splits this module may label; 'test' and every holdout seed are refused


def split_ids(split):
    """Round-2 career ids of `split` ('train' or 'val'), in manifest order.  Reads ONLY splits[split] of the manifest."""
    # if the requested split is not train or val (test, holdout, anything else), then refuse before opening the manifest (a stop, not a branch).
    if split not in LABEL_SPLITS:
        raise ValueError(f'leak guard: split {split!r} may not be labelled (only {LABEL_SPLITS})')
    man = json.load(open(os.path.join(D2.OUTDIR, 'manifest.json')))
    assert man['corpus_seed'] == D2.CORPUS_SEED == 20261120
    return list(man['splits'][split]['career_ids'])


def train_ids():
    """Round-2 TRAIN career ids, in manifest order.  Reads ONLY splits.train of the manifest."""
    return split_ids('train')


FORBIDDEN_SEEDS = frozenset({20261121, 20261122, 20261125, 20261127})   # 21 Nov val/other, 22 dev, 25 G2 holdout, 27 G1/G3 holdout
_TRAIN = []
_SPLIT_LISTS = {}


def _train_list():
    if not _TRAIN:
        _TRAIN.append(train_ids())
    return _TRAIN[0]


def _split_list(split):
    if split == 'train':
        return _train_list()
    if split not in _SPLIT_LISTS:
        _SPLIT_LISTS[split] = split_ids(split)
    return _SPLIT_LISTS[split]


def leak_guard(i, cid, corpus_seed=None, split='train'):
    """Refuse anything that is not a round-2 career of `split` ('train' default, or 'val') at its manifest position (raises ValueError, a revert-style stop: a leak must never be silently skipped)."""
    corpus_seed = D2.CORPUS_SEED if corpus_seed is None else corpus_seed
    # if the corpus seed is in the forbidden set, or is not the round-2 train corpus seed 20261120, then this is not train data: refuse.
    if corpus_seed in FORBIDDEN_SEEDS or corpus_seed != 20261120:
        raise ValueError(f'leak guard: corpus seed {corpus_seed} is not the round-2 train corpus')
    ids = _split_list(split)       # raises for any split other than train / val
    # if position i is outside the requested split's list, or the id at position i is not this career id, then it is another split's / foreign id (or a wrong mode order): refuse.
    if not (0 <= i < len(ids)) or ids[i] != cid:
        raise ValueError(f'leak guard: {cid!r} is not train career #{i}')


def career_args(i, cid, split='train'):
    """(seed, mode list) of the `split` career at manifest position i: seed = round-2 corpus seed, orders ORDERS[i % 6] interleaved over 12 runs."""
    leak_guard(i, cid, split=split)
    seed = D2.career_seed(cid)
    o = ORDERS[i % 6]
    return seed, [o[r % 3] for r in range(NRUNS)]


_CHIPS = []


def label_brain():
    """FULL G1/G3 chips (C2 s2), G2 slot = M0 view (off) -- the labeling stack.  The G2 slot keeps a chip object only for the input layout."""
    if not _CHIPS:
        _CHIPS.append(R.chipset('C3', 2))
    return BP.ChipsP4(_CHIPS[0], off={1})


FADE_V4 = {'easy': 'none', 'medium': 'soft', 'hard': 'full'}


def label_career(i, cid, brain, want=None, K=K_DEFAULT, with_inputs=True, tick=None, split='train'):
    """Replay train career i (12 runs, interleaved modes, fade v4, G2 = action 0) and label every row (or rows whose running index is in `want`).
    -> (rows, nrows).  Row = dict(cid, run, turn, mode, shown, label, n_unique, gain (float list over acts), inputs (219-char 0/1 string))."""
    seed, ml = career_args(i, cid, split)
    t = cid.rsplit('#', 1)[0]
    rows = []; ctr = [0]

    def on_row(snap):
        j = ctr[0]; ctr[0] += 1
        if want is not None and j not in want:
            return
        t0 = time.perf_counter()
        r = label_row(snap, K)
        if tick is not None:
            tick.append(time.perf_counter() - t0)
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


# ------------------------------------------------------------------ dataset builder, cost estimate, STOP-rule sample (no full run here)
def _count_job(pos):
    ids = _train_list()
    return pos, count_career((pos, ids[pos]))


def _label_job(args):
    pos, want, K = args
    ids = _train_list()
    tick = []
    rows, n = label_career(pos, ids[pos], label_brain(), want=want, K=K, tick=tick)
    return pos, rows, n, tick


def _pmap(fn, jobs, procs):
    assert 1 <= procs <= 3, 'at most 3 processes (brief)'
    if procs == 1:
        return [fn(j) for j in jobs]
    from multiprocessing import Pool
    with Pool(procs) as pool:
        return pool.map(fn, jobs, chunksize=1)


def spread_positions(n, total):
    """n train positions spread evenly over [0, total) (first = 0)."""
    return [k * total // n for k in range(n)]


def count_all(procs=3, positions=None):
    """Re-derive the row count by replay only.  -> {pos: rows}."""
    ids = _train_list()
    positions = range(len(ids)) if positions is None else positions
    return dict(_pmap(_count_job, list(positions), procs))


def sample_rows(n_rows, counts, procs=3, K=K_DEFAULT, ncareers=100):
    """~n_rows rows spread over ncareers train careers (row index j % stride == 0).  -> (rows, per-row seconds list)."""
    ids = _train_list()
    pos = spread_positions(ncareers, len(ids))
    per = max(1, round(sum(counts[p] for p in pos) / n_rows))
    want = frozenset(range(0, 100000, per))
    out = _pmap(_label_job, [(p, want, K) for p in pos], procs)
    rows = [r for _, rs, _, _ in out for r in rs]
    ticks = [t for _, _, _, tk in out for t in tk]
    return rows, ticks


def label_hist(rows):
    """label histogram: overall, by mode, by type; non-chase fraction."""
    h = {'all': [0, 0], 'mode': {}, 'type': {}, 'label': {}}
    for r in rows:
        nc = int(r['label'] != 0)
        t = r['cid'].rsplit('#', 1)[0]
        for k, key in (('all', None), ('mode', r['mode']), ('type', t)):
            c = h['all'] if k == 'all' else h[k].setdefault(key, [0, 0])
            c[0] += nc; c[1] += 1
        h['label'][r['label']] = h['label'].get(r['label'], 0) + 1
    return h


def build_dataset(positions, out_path, K=K_DEFAULT, procs=3):
    """Label EVERY row of the given train positions -> JSONL file (+ .manifest.json with sha256 and the label histogram).  Used by the (separate) G2b-run step."""
    out = _pmap(_label_job, [(p, None, K) for p in positions], procs)
    rows = [r for _, rs, _, _ in sorted(out, key=lambda x: x[0]) for r in rs]
    with open(out_path, 'w') as f:
        for r in rows:
            f.write(json.dumps(r, sort_keys=True) + '\n')
    h = hashlib.sha256(open(out_path, 'rb').read()).hexdigest()
    man = dict(tag=LABEL_TAG, K=K, positions=list(positions), rows=len(rows), sha256=h, hist=label_hist(rows),
               corpus_seed=D2.CORPUS_SEED, split='train')
    json.dump(man, open(out_path + '.manifest.json', 'w'), indent=1, sort_keys=True)
    return man


def plan_cost(total_rows, ms_per_row, procs=3, eff=0.8, cap_h=3.0):
    """-> (wall hours for the full run at `procs`, plan).  Plan = 'FULL' iff full wall <= cap_h, else 'SUBSAMPLE even-indexed train careers'."""
    wall = total_rows * ms_per_row / 1000 / 3600 / (procs * eff)
    # if the full-run wall time is within the 3 h cap, then run all train careers; otherwise fall back to the pre-declared even-indexed subsample.
    return wall, ('FULL' if wall <= cap_h else 'SUBSAMPLE (even-indexed train careers: i % 2 == 0)')



def diagnostic_k(counts, n_rows=200, ncareers=40, seed_tag='g2b2-diag-v1', Ks=(8, 32), Kbig=128):
    """REPORT-ONLY winner's-curse check (not used by the labeler).  Fixed row sample (careers spread over train, row j % stride == 0); for every row:
    label at K=8 and K=32 with INDEPENDENT paired seed sets (tag-salted, distinct per K), then the K=8 winner's gain re-evaluated at K=128 (third set)."""
    ids = _train_list()
    pos = spread_positions(ncareers, len(ids))
    per = max(1, round(sum(counts[p] for p in pos) / n_rows)); want = frozenset(range(0, 100000, per))
    res = []

    for p in pos:
        cid = ids[p]; seed, ml = career_args(p, cid); ctr = [0]; t = cid.rsplit('#', 1)[0]

        def on_row(snap):
            j = ctr[0]; ctr[0] += 1
            if j not in want:
                return
            ss = {K: sample_seeds(f'{seed_tag}|K{K}|{cid}', snap['run'], snap['turn'], K) for K in (*Ks, Kbig)}
            r8 = label_row(snap, seeds=ss[Ks[0]]); r32 = label_row(snap, seeds=ss[Ks[1]])
            a = r8['label']
            g128 = 0.0
            if a != 0:
                r128 = label_row(snap, seeds=ss[Kbig], acts=(0, a)); g128 = float(r128['gain'][a])
            res.append((r8['label'], r32['label'], float(r8['gain'][a]) if a else 0.0, g128))
        play_career_g2_label(cid, t, ml, seed, on_row)
    return res


def play_career_g2_label(cid, t, ml, seed, on_row):
    T.play_career_g2(cid, t, label_brain(), ml, 'casual', D2, seed=seed, nruns=NRUNS, nbmode='mode', forget=dict(FADE_V4), on_row=on_row)


def _sha_file(p):
    return hashlib.sha256(open(p, 'rb').read()).hexdigest()


def _shard_job(args):
    """Label every row of the train positions [lo, hi) -> shard file (sorted by position); returns (shard idx, rows, label counts, seconds)."""
    idx, lo, hi, K, outdir, split = args
    t0 = time.time(); ids = _split_list(split); rows = []
    for p in range(lo, hi):
        rows += label_career(p, ids[p], label_brain(), K=K, split=split)[0]
    path = os.path.join(outdir, f'shard-{idx:03d}.jsonl')
    with open(path + '.tmp', 'w') as f:
        for r in rows:
            f.write(json.dumps(r, sort_keys=True) + '\n')
    os.replace(path + '.tmp', path)
    return idx, len(rows), time.time() - t0


def run_full(outdir, K=K_DEFAULT, procs=3, chunk=20, min_free_gb=3.0, check_s=900, split='train', limit=None):
    """FULL label run over ALL careers of `split` ('train' default; 'val' = G2d validation labels), leak guard on inside label_career, shard files + manifest.json
    (sha256 of inputs, code, shards, git HEAD; manifest split = `split`).  limit: first N careers only (dry run; manifest records it)."""
    import subprocess, shutil
    assert procs <= 3
    os.makedirs(outdir, exist_ok=True)
    ids = _split_list(split); n = len(ids) if limit is None else min(limit, len(ids))
    jobs = [(i, lo, min(lo + chunk, n), K, outdir, split) for i, lo in enumerate(range(0, n, chunk))]
    def free_gb():
        return shutil.disk_usage(outdir).free / 2 ** 30
    # if free disk is below the 3 GB floor before starting, then refuse (stop rule from the coordinator).
    assert free_gb() >= min_free_gb, f'disk {free_gb():.1f} GB < {min_free_gb}'
    from multiprocessing import Pool
    t0 = time.time(); last = t0; done = {}
    with Pool(procs) as pool:
        for idx, nr, secs in pool.imap_unordered(_shard_job, jobs):
            done[idx] = nr
            print(f'shard {idx:3d} rows {nr:6d} {secs:6.0f}s  done {len(done)}/{len(jobs)} rows {sum(done.values())} elapsed {time.time()-t0:.0f}s free {free_gb():.1f} GB', flush=True)
            # if 15 minutes passed since the last disk check and free space is under the floor, then stop the run (pool terminated by the with-block).
            if time.time() - last >= check_s:
                last = time.time()
                if free_gb() < min_free_gb:
                    pool.terminate(); raise SystemExit(f'STOP: disk {free_gb():.1f} GB < {min_free_gb}')
    wall = time.time() - t0
    rows_hist = []
    shards = {}
    for i in range(len(jobs)):
        p = os.path.join(outdir, f'shard-{i:03d}.jsonl'); shards[os.path.basename(p)] = _sha_file(p)
        for line in open(p):
            r = json.loads(line); rows_hist.append(dict(cid=r['cid'], mode=r['mode'], label=r['label']))
    h = label_hist(rows_hist)
    allsha = hashlib.sha256(''.join(shards[k] for k in sorted(shards)).encode()).hexdigest()
    sim = HERE
    code = {f: _sha_file(os.path.join(sim, f)) for f in ('g2_label.py', 'g2_target.py', 'modes.py', 'hive.py', 'hive2.py', 'hive3.py', 'hive6.py', 'ref.py',
                                                         'maps.py', 'bots_modes.py', 'brain_p4.py', 'brain_m3l.py', 'eval_modes.py', 'eval_r2.py')}
    code.update({'train/' + f: _sha_file(os.path.join(sim, 'train', f)) for f in ('data.py', 'data_r2.py', 'bots_r2.py', 'data_p4.py')})
    chips = {os.path.basename(p): _sha_file(p) for p in R.chip_paths('C3', 2)}
    git = lambda *a: subprocess.run(['git', '-C', sim, *a], capture_output=True, text=True).stdout.strip()
    man = dict(tag=LABEL_TAG, K=K, corpus_seed=D2.CORPUS_SEED, split=split, train_careers=n, limit=limit, rows=sum(done.values()), wall_s=round(wall),
               git_head=git('rev-parse', 'HEAD'), git_dirty=git('status', '--short', '--', '.'), code_sha256=code, chips_sha256=chips,
               data_r2_manifest_sha256=_sha_file(os.path.join(D2.OUTDIR, 'manifest.json')), shards=shards, dataset_sha256=allsha, hist=h)
    json.dump(man, open(os.path.join(outdir, 'manifest.json'), 'w'), indent=1, sort_keys=True)
    return man


if __name__ == '__main__':
    cmd = sys.argv[1] if len(sys.argv) > 1 else 'help'
    procs = int(os.environ.get('PROCS', '3'))
    ids = _train_list(); print('train careers', len(ids), flush=True)
    if cmd == 'count':
        t0 = time.time(); c = count_all(procs)
        bytype = {}
        for p, n in c.items():
            t = ids[p].rsplit('#', 1)[0]; bytype[t] = bytype.get(t, 0) + n
        print('rows total', sum(c.values()), 'by type', bytype, 'secs %.0f' % (time.time() - t0))
        json.dump({str(k): v for k, v in c.items()}, open(sys.argv[2], 'w'))
    elif cmd == 'estimate':       # estimate <counts.json> <n_time_rows> <n_sample_rows>
        c = {int(k): v for k, v in json.load(open(sys.argv[2])).items()}
        total = sum(c.values())
        nt = int(sys.argv[3]); ns = int(sys.argv[4])
        # timing: nt rows, ONE process, so ms/row is per-core cost
        rows, ticks = sample_rows(nt, c, procs=1, ncareers=40)
        ms = 1000 * sum(ticks) / len(ticks)
        wall, plan = plan_cost(total, ms, procs)
        wall_even, _ = plan_cost(sum(v for p, v in c.items() if p % 2 == 0), ms, procs)
        print(f'timed rows {len(ticks)}  ms/row {ms:.1f}  total rows {total}  CPU h {total*ms/3.6e6:.2f}  wall h at {procs} procs x0.8 = {wall:.2f}'
              f'  (even-indexed subsample wall {wall_even:.2f} h)  PLAN: {plan}', flush=True)
        rows, ticks = sample_rows(ns, c, procs=procs, ncareers=100)
        h = label_hist(rows)
        a = h['all']
        print(f'sample rows {a[1]}  non-chase {a[0]} = {100*a[0]/a[1]:.2f}%  STOP(<2%): {"STOP" if a[0]/a[1] < 0.02 else "ok"}')
        print('by mode', {k: (v[0], v[1], round(100 * v[0] / v[1], 2)) for k, v in h['mode'].items()})
        print('by type', {k: (v[0], v[1], round(100 * v[0] / v[1], 2)) for k, v in sorted(h['type'].items())})
        print('labels', dict(sorted(h['label'].items())), 'mean n_unique %.2f' % (sum(r['n_unique'] for r in rows) / len(rows)))
    elif cmd == 'run':            # run <outdir> [train|val] [limit]  FULL label run (separate, explicit step)
        man = run_full(sys.argv[2], procs=procs, split=(sys.argv[3] if len(sys.argv) > 3 else 'train'),
                       limit=(int(sys.argv[4]) if len(sys.argv) > 4 else None))
        print('rows', man['rows'], 'wall_s', man['wall_s'], 'dataset_sha256', man['dataset_sha256'])
        a = man['hist']['all']; print('non-chase', a[0], a[1], '%.2f%%' % (100 * a[0] / a[1]))
        print('by mode', {k: (v[0], v[1], round(100 * v[0] / v[1], 2)) for k, v in man['hist']['mode'].items()})
        print('by type', {k: (v[0], v[1], round(100 * v[0] / v[1], 2)) for k, v in sorted(man['hist']['type'].items())})
        print('labels', dict(sorted(man['hist']['label'].items())))
    elif cmd == 'diag':           # diag <counts.json>
        c = {int(k): v for k, v in json.load(open(sys.argv[2])).items()}
        res = diagnostic_k(c)
        n = len(res); agree = sum(a == b for a, b, _, _ in res)
        w = [(g8, g128) for a, _, g8, g128 in res if a != 0]
        print(f'rows {n}  argmax agreement K8 vs K32 {agree}/{n} = {100*agree/n:.1f}%')
        print(f'non-chase K8 {sum(a != 0 for a, *_ in res)} = {100*sum(a != 0 for a, *_ in res)/n:.1f}%  K32 {sum(b != 0 for _, b, *_ in res)} = {100*sum(b != 0 for _, b, *_ in res)/n:.1f}%')
        import math
        def ci(v):
            m = sum(v) / len(v); sd = math.sqrt(sum((x - m) ** 2 for x in v) / (len(v) - 1)); h = 1.96 * sd / math.sqrt(len(v)); return f'{m:.4f} [{m-h:.4f}, {m+h:.4f}]'
        print(f'K8-chosen acts {len(w)}: gain at K8 {ci([x for x, _ in w])}  re-evaluated at K128 {ci([y for _, y in w])} (mean, 95% CI)  K128 gain>0: {sum(y > 0 for _, y in w)}/{len(w)}')
        print('K128 gain over ALL 200 rows (non-chase counted at its K128 gain, chase 0):', ci([y for _, _, _, y in res]))
        nn = [(a, b) for a, b, *_ in res if a != 0 and b != 0]
        print(f'both non-chase {len(nn)}, same act {sum(a == b for a, b in nn)}')
    else:
        print('usage: g2_label.py count <out.json> | estimate <counts.json> <n_time_rows> <n_sample_rows>   (PROCS<=3; never a full label run)')

