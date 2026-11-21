"""Step 5 (pre-registration runs/s22/step5-prereg.txt v1+v2+v3, build spec runs/s23/build-step5.txt incl. AMENDMENT 1).
Per-mode fade of the shared guard notebooks (forget dict, nbmode='mode'), dev check, dry run, one-shot confirmation.
usage (from sim/; every run that plays careers goes through safe-run.sh):
  uv run --no-project --with numpy --with pycryptodome python3 -I eval_step5.py dev     [--fade easy=none,medium=soft,hard=full] [--smoke N] [--procs 3] [--reps 5] [--out DIR]
  uv run ...                                      eval_step5.py confirm --corpus 20261122 [--smoke N] [--procs 3] [--fade ...]   (DRY RUN, any number of times)
  uv run ...                                      eval_step5.py confirm --corpus 20261121 --i-am-the-confirmation               (manifest + no lock required)
  uv run ...                                      eval_step5.py manifest --fade easy=none,medium=soft,hard=full
Seed 20261121 is NEVER used outside `confirm` with the lock.  Dev uses corpus 20261122 offset 0 (the H7 600 careers, eval_modes).
Confirmation and dry run use CONF_OFFSET / CONF_I0 (offset 0 of corpus 20261121 collides with dev seeds: seed = corpus + 7919*type_idx + i).
"""
import os, sys, json, time, argparse, hashlib, itertools, datetime
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import eval_r2 as R
import eval_p4 as E
import eval_modes as EM
import brain_p4 as BP
import data as D
import data_r2 as D2
import data_p4 as DP
import bots_modes as B

TAPEOUT = '/Users/router/work/router/prep/7-hackathons/2026-11-dec-sprint/okx-xlayer-tapeout'
STEP5 = os.path.join(TAPEOUT, 'runs', 's23', 'step5')
STEP3_RESULTS = os.path.join(TAPEOUT, 'runs', 's19-step3', 'step3full', 'results.json')

DEV_CORPUS = 20261122
CONF_CORPUS = 20261121          # the sealed set
CONF_OFFSET = 70_000_000
CONF_I0 = 200_000
NRUNS = EM.NRUNS
MODES3 = EM.MODES3
ORDERS = EM.ORDERS
FAMILIES = ('as_feint', 'table', 'mixture_heldT', 'contrarian', 'humanlike')
PER_FAMILY = 60
BANDS = {'easy': (0.08, 0.12), 'medium': (0.035, 0.07), 'hard': (0.025, 0.05)}
FADE_V3 = dict(B.FADE_V3)
NBOOT = 10000
BAIT_MIN_MEAN = 0.005
GC_MIN_MEAN = 0.010
GB_MAX_UPPER = 0.005
GC_LEVEL = 98.33
LEVEL = 95.0
DRY_RULE = ('DRY-RUN READINESS GATE (recorded before any result is read): the dry run on 20261122 computes the same gates(res). '
            'If ANY gate fails in the dry run -> do NOT open 20261121; stop and ask Rahul. No automatic band change and no extra fallback.')
ESTIMAND = 'bait = as_feint - feint_ctrl: alternating intent vs random intent under the same dodge policy'


# ------------------------------------------------------------------ pure decision functions
def in_band(mode, x):
    lo, hi = BANDS[mode]
    return lo <= x <= hi


def dev_decision(points, ordering_lows, fade=None):
    """points {mode: point estimate (fraction)}, ordering_lows = (95% lower of easy-medium, of medium-hard), fade = the tuple under test.
    -> 'GO' | ('FALLBACK', next_fade_tuple) | ('STOP', reason)."""
    fade = dict(FADE_V3 if fade is None else fade)
    above = [m for m in MODES3 if points[m] > BANDS[m][1]]
    below = [m for m in MODES3 if points[m] < BANDS[m][0]]
    if above:
        return ('STOP', f'above band: {above}')
    if 'hard' in below and fade['hard'] == 'full':
        return ('FALLBACK', dict(fade, hard='soft'))
    if 'medium' in below and fade['medium'] == 'soft':
        return ('FALLBACK', dict(fade, medium='none'))
    if below:
        return ('STOP', f'below band with no fallback left: {below}')
    if any(x <= 0 for x in ordering_lows):
        return ('STOP', f'ordering not established: lows {tuple(ordering_lows)}')
    return 'GO'


def boot(d, level, B_=NBOOT):
    return E.boot(np.asarray(d, float), level, B_)


def gates(res, B_=NBOOT):
    """res: {setting: {'mean': [...], 'easy': [...], 'medium': [...], 'hard': [...], 'cid': [...], 'fam': [...]}} per career (arrays aligned
    across settings of the same careers; C_ctrl is aligned with the as_feint careers of C_FULL).  -> dict of named booleans + numbers."""
    a = lambda s, k: np.asarray(res[s][k], float)
    out = {}; num = {}
    # Ga
    for m in MODES3:
        pt = float(a('C_FULL', m).mean()); num[f'Ga_{m}_point'] = pt
        out[f'Ga_{m}_band'] = bool(in_band(m, pt))
    for name, (x, y) in (('easy_gt_medium', ('easy', 'medium')), ('medium_gt_hard', ('medium', 'hard'))):
        mm, lo, hi = boot(a('C_FULL', x) - a('C_FULL', y), LEVEL, B_)
        num[f'Ga_{name}'] = (mm, lo, hi); out[f'Ga_{name}'] = bool(lo > 0)
    out['Ga'] = all(out[k] for k in out if k.startswith('Ga_'))
    # Gb
    for nm, (f_, j_) in (('casual', ('C_FULL', 'C_JOINT')), ('scripter', ('S_FULL', 'S_JOINT')), ('strong', ('X_FULL', 'X_JOINT'))):
        mm, lo, hi = boot(a(f_, 'medium') - a(j_, 'medium'), LEVEL, B_)
        num[f'Gb_{nm}'] = (mm, lo, hi); out[f'Gb_{nm}'] = bool(hi < GB_MAX_UPPER)
    out['Gb'] = all(out[f'Gb_{n}'] for n in ('casual', 'scripter', 'strong'))
    # Gc
    for g in ('G1off', 'G3off'):
        mm, lo, hi = boot(a(f'C_{g}', 'medium') - a('C_FULL', 'medium'), GC_LEVEL, B_)
        num[f'Gc_{g}'] = (mm, lo, hi); out[f'Gc_{g}'] = bool(mm >= GC_MIN_MEAN and lo > 0)
    out['Gc'] = out['Gc_G1off'] and out['Gc_G3off']
    # Gbait (paired on the as_feint careers)
    fam = np.asarray(res['C_FULL']['fam']); sel = np.where(fam == 'as_feint')[0]
    assert list(np.asarray(res['C_FULL']['cid'])[sel]) == list(res['C_ctrl']['cid']), 'C_ctrl careers not aligned with as_feint careers'
    for m in MODES3:
        mm, lo, hi = boot(a('C_FULL', m)[sel] - a('C_ctrl', m), LEVEL, B_)
        num[f'Gbait_{m}'] = (mm, lo, hi); out[f'Gbait_{m}'] = bool(mm >= BAIT_MIN_MEAN and lo > 0)
    out['Gbait'] = all(out[f'Gbait_{m}'] for m in MODES3)
    out['PASS'] = bool(out['Ga'] and out['Gb'] and out['Gc'] and out['Gbait'])
    out['numbers'] = num
    return out


# ------------------------------------------------------------------ careers
def conf_cid(t, i):
    return f'{t}#{CONF_I0 + i}'


def conf_seed(cid, C):
    s = D2.career_seed(cid, CONF_OFFSET, C)
    return s


def conf_careers(C):
    """-> [(cid, policy_type, family, k, seed)] 5 families x 60.  Pure functions of C; plays nothing."""
    out = []
    for fam in FAMILIES:
        t = 'mixture' if fam == 'mixture_heldT' else fam
        k = 0; j = 0
        while k < PER_FAMILY:
            cid = conf_cid(t, j); j += 1
            if fam == 'mixture_heldT' and not any(s in DP.TEST_FAM for s in DP.subtypes(cid, C + CONF_OFFSET)):
                continue
            out.append((cid, t, fam, k, conf_seed(cid, C))); k += 1
    return out


def career_manifest(C):
    return [dict(cid=c, seed=s, family=f, order=k // 10) for c, t, f, k, s in conf_careers(C)]


def sha_json(x):
    return hashlib.sha256(json.dumps(x, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def sha_file(p):
    return hashlib.sha256(open(p, 'rb').read()).hexdigest()


def dev_careers(smoke=None):
    cs = EM.smoke_careers(smoke) if smoke else EM.all_careers()
    out = []
    for cid, t, i in cs:
        s = EM.career_seed(t, i)
        assert s != EM.FORBIDDEN
        out.append((cid, t, 'dev', i, s))
    return out


def conf_smoke(n):
    cs = conf_careers(DEV_CORPUS); per = {f: 0 for f in FAMILIES}; out = []
    for q in range(n):
        f = FAMILIES[q % len(FAMILIES)]; j = per[f]; per[f] += 1
        k = (j * 10 + j // 6) % PER_FAMILY
        out.append(next(c for c in cs if c[2] == f and c[3] == k))
    return out


# ------------------------------------------------------------------ settings
# name -> (brain, kind, forget('persist'|'fade'), forfeit, ctype override, family filter)
DEV_SETTINGS = {
    'D_persist':      ('FULL', 'casual', 'persist', False, None, None),
    'D_fade':         ('FULL', 'casual', 'fade', False, None, None),
    'D_ctrl':         ('FULL', 'casual', 'fade', False, 'feint_ctrl', 'as_feint'),
    'D_ctrl_persist': ('FULL', 'casual', 'persist', False, 'feint_ctrl', 'as_feint'),
}
CONF_SETTINGS = {
    'C_FULL':    ('FULL', 'casual', 'fade', False, None, None),
    'C_JOINT':   ('JOINT', 'casual', 'fade', False, None, None),
    'C_G1off':   ('G1off', 'casual', 'fade', False, None, None),
    'C_G2off':   ('G2off', 'casual', 'fade', False, None, None),
    'C_G3off':   ('G3off', 'casual', 'fade', False, None, None),
    'C_NBoff':   ('NBoff', 'casual', 'fade', False, None, None),
    'S_FULL':    ('FULL', 'scripter', 'fade', False, None, None),
    'S_JOINT':   ('JOINT', 'scripter', 'fade', False, None, None),
    'X_FULL':    ('FULL', 'casual', 'fade', False, 'strong', None),
    'X_JOINT':   ('JOINT', 'casual', 'fade', False, 'strong', None),
    'C_ctrl':    ('FULL', 'casual', 'fade', False, 'feint_ctrl', 'as_feint'),
    'C_persist': ('FULL', 'casual', 'persist', False, None, None),
    'C_forfeit': ('FULL', 'casual', 'fade', True, None, None),
}
_SETS = {}


def make_brain(name):
    if not _SETS:
        _SETS['FULL'] = R.chipset('C3', 2); _SETS['JOINT'] = R.chipset('C0', 3)
    if name == 'FULL':
        return BP.ChipsP4(_SETS['FULL'])
    if name == 'JOINT':
        return BP.ChipsP4(_SETS['JOINT'])
    if name == 'NBoff':
        return BP.ChipsP4(_SETS['FULL'], memory=False)
    if name in ('G1off', 'G2off', 'G3off'):
        return BP.ChipsP4(_SETS['FULL'], off={int(name[1]) - 1})
    raise ValueError(name)


def forget_of(kind, fade):
    return {m: 'none' for m in MODES3} if kind == 'persist' else dict(fade)


def run_career(args):
    sname, setting, cid, t, k, seed, reps, fade = args
    bname, kind, fk, forfeit, over, _ = setting
    ml = [ORDERS[k // 10][r % 3] for r in range(NRUNS)]
    ct = over or t
    tot = 0.0; pm = {m: 0.0 for m in MODES3}; forf = 0; counts = {}
    for r in range(reps):
        e, n, f, per = B.play_career_mode(cid, ct, make_brain(bname), ml, kind, D2, seed=seed, nruns=NRUNS, goff=r * R.REP_STEP,
                                          forfeit=forfeit, nbmode='mode', forget=forget_of(fk, fade), detail=True, counts=counts)
        tot += e / n; forf += f
        for m in MODES3:
            xs = [b for mm, b in per if mm == m]
            pm[m] += sum(xs) / len(xs)
    return dict(cid=cid, mean=tot / reps, forf=forf, counts=[[m, b, n_] for (m, b), n_ in counts.items()],
                **{m: pm[m] / reps for m in MODES3})


def play_setting(pool, sname, setting, careers, reps, fade):
    cs = [c for c in careers if setting[5] is None or c[2] == setting[5] or (c[2] == 'dev' and c[1] == setting[5])]
    t0 = time.time()
    rows = pool.map(run_career, [(sname, setting, c[0], c[1], c[3], c[4], reps, fade) for c in cs], chunksize=1)
    dt = time.time() - t0
    cnt = {}
    for r in rows:
        for m, b, n in r['counts']:
            cnt[f'{m}|{b}'] = cnt.get(f'{m}|{b}', 0) + n
    res = dict(cid=[r['cid'] for r in rows], types=[c[1] for c in cs], fam=[c[2] for c in cs], counts=cnt, secs=dt,
               **{k: [r[k] for r in rows] for k in ('mean', 'forf') + MODES3})
    print(f'  {sname}: {dt:.1f}s for {len(cs)} careers x {reps} reps; mean esc {100 * np.mean(res["mean"]):.2f}%', flush=True)
    return res


# ------------------------------------------------------------------ dev
def check_persist_reproduces(res_persist, tol=1e-9):
    """D_persist must equal step 3 A_FULL_mode_on per career (same cids).  -> list of mismatch strings (empty = OK)."""
    old = json.load(open(STEP3_RESULTS))['results']['A_FULL_mode_on']
    pos = {c: i for i, c in enumerate(old['cid'])}
    bad = []
    for j, c in enumerate(res_persist['cid']):
        for k in ('mean',) + MODES3:
            if abs(res_persist[k][j] - old[k][pos[c]]) > tol:
                bad.append(f'{c} {k}: {res_persist[k][j]!r} != step3 {old[k][pos[c]]!r}')
    return bad


def _fmt_ci(d, level=LEVEL):
    m, lo, hi = boot(d, level)
    return f'{100 * m:+6.2f}pp [{100 * lo:+6.2f},{100 * hi:+6.2f}]', m, lo, hi


def counts_lines(res, names):
    L = ['branch counts (summed over careers x reps x runs; "alternating intent vs random intent under the same dodge policy"):',
         f'{"setting":16s} {"mode":7s} {"betray":>8s} {"cond":>8s} {"eps":>8s}']
    for n in names:
        if n not in res:
            continue
        for m in MODES3:
            c = res[n]['counts']
            L.append(f'{n:16s} {m:7s} {c.get(f"{m}|betray", 0):8d} {c.get(f"{m}|cond", 0):8d} {c.get(f"{m}|eps", 0):8d}')
    return L


def dev_report(res, fade):
    L = []; pr = lambda s='': L.append(s)
    pr(f'DEV (corpus {DEV_CORPUS}, offset 0): fade tuple under test = {fade}')
    cols = ('mean',) + MODES3
    pr(f'{"setting":16s} ' + ' '.join(f'{c:>24s}' for c in ('all',) + MODES3))
    for n in ('D_persist', 'D_fade'):
        if n in res:
            pr(f'{n:16s} ' + ' '.join(f'{x:>24s}' for x in
               (('%6.2f [%5.2f,%5.2f]' % tuple(100 * v for v in boot(res[n][c], LEVEL))) for c in cols)))
    pts = {}; lows = []
    for n in ('D_persist', 'D_fade'):
        if n not in res:
            continue
        pr(); pr(f'{n}: per type (all modes mean %)')
        ty = np.array(res[n]['types'])
        for t in dict.fromkeys(ty):
            k = ty == t
            pr(f'   {t:13s} {100 * np.array(res[n]["mean"])[k].mean():6.2f}   easy {100 * np.array(res[n]["easy"])[k].mean():6.2f}  '
               f'medium {100 * np.array(res[n]["medium"])[k].mean():6.2f}  hard {100 * np.array(res[n]["hard"])[k].mean():6.2f}')
        pr(f'{n}: ordering (paired per career)')
        for nm, (x, y) in (('easy - medium', ('easy', 'medium')), ('medium - hard', ('medium', 'hard'))):
            s, mm, lo, hi = _fmt_ci(np.array(res[n][x]) - np.array(res[n][y]))
            pr(f'   {nm:14s} {s}');
            if n == 'D_fade':
                lows.append(lo)
    if 'D_persist' in res and 'D_fade' in res:
        pr(); pr('fade - persist per mode (paired)')
        for c in cols:
            pr(f'   {"all" if c == "mean" else c:7s} {_fmt_ci(np.array(res["D_fade"][c]) - np.array(res["D_persist"][c]))[0]}')
    for ctrl, base, tag in (('D_ctrl', 'D_fade', 'fade'), ('D_ctrl_persist', 'D_persist', 'persist')):
        if ctrl in res and base in res:
            sel = [i for i, c in enumerate(res[base]['cid']) if c in set(res[ctrl]['cid'])]
            pos = {c: i for i, c in enumerate(res[base]['cid'])}
            idx = [pos[c] for c in res[ctrl]['cid']]
            pr(); pr(f'bait ({tag}) as_feint - feint_ctrl per mode, {len(idx)} careers paired.  {ESTIMAND}')
            for c in MODES3:
                pr(f'   {c:7s} {_fmt_ci(np.array(res[base][c])[idx] - np.array(res[ctrl][c]))[0]}')
    pr(); L.extend(counts_lines(res, ('D_fade', 'D_ctrl', 'D_persist', 'D_ctrl_persist')))
    if 'D_fade' in res:
        pts = {m: float(np.mean(res['D_fade'][m])) for m in MODES3}
        dec = dev_decision(pts, lows, fade)
        pr(); pr('bands (inclusive, point estimates): ' + str(BANDS))
        pr('D_fade points: ' + ' '.join(f'{m} {100 * pts[m]:.2f}' for m in MODES3) + f'   ordering 95% lows {[round(100 * x, 2) for x in lows]}')
        pr(f'DEV DECISION: {dec}')
    return L


def cmd_dev(a):
    from multiprocessing import Pool
    assert a.procs <= 3
    fade = parse_fade(a.fade)
    careers = dev_careers(a.smoke)
    assert all(c[4] != EM.FORBIDDEN for c in careers)
    out = a.out or os.path.join(TAPEOUT, 'runs', 's23', 'work', 'dev-smoke' if a.smoke else 'dev')
    os.makedirs(out, exist_ok=True)
    res = {}
    print(f'{len(careers)} careers, {a.reps} reps, fade {fade}, procs={a.procs}', flush=True)
    with Pool(a.procs) as pool:
        for n in ('D_persist', 'D_fade', 'D_ctrl', 'D_ctrl_persist'):
            res[n] = play_setting(pool, n, DEV_SETTINGS[n], careers, a.reps, fade)
            if n == 'D_persist':
                bad = check_persist_reproduces(res[n])
                if bad:
                    print('STOP: D_persist does not reproduce step 3 A_FULL_mode_on:\n  ' + '\n  '.join(bad[:10]), flush=True)
                    json.dump(dict(reps=a.reps, results=res), open(os.path.join(out, 'results.json'), 'w'))
                    sys.exit(2)
                print(f'  D_persist reproduces step 3 A_FULL_mode_on exactly on {len(res[n]["cid"])} careers', flush=True)
    json.dump(dict(reps=a.reps, fade=fade, results=res), open(os.path.join(out, 'results.json'), 'w'))
    L = dev_report(res, fade)
    open(os.path.join(out, 'report.txt'), 'w').write('\n'.join(L) + '\n')
    print('\n'.join(L), flush=True)


# ------------------------------------------------------------------ confirm / dry run
def conf_report(res, fade, C, dry):
    L = []; pr = lambda s='': L.append(s)
    if dry:
        pr('*** DRY RUN on corpus %d (confirmation seed block CONF_OFFSET=%d, ids %s#%d..) ***' % (C, CONF_OFFSET, '<type>', CONF_I0))
        pr(DRY_RULE)
    else:
        pr(f'CONFIRMATION on corpus {C}, CONF_OFFSET={CONF_OFFSET}')
    pr(f'fade tuple = {fade}; bands = {BANDS}')
    cols = ('mean',) + MODES3
    pr(f'{"setting":10s} ' + ' '.join(f'{c:>24s}' for c in ('all',) + MODES3) + '   n')
    for n, r in res.items():
        pr(f'{n:10s} ' + ' '.join(f'{x:>24s}' for x in (('%6.2f [%5.2f,%5.2f]' % tuple(100 * v for v in boot(r[c], LEVEL))) for c in cols))
           + f'   {len(r["cid"])}' + (f'  forfeits {sum(r["forf"])}' if n == 'C_forfeit' else ''))
    pr(); pr('C_FULL per family (all-modes mean %): ' + ' '.join(
        f'{f} {100 * np.mean(np.array(res["C_FULL"]["mean"])[np.array(res["C_FULL"]["fam"]) == f]):.2f}' for f in FAMILIES))
    if 'C_persist' in res:
        pr('C_FULL - C_persist per mode: ' + ' '.join(f'{c} {_fmt_ci(np.array(res["C_FULL"][c]) - np.array(res["C_persist"][c]))[0]}' for c in MODES3))
    pr(); L.extend(counts_lines(res, ('C_FULL', 'C_ctrl', 'C_persist')))
    pr(f'{ESTIMAND}')
    g = gates(res)
    pr(); pr('GATES')
    for k, v in g.items():
        if k != 'numbers':
            pr(f'   {k:20s} {v}')
    for k, v in g['numbers'].items():
        pr(f'   {k:20s} ' + (' '.join(f'{100 * x:+.2f}' for x in v) + '  (pp: mean lo hi)' if isinstance(v, tuple) else f'{100 * v:.2f}'))
    pr(f'RESULT: {"PASS" if g["PASS"] else "FAIL"}' + ('  (dry run: if FAIL do not open 20261121, ask Rahul)' if dry else ''))
    return L, g


def manifest_dict(fade):
    mods = sorted({m.__file__ for m in list(sys.modules.values()) if getattr(m, '__file__', None)
                   and os.path.abspath(m.__file__).startswith((HERE + os.sep))
                   and os.path.abspath(m.__file__).endswith('.py')})
    chips = sorted(set(R.chip_paths('C3', 2) + R.chip_paths('C0', 3)))
    cm = career_manifest(CONF_CORPUS)
    return dict(
        eval_step5_py=sha_file(os.path.join(HERE, 'eval_step5.py')), bots_modes_py=sha_file(os.path.join(HERE, 'bots_modes.py')),
        fade=json.dumps(fade, sort_keys=True), bands=json.dumps(BANDS, sort_keys=True),
        career_manifest_sha256=sha_json(cm), career_count=len(cm), conf_corpus=CONF_CORPUS, conf_offset=CONF_OFFSET, conf_i0=CONF_I0,
        families=json.dumps({f: 1.0 / len(FAMILIES) for f in FAMILIES}, sort_keys=True), reps=R.REPS,
        replicate_goffs=json.dumps([r * R.REP_STEP for r in range(R.REPS)]),
        settings=json.dumps({k: list(map(str, v)) for k, v in CONF_SETTINGS.items()}, sort_keys=True),
        chips=json.dumps({os.path.basename(p): sha_file(p) for p in chips}, sort_keys=True),
        modules=json.dumps({os.path.relpath(p, HERE): sha_file(p) for p in mods}, sort_keys=True))


CHECKED = ('eval_step5_py', 'bots_modes_py', 'fade', 'career_manifest_sha256')


def write_manifest(fade, outroot=STEP5):
    os.makedirs(outroot, exist_ok=True)
    d = manifest_dict(fade)
    with open(os.path.join(outroot, 'manifest.txt'), 'w') as fh:
        for k, v in d.items():
            fh.write(f'{k} {v}\n')
    return d


def read_manifest(outroot=STEP5):
    d = {}
    for line in open(os.path.join(outroot, 'manifest.txt')):
        k, _, v = line.rstrip('\n').partition(' '); d[k] = v
    return d


def preflight(C, i_am, fade, outroot=STEP5):
    """-> 'dry' | 'confirm'.  Raises SystemExit(msg) when refused.  Plays nothing and writes nothing."""
    if C == DEV_CORPUS:
        return 'dry'
    if C != CONF_CORPUS:
        raise SystemExit(f'refused: corpus {C} is neither the dry run ({DEV_CORPUS}) nor the confirmation ({CONF_CORPUS})')
    if not i_am:
        raise SystemExit('refused: corpus 20261121 needs --i-am-the-confirmation')
    if not os.path.exists(os.path.join(outroot, 'manifest.txt')):
        raise SystemExit('refused: manifest.txt does not exist')
    if os.path.exists(os.path.join(outroot, 'CONFIRM_LOCK')):
        raise SystemExit('refused: CONFIRM_LOCK exists (the confirmation was already opened)')
    rec = read_manifest(outroot); cur = manifest_dict(fade)
    for k in CHECKED:
        if str(rec.get(k)) != str(cur[k]):
            raise SystemExit(f'refused: manifest mismatch on {k}: recorded {rec.get(k)!r} != current {cur[k]!r}')
    return 'confirm'


def create_lock(outroot=STEP5):
    p = os.path.join(outroot, 'CONFIRM_LOCK')
    fd = os.open(p, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
    with os.fdopen(fd, 'w') as fh:
        fh.write(datetime.datetime.now().isoformat() + '\n')


def cmd_confirm(a):
    from multiprocessing import Pool
    assert a.procs <= 3
    fade = parse_fade(a.fade)
    C = a.corpus
    mode = preflight(C, a.i_am_the_confirmation, fade)
    dry = mode == 'dry'
    if a.smoke and not dry:
        raise SystemExit('refused: --smoke is only for the dry run')
    careers = conf_smoke(a.smoke) if a.smoke else conf_careers(C)
    out = a.out or os.path.join(STEP5, 'dryrun' if dry else 'confirm')
    if a.smoke and not a.out:
        out = os.path.join(TAPEOUT, 'runs', 's23', 'work', 'dryrun-smoke')
    if not dry:
        create_lock()                                    # BEFORE any career is played
    os.makedirs(out, exist_ok=True)
    res = {}
    names = list(CONF_SETTINGS)
    print(f'{mode}: {len(careers)} careers, corpus {C}, fade {fade}, procs={a.procs}', flush=True)
    with Pool(a.procs) as pool:
        for n in names:
            res[n] = play_setting(pool, n, CONF_SETTINGS[n], careers, a.reps, fade)
            json.dump(dict(reps=a.reps, fade=fade, corpus=C, results=res), open(os.path.join(out, 'results.json'), 'w'))
    if a.smoke:                                          # gates need the full structure; smoke prints means only
        L = [f'SMOKE {a.smoke}: means only (gates not computed on a subset)'] + [
            f'{n:10s} all {100 * np.mean(r["mean"]):.2f}  ' + ' '.join(f'{m} {100 * np.mean(r[m]):.2f}' for m in MODES3) + f'  n={len(r["cid"])}'
            for n, r in res.items()] + counts_lines(res, ('C_FULL', 'C_ctrl', 'C_persist'))
        if dry:
            L.insert(1, DRY_RULE)
    else:
        L, g = conf_report(res, fade, C, dry)
    open(os.path.join(out, 'report.txt'), 'w').write('\n'.join(L) + '\n')
    print('\n'.join(L), flush=True)


def parse_fade(s):
    if not s:
        return dict(FADE_V3)
    d = dict(kv.split('=') for kv in s.split(','))
    assert tuple(sorted(d)) == tuple(sorted(B.FADE_KEYS)) and all(v in B.FADE_VALUES for v in d.values()), d
    return d


def cmd_manifest(a):
    d = write_manifest(parse_fade(a.fade))
    print(f'wrote {os.path.join(STEP5, "manifest.txt")}  ({len(d)} fields, {d["career_count"]} careers)')


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest='cmd', required=True)
    for name in ('dev', 'confirm', 'manifest'):
        p = sub.add_parser(name)
        p.add_argument('--fade'); p.add_argument('--smoke', type=int); p.add_argument('--procs', type=int, default=3)
        p.add_argument('--reps', type=int, default=R.REPS); p.add_argument('--out')
        if name == 'confirm':
            p.add_argument('--corpus', type=int, required=True); p.add_argument('--i-am-the-confirmation', action='store_true')
    a = ap.parse_args()
    {'dev': cmd_dev, 'confirm': cmd_confirm, 'manifest': cmd_manifest}[a.cmd](a)


if __name__ == '__main__':
    main()
