"""G2e: dry run + one-shot holdout for the learned G2 target chip (pre-registration runs/s23/g2-prereg.txt sections 5, 6 and A1, A8; build brief runs/s29/build-g2e.txt).
usage (from sim/; every run that plays careers goes through safe-run.sh):
  uv run --no-project --with numpy --with pycryptodome python3 -I eval_g2.py dry --corpus 20261122 [--smoke N] [--reps 5] [--procs 2] [--out DIR]
  uv run ...                                                  eval_g2.py manifest                      (writes runs/s29/g2f/manifest.txt for the HOLDOUT config)
  uv run ...                                                  eval_g2.py holdout --corpus 20261125 --i-am-the-holdout
Gated arms: FULL, FULL_G2L, FULL_G2L_chase (H7 population, casual).  Reported only: S_FULL / S_G2L (scripter), X_FULL / X_G2L (strong).
Seed 20261125 is NEVER played outside `holdout` with the lock."""
import os, sys, json, time, argparse, hashlib, datetime
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import eval_r2 as R
import eval_p4 as E
import eval_modes as EM
import eval_step5 as ES
import g2_target as GT
import train_g2 as TG
import data_r2 as D2
import bots_modes as B

TAPEOUT = '/Users/router/work/router/prep/7-hackathons/2026-11-dec-sprint/okx-xlayer-tapeout'
RUNS = os.path.join(TAPEOUT, 'runs', 's29')
G2F = os.path.join(RUNS, 'g2f')
G2_DRY = os.path.join(RUNS, 'g2-dry')
SMOKE_OUT = os.path.join(RUNS, 'work', 'g2-dry-smoke')
PREREG = os.path.join(TAPEOUT, 'runs', 's23', 'g2-prereg.txt')
CHIP = os.path.join(TAPEOUT, 'runs', 's28', 'work', 'g2d-train', 'chip_act_A-L_s1.json')
CHIP_SHA256 = '57bc8d100938c4c192e1ac599c6af444bbdcfa05068581140164c7c899e52f84'

DEV_CORPUS = 20261122
HOLDOUT_CORPUS = 20261125
OFFSET = 70_000_000
I0 = 200_000
SEED_TAG = 'outguardx-g2-v1'
NRUNS = EM.NRUNS
MODES3 = EM.MODES3
ORDERS = EM.ORDERS
FADE_V4 = {'easy': 'none', 'medium': 'soft', 'hard': 'full'}
NBOOT = 10000
LEVEL = 95.0
BANDS = {'easy': (0.08, 0.12), 'medium': (0.035, 0.07), 'hard': (0.025, 0.05)}
G21_MAX_MEAN = -0.010        # G2-1: FULL_G2L - FULL boot mean <= -1.0pp and upper < 0
G23_MAX_MEAN = -0.005        # G2-3: FULL_G2L - chase boot mean <= -0.5pp and upper < 0
GATED = ('FULL', 'FULL_G2L', 'FULL_G2L_chase')
REPORTED = ('S_FULL', 'S_G2L', 'X_FULL', 'X_G2L', 'JOINT', 'G2off')   # G2off == FULL_G2L_chase by A1 (cross-check at scale)
# arm -> (brain, ES.CONF_SETTINGS key giving kind/ctype for the FULL arms, kind, ctype override, provider)
ARMS = {
    'FULL':           ('FULL', 'C_FULL', 'casual', None, None),
    'FULL_G2L':       ('G2L', None, 'casual', None, 'learned'),
    'FULL_G2L_chase': ('G2L', None, 'casual', None, 'chase'),
    'S_FULL':         ('FULL', 'S_FULL', 'scripter', None, None),
    'S_G2L':          ('G2L', None, 'scripter', None, 'learned'),
    'X_FULL':         ('FULL', 'X_FULL', 'casual', 'strong', None),
    'X_G2L':          ('G2L', None, 'casual', 'strong', 'learned'),
    'JOINT':          ('FULL', 'C_JOINT', 'casual', None, None),      # 'FULL' = played by eval_step5.run_career with that setting's brain
    'G2off':          ('FULL', 'C_G2off', 'casual', None, None),
}


# ------------------------------------------------------------------ small helpers
def sha_json(x):
    return hashlib.sha256(json.dumps(x, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def sha_file(p):
    return hashlib.sha256(open(p, 'rb').read()).hexdigest()


def chip_sha_checked():
    # if the chip file's sha256 is not the pre-registered one then raise, because the whole result is about THAT chip.
    s = sha_file(CHIP)
    if s != CHIP_SHA256:
        raise AssertionError(f'chip sha256 mismatch: {s} != {CHIP_SHA256}')
    return s


def boot(d, level=LEVEL, B_=NBOOT):
    return E.boot(np.asarray(d, float), level, B_)


def r12(x):
    """round away float drift so a boundary written as -0.010 compares equal to a computed -0.010000000000000009"""
    return round(float(x), 12)


# ------------------------------------------------------------------ pure decision function
def in_band(mode, x):
    lo, hi = BANDS[mode]
    # if the point estimate is >= lo and <= hi then it is in the band, because the bands are inclusive.
    return r12(lo) <= r12(x) <= r12(hi)


def gates_g2(res, B_=NBOOT):
    """res = {arm: {'mean': [...], 'easy': [...], 'medium': [...], 'hard': [...]}} per career (aligned).  Needs FULL, FULL_G2L, FULL_G2L_chase.
    -> dict of named booleans + 'numbers' {name: (mean, lo, hi) or point}.  PASS = G2_1 and G2_2 and G2_3.  Raises on a missing / NaN / misaligned arm."""
    for arm in GATED:
        # if a gated arm or one of its columns is missing then raise, because readiness needs all three gates COMPUTED.
        if arm not in res:
            raise ValueError(f'missing arm {arm}')
        for k in ('mean',) + MODES3:
            if k not in res[arm]:
                raise ValueError(f'missing {arm}.{k}')
            v = np.asarray(res[arm][k], float)
            # if any value is NaN or the arm is empty then raise, because a NaN comparison is False and would silently FAIL / hide a bug.
            if v.size == 0 or np.isnan(v).any():
                raise ValueError(f'NaN or empty {arm}.{k}')
            if v.size != np.asarray(res['FULL']['mean']).size:
                raise ValueError(f'{arm}.{k} not aligned with FULL')
        # if both arms carry career ids and they differ (order or content) then raise, because the paired bootstrap needs the same careers in the same order.
        if 'cid' in res[arm] and 'cid' in res['FULL'] and list(res[arm]['cid']) != list(res['FULL']['cid']):
            raise ValueError(f'{arm} careers not aligned with FULL')
    a = lambda arm, k: np.asarray(res[arm][k], float)
    out = {}; num = {}
    # G2-1: if the paired boot mean of (FULL_G2L - FULL) is <= -1.0pp and its 95% upper is < 0 then G2-1 passes, because G2L must beat FULL by a clear margin.
    mm, lo, hi = boot(a('FULL_G2L', 'mean') - a('FULL', 'mean'), LEVEL, B_)
    num['G2_1'] = (mm, lo, hi)
    out['G2_1'] = bool(r12(mm) <= G21_MAX_MEAN and hi < 0)
    # G2-2: if every FULL_G2L per-mode point is inside its inclusive band, and the paired 95% lower of easy-medium and of medium-hard is > 0, G2-2 passes.
    for m in MODES3:
        pt = float(a('FULL_G2L', m).mean()); num[f'G2_2_{m}_point'] = pt
        out[f'G2_2_{m}_band'] = bool(in_band(m, pt))
    for name, (x, y) in (('easy_gt_medium', ('easy', 'medium')), ('medium_gt_hard', ('medium', 'hard'))):
        mm2, lo2, hi2 = boot(a('FULL_G2L', x) - a('FULL_G2L', y), LEVEL, B_)
        num[f'G2_2_{name}'] = (mm2, lo2, hi2); out[f'G2_2_{name}'] = bool(lo2 > 0)
    out['G2_2'] = all(out[k] for k in out if k.startswith('G2_2_'))
    # G2-3: if the paired boot mean of (FULL_G2L - chase) is <= -0.5pp and its 95% upper is < 0 then G2-3 passes, because the gain must come from targeting.
    mm3, lo3, hi3 = boot(a('FULL_G2L', 'mean') - a('FULL_G2L_chase', 'mean'), LEVEL, B_)
    num['G2_3'] = (mm3, lo3, hi3)
    out['G2_3'] = bool(r12(mm3) <= G23_MAX_MEAN and hi3 < 0)
    out['PASS'] = bool(out['G2_1'] and out['G2_2'] and out['G2_3'])      # the 'learned targeting win' CLAIM (v4 gates)
    # v5 A12: if the paired 95% upper of (FULL_G2L - FULL) is < 0 then G2-S passes, because the new chip must be better than today's chip.
    out['G2_S'] = bool(hi < 0)
    # v5 A12: if G2-S and G2-2 both pass then SHIP the chip, because it is better than FULL and the modes stay in their bands.
    out['SHIP'] = bool(out['G2_S'] and out['G2_2'])
    out['numbers'] = num
    return out


# ------------------------------------------------------------------ careers (H7)
def conf_cid(t, i):
    return f'{t}#{I0 + i}'


def g2_seed(cid, C):
    """64-bit sha256 prefix of (tag, C, cid): hash seeds, no linear aliasing between corpora (same formula as eval_step5.conf_seed, new tag)."""
    return int.from_bytes(hashlib.sha256(f'{SEED_TAG}|{C}|{cid}'.encode()).digest()[:8], 'big')


def h7_careers(C):
    """-> [(cid, type, type, i, seed)] 10 types x 60.  Order index of career i is i // 10.  Plays nothing."""
    return [(conf_cid(t, i), t, t, i, g2_seed(conf_cid(t, i), C)) for t in EM.TYPES10 for i in range(EM.PER_TYPE)]


def career_manifest(C):
    return [dict(cid=c, seed=s, type=t, order=k // 10) for c, t, f, k, s in h7_careers(C)]


def h7_smoke(n, C):
    cs = {c[0]: c for c in h7_careers(C)}
    return [cs[conf_cid(t, i)] for _, t, i in EM.smoke_careers(n)]


# ------------------------------------------------------------------ arms
def chase(M, st, nb, cs, P, brain, view, mode, shown):
    """G2-3 / A1 provider: action forced 0 (M0 chase), the chip's confidence kept (so the call is the same chip read)."""
    return (0, GT.learned(M, st, nb, cs, P, brain, view, mode, shown)[1])


def run_career(args):
    """args = (arm, cid, type, k, seed, reps, fade).  -> dict(cid, mean, easy, medium, hard) averaged over reps (as eval_step5.run_career)."""
    arm, cid, t, k, seed, reps, fade = args
    brain, es_key, kind, over, prov = ARMS[arm]
    if brain == 'FULL':
        r = ES.run_career((arm, ES.CONF_SETTINGS[es_key], cid, t, k, seed, reps, fade))
        return dict(cid=cid, mean=r['mean'], **{m: r[m] for m in MODES3})
    ml = [ORDERS[k // 10][r % 3] for r in range(NRUNS)]
    ct = over or t
    provider = GT.learned if prov == 'learned' else chase
    tot = 0.0; pm = {m: 0.0 for m in MODES3}
    for r in range(reps):
        e, n, _, per = GT.play_career_g2(cid, ct, TG._g2l_brain(CHIP), ml, kind, D2, seed=seed, nruns=NRUNS, goff=r * R.REP_STEP, nbmode='mode',
                                         forget=dict(fade), provider=provider, detail=True)
        tot += e / n
        for m in MODES3:
            xs = [b for mm, b in per if mm == m]
            pm[m] += sum(xs) / len(xs)
    return dict(cid=cid, mean=tot / reps, **{m: pm[m] / reps for m in MODES3})


def play_arm(pool, arm, careers, reps, fade=FADE_V4):
    t0 = time.time()
    rows = pool.map(run_career, [(arm, c[0], c[1], c[3], c[4], reps, fade) for c in careers], chunksize=1)
    dt = time.time() - t0
    res = dict(cid=[r['cid'] for r in rows], types=[c[1] for c in careers], secs=dt, **{k: [r[k] for r in rows] for k in ('mean',) + MODES3})
    print(f'  {arm}: {dt:.1f}s for {len(careers)} careers x {reps} reps; mean esc {100 * np.mean(res["mean"]):.2f}%', flush=True)
    return res


# ------------------------------------------------------------------ manifest / preflight / lock
def manifest_dict(C):
    chip = chip_sha_checked()
    mods = sorted({m.__file__ for m in list(sys.modules.values()) if getattr(m, '__file__', None)
                   and os.path.abspath(m.__file__).startswith(HERE + os.sep) and os.path.abspath(m.__file__).endswith('.py')})
    cm = career_manifest(C)
    return dict(
        prereg_sha256=sha_file(PREREG), eval_g2_py=sha_file(os.path.join(HERE, 'eval_g2.py')), chip_sha256=chip,
        baseline_chips=json.dumps({os.path.basename(q): sha_file(q) for q in sorted(set(R.chip_paths('C3', 2) + R.chip_paths('C0', 3)))}, sort_keys=True),
        modules=json.dumps({os.path.relpath(p, HERE): sha_file(p) for p in mods}, sort_keys=True),
        settings=json.dumps({a: [str(x) for x in v] for a, v in ARMS.items()}, sort_keys=True), arms=json.dumps(list(ARMS)),
        reps=R.REPS, replicate_goffs=json.dumps([r * R.REP_STEP for r in range(R.REPS)]), fade=json.dumps(FADE_V4, sort_keys=True),
        nbmode='mode', bands=json.dumps(BANDS, sort_keys=True),
        gate_thresholds=json.dumps(dict(g21_max_mean=G21_MAX_MEAN, g21_upper_lt=0, g23_max_mean=G23_MAX_MEAN, g23_upper_lt=0,
                                         level=LEVEL, nboot=NBOOT), sort_keys=True),
        seed_tag=SEED_TAG, offset=OFFSET, i0=I0, nruns=NRUNS, corpus=C, career_manifest_sha256=sha_json(cm), career_count=len(cm))


def write_manifest(outroot=None):
    outroot = outroot or G2F
    os.makedirs(outroot, exist_ok=True)
    d = manifest_dict(HOLDOUT_CORPUS)
    with open(os.path.join(outroot, 'manifest.txt'), 'w') as fh:
        for k, v in d.items():
            fh.write(f'{k} {v}\n')
    return d


def read_manifest(outroot):
    d = {}
    for line in open(os.path.join(outroot, 'manifest.txt')):
        k, _, v = line.rstrip('\n').partition(' ')
        # if a key appears twice then refuse, because a duplicate could hide a changed value behind the recorded one.
        if k in d:
            raise SystemExit(f'refused: duplicate manifest key {k}')
        d[k] = v
    return d


CORPUS_KEYS = ('corpus', 'career_manifest_sha256')      # the only keys allowed to differ between the dry run and the holdout


def write_ready(out, g):
    """Dry run with all three gates COMPUTED and PASSED -> READY (dev manifest + gate verdicts).  Holdout preflight requires it.
    v5 A13: readiness = G2-S and G2-2 pass on the dry run (SHIP); otherwise NO READY (stop, report Rahul)."""
    # if the dry run is not SHIP (G2-S and G2-2) then write nothing, because v5 A13 stops before the holdout.
    if not g.get('SHIP'):
        return False
    d = dict(manifest=manifest_dict(DEV_CORPUS), gates={k: v for k, v in g.items() if k != 'numbers'})
    json.dump(d, open(os.path.join(out, 'READY.json'), 'w'), indent=1, default=str)
    return True


def check_ready(dry_dir, cur):
    """cur = holdout manifest (str values).  Refuses unless the dry run READY exists and its manifest equals cur on every key except CORPUS_KEYS."""
    p = os.path.join(dry_dir, 'READY.json')
    # if the dry run never completed (no READY) then refuse, because A8 requires G2-1..G2-3 computed on the dry run before the holdout.
    if not os.path.exists(p):
        raise SystemExit('refused: no dry-run READY.json (A8 readiness not shown)')
    rj = json.load(open(p)); dm = {k: str(v) for k, v in rj['manifest'].items()}
    # if READY does not record G2-S, G2-2 and SHIP true then refuse, because v5 A13 allows the holdout only after a SHIP dry run.
    if not all(rj.get('gates', {}).get(k) is True for k in ('G2_S', 'G2_2', 'SHIP')):
        raise SystemExit('refused: dry-run READY does not record G2_S, G2_2 and SHIP all true')
    # if READY's corpus fields are not the dev corpus and its population then refuse, because READY must come from the 20261122 dry run.
    if dm.get('corpus') != str(DEV_CORPUS) or dm.get('career_manifest_sha256') != sha_json(career_manifest(DEV_CORPUS)):
        raise SystemExit('refused: dry-run READY is not from the dev corpus population')
    for k in set(dm) | set(cur):
        # if a non-corpus key differs (or is missing) between the dry run and the holdout config then refuse, because only the corpus may differ.
        if k not in CORPUS_KEYS and dm.get(k) != cur.get(k):
            raise SystemExit(f'refused: dry run vs holdout differ on {k}')
    return True


def preflight(mode, C, i_am=False, outroot=None, reps=None, smoke=None, dry_dir=None):
    """-> 'dry' | 'holdout'.  Raises SystemExit(msg) when refused.  Plays nothing and writes nothing."""
    outroot = outroot or G2F
    reps = R.REPS if reps is None else reps
    if mode == 'dry':
        # if the corpus is not the dev corpus then refuse, because the dry run must never touch the holdout (or any other) seeds.
        if C != DEV_CORPUS:
            raise SystemExit(f'refused: dry run only plays corpus {DEV_CORPUS} (got {C})')
        # if this is a full (non-smoke) dry run and reps != 5 then refuse, because the dry run must mirror the holdout config.
        if not smoke and reps != R.REPS:
            raise SystemExit(f'refused: the full dry run must use reps == {R.REPS} (got {reps})')
        return 'dry'
    if mode != 'holdout':
        raise SystemExit(f'refused: unknown mode {mode}')
    # if the corpus is not the holdout corpus then refuse, because holdout plays exactly one corpus.
    if C != HOLDOUT_CORPUS:
        raise SystemExit(f'refused: holdout only plays corpus {HOLDOUT_CORPUS} (got {C})')
    # if the explicit flag is absent then refuse, because opening the holdout must be a deliberate act.
    if not i_am:
        raise SystemExit('refused: the holdout needs --i-am-the-holdout')
    # if smoke is set then refuse, because a subset must never open the holdout.
    if smoke:
        raise SystemExit('refused: --smoke is only for the dry run')
    # if reps != 5 then refuse, because the pre-registered holdout uses 5 paired replicates.
    if reps != R.REPS:
        raise SystemExit(f'refused: the holdout must use reps == {R.REPS} (got {reps})')
    # if the manifest does not exist then refuse, because the config must be frozen before the holdout opens.
    if not os.path.exists(os.path.join(outroot, 'manifest.txt')):
        raise SystemExit('refused: manifest.txt does not exist')
    # if HOLDOUT_LOCK exists then refuse, because the holdout is used ONCE.
    if os.path.exists(os.path.join(outroot, 'HOLDOUT_LOCK')):
        raise SystemExit('refused: HOLDOUT_LOCK exists (the holdout was already opened)')
    rec = read_manifest(outroot); cur = {k: str(v) for k, v in manifest_dict(C).items()}
    for k in list(cur) + [k for k in rec if k not in cur]:          # EVERY key, same key set
        # if a key is missing on either side or its value differs then refuse, because the code/config is not what was frozen.
        if k not in rec or k not in cur or rec[k] != cur[k]:
            raise SystemExit(f'refused: manifest mismatch on {k}: recorded {rec.get(k)!r} != current {cur.get(k)!r}')
    check_ready(dry_dir or G2_DRY, cur)
    return 'holdout'


def create_lock(outroot=None):
    p = os.path.join(outroot or G2F, 'HOLDOUT_LOCK')
    fd = os.open(p, os.O_CREAT | os.O_EXCL | os.O_WRONLY)           # O_EXCL: a second opener fails here
    with os.fdopen(fd, 'w') as fh:
        fh.write(datetime.datetime.now().isoformat() + '\n')


# ------------------------------------------------------------------ report
def _ci(d):
    m, lo, hi = boot(d)
    return f'{100 * m:+6.2f}pp [{100 * lo:+6.2f},{100 * hi:+6.2f}]'


def report(res, C, dry):
    L = []; pr = L.append
    pr(('*** DRY RUN' if dry else 'HOLDOUT') + f' corpus {C}, seed tag {SEED_TAG}, chip sha256 {CHIP_SHA256[:12]}, bands {BANDS}')
    pr(f'{"arm":16s} ' + ' '.join(f'{c:>24s}' for c in ('all',) + MODES3) + '   n')
    for n, r in res.items():
        pr(f'{n:16s} ' + ' '.join(f'{x:>24s}' for x in (('%6.2f [%5.2f,%5.2f]' % tuple(100 * v for v in boot(r[c]))) for c in ('mean',) + MODES3))
           + f'   {len(r["cid"])}')
    for n, r in res.items():
        pr(""); pr(f'{n}: per type (all, easy, medium, hard %)')
        ty = np.array(r['types'])
        for t in dict.fromkeys(ty):
            k = ty == t
            pr(f'   {t:13s} {100 * np.array(r["mean"])[k].mean():6.2f}   ' + '  '.join(f'{m} {100 * np.array(r[m])[k].mean():6.2f}' for m in MODES3))
    for a, b in (('S_G2L', 'S_FULL'), ('X_G2L', 'X_FULL')):
        if a in res and b in res:
            pr(f'REPORTED {a} - {b}: ' + ' '.join(f'{c} {_ci(np.array(res[a][c]) - np.array(res[b][c]))}' for c in ('mean',) + MODES3))
    if 'G2off' in res:                                       # A1: forced act 0 == G2off, per career (paired, exact)
        go, ch = res['G2off'], res['FULL_G2L_chase']
        # if the two arms do not hold the same careers in the same order then count 0 matches, because a positional compare would pair different careers.
        same = list(go['cid']) == list(ch['cid'])
        eq = sum(all(go[c][i] == ch[c][i] for c in ('mean',) + MODES3) for i in range(len(go['cid']))) if same else 0
        pr(f'A1 CHECK (aggregate escape rates only) G2off == FULL_G2L_chase per career id: {eq}/{len(go["cid"])}' + ('' if eq == len(go['cid']) else '  *** MISMATCH'))
    pr('NOT RUN (prereg 6 REPORTED-only, never gated): whole-G2-removed, T5 families, bait counts')
    g = gates_g2(res)
    pr(""); pr('GATED')
    for k, v in g.items():
        if k != 'numbers':
            pr(f'   {k:22s} {v}')
    for k, v in g['numbers'].items():
        pr(f'   {k:22s} ' + (' '.join(f'{100 * x:+.2f}' for x in v) + '  (pp: mean lo hi)' if isinstance(v, tuple) else f'{100 * v:.2f}'))
    pr(""); pr(f'SHIP (v5 A12: G2-S and G2-2): {"YES" if g["SHIP"] else "NO"}' + ('  (dry run, A13: NO -> stop, report Rahul)' if dry else ''))
    pr(f'CLAIM "learned targeting win" (v4 G2-1, G2-2, G2-3): {"PASS" if g["PASS"] else "FAIL"}'
       + ('' if g['G2_3'] else '  (G2-3 failed: targeting did not meet the pre-specified -0.5pp criterion vs act-0)'))
    return L, g


def _run(a, mode):
    from multiprocessing import Pool
    assert a.procs <= 2
    C = a.corpus
    preflight(mode, C, getattr(a, 'i_am_the_holdout', False), G2F, reps=a.reps, smoke=a.smoke)
    dry = mode == 'dry'
    chip_sha_checked()
    careers = h7_smoke(a.smoke, C) if a.smoke else h7_careers(C)
    out = a.out or (SMOKE_OUT if a.smoke else (G2_DRY if dry else G2F))
    if not dry:
        create_lock(G2F)                                      # BEFORE any career is played
    os.makedirs(out, exist_ok=True)
    if dry and not a.smoke and not a.out:
        # if an older READY exists then delete it before playing, because a failed new dry run must never leave an earlier pass behind (Codex r92).
        rp = os.path.join(out, 'READY.json')
        if os.path.exists(rp):
            os.remove(rp)
    res = {}
    print(f'{mode}: {len(careers)} careers, {a.reps} reps, corpus {C}, procs={a.procs}', flush=True)
    with Pool(a.procs) as pool:
        for arm in GATED + REPORTED:                          # gated arms first
            res[arm] = play_arm(pool, arm, careers, a.reps)
            json.dump(dict(reps=a.reps, corpus=C, seed_tag=SEED_TAG, chip_sha256=CHIP_SHA256, results=res), open(os.path.join(out, 'results.json'), 'w'))
    if a.smoke:                                               # gates need the full structure; smoke prints means only
        L = [f'SMOKE {a.smoke}: means only (gates not computed on a subset)']
        L += [f'{n:16s} all {100 * np.mean(r["mean"]):.2f}  ' + ' '.join(f'{m} {100 * np.mean(r[m]):.2f}' for m in MODES3) + f'  n={len(r["cid"])}'
              for n, r in res.items()]
    else:
        L, g = report(res, C, dry)
    open(os.path.join(out, 'report.txt'), 'w').write('\n'.join(L) + '\n')
    print('\n'.join(L), flush=True)
    if not a.smoke and dry and not a.out:                     # only the default dry dir counts; READY after the report
        print('READY written' if write_ready(out, g) else 'NO READY: a dry-run gate failed -> stop, report Rahul (A8)', flush=True)


def cmd_dry(a):
    _run(a, 'dry')


def cmd_holdout(a):
    _run(a, 'holdout')


def cmd_manifest(a):
    d = write_manifest()
    print(f'wrote {os.path.join(G2F, "manifest.txt")}  ({len(d)} fields, {d["career_count"]} careers, corpus {d["corpus"]})')


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest='cmd', required=True)
    for name in ('dry', 'holdout', 'manifest'):
        p = sub.add_parser(name)
        if name != 'manifest':
            p.add_argument('--corpus', type=int, required=True); p.add_argument('--smoke', type=int); p.add_argument('--procs', type=int, default=2)
            p.add_argument('--reps', type=int, default=R.REPS); p.add_argument('--out')
        if name == 'holdout':
            p.add_argument('--i-am-the-holdout', action='store_true')
    a = ap.parse_args()
    {'dry': cmd_dry, 'holdout': cmd_holdout, 'manifest': cmd_manifest}[a.cmd](a)


if __name__ == '__main__':
    main()
