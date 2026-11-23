"""Tests for eval_g2.py (gates, params, preflight, manifest, chase identity).  Run (from sim/):
uv run --no-project --with numpy --with pycryptodome python3 -I test_eval_g2.py
Failures are collected so a mutation shows which test went RED.  Only t_chase plays careers (2 + 6, 1 rep); never the holdout corpus."""
import os, sys, json, shutil, time, tempfile, types
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import eval_g2 as G
import eval_modes as EM

T0 = time.time()
FAILS = []


def run_t(name, fn):
    try:
        fn(); print('ok', name, flush=True)
    except BaseException as e:
        import traceback
        FAILS.append(name); print(f'RED {name}: {type(e).__name__}: {e}  @ line {traceback.extract_tb(e.__traceback__)[-1].lineno}', flush=True)


def arm(mean, easy=0.10, medium=0.05, hard=0.04, n=1):
    sz = lambda x: np.atleast_1d(np.asarray(x, float)).size
    n = max(n, sz(mean), sz(easy), sz(medium), sz(hard))
    f = lambda x: np.broadcast_to(np.atleast_1d(np.asarray(x, float)), (n,)).copy()
    return {'mean': f(mean), 'easy': f(easy), 'medium': f(medium), 'hard': f(hard)}


def mkres(full=0.10, g2l=0.05, chase=0.05, **g2l_modes):
    n = max(np.atleast_1d(np.asarray(x, float)).size for x in [full, g2l, chase] + list(g2l_modes.values()))
    return {'FULL': arm(full, n=n), 'FULL_G2L': arm(g2l, n=n, **g2l_modes), 'FULL_G2L_chase': arm(chase, n=n)}


# ------------------------------------------------------------------ G2-1
def t_g21():
    # a single career: boot mean == lower == upper == the exact difference
    g = G.gates_g2(mkres(full=0.50, g2l=0.49), 500)               # d = -0.010 exactly (up to float drift): mean <= -0.010 and upper < 0 -> PASS
    assert g['G2_1'] is True, g['numbers']['G2_1']
    g = G.gates_g2(mkres(full=0.50, g2l=0.4901), 500)              # d = -0.0099: not <= -0.010 -> FAIL
    assert g['G2_1'] is False and g['PASS'] is False
    # mean -0.02 but the paired upper is > 0 (two careers, one worse): must FAIL on the upper bound
    res = mkres(full=[0.50, 0.50], g2l=[0.40, 0.56])               # d = [-0.10, +0.06]: mean -0.02
    g = G.gates_g2(res, 2000)
    mm, lo, hi = g['numbers']['G2_1']
    assert abs(mm + 0.02) < 1e-12 and hi > 0, (mm, hi)             # discriminates: mean passes, upper does not
    assert g['G2_1'] is False
    # both bounds good with several careers -> PASS (mean -0.02, upper < 0)
    g = G.gates_g2(mkres(full=[0.5] * 5, g2l=[0.48, 0.47, 0.49, 0.48, 0.48]), 2000)
    assert g['numbers']['G2_1'][2] < 0 and g['G2_1'] is True
    # upper exactly 0 (d = [-0.03, 0.0]: mean -0.015 passes, upper == 0 is not < 0) -> FAIL  (mutation 'upper <= 0' must go RED)
    g = G.gates_g2(mkres(full=[0.5, 0.5], g2l=[0.47, 0.50]), 2000)
    assert g['numbers']['G2_1'][2] == 0.0 and g['numbers']['G2_1'][0] <= -0.010 and g['G2_1'] is False, g['numbers']['G2_1']


# ------------------------------------------------------------------ G2-2
def t_g22():
    # point exactly on each edge -> in band (inclusive); 1e-6 outside -> out.  Other modes stay in band with ordering intact.
    cases = {'easy': (dict(medium=0.05, hard=0.04), 0.08, 0.12),
             'medium': (dict(easy=0.10, hard=0.03), 0.035, 0.07),
             'hard': (dict(easy=0.10, medium=0.06), 0.025, 0.05)}
    for m, (others, lo, hi) in cases.items():
        for x in (lo, hi):
            g = G.gates_g2(mkres(**dict(others, **{m: x})), 500)
            assert g[f'G2_2_{m}_band'] is True and g['G2_2'] is True, (m, x)
        for x in (lo - 1e-6, hi + 1e-6):
            g = G.gates_g2(mkres(**dict(others, **{m: x})), 500)
            assert g[f'G2_2_{m}_band'] is False and g['G2_2'] is False and g['PASS'] is False, (m, x)
    # ordering: medium == hard (both in band) -> medium-hard lower = 0 -> FAIL
    g = G.gates_g2(mkres(easy=0.10, medium=0.04, hard=0.04), 500)
    assert g['G2_2_medium_gt_hard'] is False and g['G2_2'] is False
    # easy-medium lower <= 0 : easy 0.08, medium 0.07 -> lower 0.01 passes; ordering must be easy - medium (sign discriminates)
    g = G.gates_g2(mkres(easy=0.09, medium=0.07, hard=0.04), 500)
    assert g['G2_2_easy_gt_medium'] is True and g['G2_2_medium_gt_hard'] is True and g['G2_2'] is True
    # paired lower with spread: two careers, easy-medium diffs [0.12, -0.02] -> lower <= 0 although the mean 0.05 > 0
    res = mkres(easy=[0.18, 0.04], medium=[0.06, 0.06], hard=[0.04, 0.04])
    g = G.gates_g2(res, 2000)
    assert g['numbers']['G2_2_easy_gt_medium'][2] > 0 and g['G2_2_easy_gt_medium'] is False


# ------------------------------------------------------------------ G2-3
def t_g23():
    # FULL deliberately differs from chase so reading the wrong arm changes the verdict
    g = G.gates_g2(mkres(full=0.04, g2l=0.04, chase=0.045), 500)       # d = -0.005 vs chase: PASS (wrong variable: FULL gives 0 -> FAIL)
    assert g['G2_3'] is True, g['numbers']['G2_3']
    g = G.gates_g2(mkres(full=0.10, g2l=0.04, chase=0.0449), 500)      # d = -0.0049 vs chase: FAIL (wrong variable: -0.06 -> PASS)
    assert g['G2_3'] is False
    # mean -0.02 but upper >= 0 -> FAIL
    res = mkres(full=[0.5, 0.5], g2l=[0.40, 0.56], chase=[0.5, 0.5])
    g = G.gates_g2(res, 2000)
    assert g['numbers']['G2_3'][2] > 0 and g['G2_3'] is False
    # upper exactly 0 vs chase (d = [-0.03, 0.0]) -> FAIL
    g = G.gates_g2(mkres(full=[0.5, 0.5], g2l=[0.47, 0.50], chase=[0.5, 0.5]), 2000)
    assert g['numbers']['G2_3'][2] == 0.0 and g['numbers']['G2_3'][0] <= -0.005 and g['G2_3'] is False, g['numbers']['G2_3']


def t_ship():
    """v5 A12: SHIP iff G2-S (paired upper < 0) and G2-2.  Small gains ship even when G2-1 (-1.0pp) fails."""
    g = G.gates_g2(mkres(full=[0.06] * 5, g2l=[0.057, 0.056, 0.058, 0.057, 0.057], chase=[0.057] * 5), 2000)   # d about -0.3pp, all < 0
    assert g['numbers']['G2_1'][2] < 0 and g['G2_1'] is False and g['G2_S'] is True and g['SHIP'] is True and g['PASS'] is False
    g = G.gates_g2(mkres(full=[0.5, 0.5], g2l=[0.47, 0.50]), 2000)                  # upper exactly 0 -> not < 0
    assert g['numbers']['G2_1'][2] == 0.0 and g['G2_S'] is False and g['SHIP'] is False
    g = G.gates_g2(mkres(full=[0.5, 0.5], g2l=[0.40, 0.56]), 2000)                  # mean < 0 but upper > 0
    assert g['G2_S'] is False and g['SHIP'] is False
    g = G.gates_g2(mkres(full=0.06, g2l=0.05, chase=0.05, medium=0.08), 500)       # G2-S passes, medium out of band -> no SHIP
    assert g['G2_S'] is True and g['G2_2'] is False and g['SHIP'] is False


def t_nan_missing():
    for bad in (lambda r: r.pop('FULL_G2L_chase'), lambda r: r['FULL'].update(mean=np.array([float('nan')])),
                lambda r: r['FULL_G2L'].pop('hard'), lambda r: r['FULL'].update(easy=np.array([0.1, 0.1])),
                lambda r: (r['FULL'].update(cid=['a#1']), r['FULL_G2L'].update(cid=['a#2']), r['FULL_G2L_chase'].update(cid=['a#1']))):
        r = mkres(); bad(r)
        try:
            G.gates_g2(r, 100); raise AssertionError('accepted bad res')
        except ValueError:
            pass


# ------------------------------------------------------------------ params
def t_params():
    assert os.path.basename(G.CHIP) == 'chip_act_A-L_s1.json' and G.CHIP_SHA256 == '57bc8d100938c4c192e1ac599c6af444bbdcfa05068581140164c7c899e52f84'
    assert G.chip_sha_checked() == G.CHIP_SHA256
    assert G.DEV_CORPUS == 20261122 and G.HOLDOUT_CORPUS == 20261125 and G.OFFSET == 70_000_000 and G.I0 == 200_000
    assert G.SEED_TAG == 'outguardx-g2-v1' and G.NRUNS == 12 and G.NBOOT == 10000 and G.LEVEL == 95.0
    assert G.FADE_V4 == {'easy': 'none', 'medium': 'soft', 'hard': 'full'}
    assert G.R.REPS == 5 and [r * G.R.REP_STEP for r in range(5)] == json.loads(G.manifest_dict(G.HOLDOUT_CORPUS)['replicate_goffs'])
    import hashlib
    assert G.g2_seed('aware#200000', 20261125) == int.from_bytes(hashlib.sha256(b'outguardx-g2-v1|20261125|aware#200000').digest()[:8], 'big')
    hc = G.h7_careers(G.HOLDOUT_CORPUS); dc = G.h7_careers(G.DEV_CORPUS)
    assert len(hc) == 600 and len(set(c[0] for c in hc)) == 600 and set(c[1] for c in hc) == set(EM.TYPES10) and len(EM.TYPES10) == 10
    for t in EM.TYPES10:
        mine = [c for c in hc if c[1] == t]
        assert [c[0] for c in mine] == [f'{t}#{200000 + i}' for i in range(60)] and [c[3] for c in mine] == list(range(60))
    cm = G.career_manifest(G.HOLDOUT_CORPUS)
    assert all(m['order'] == hc[j][3] // 10 for j, m in enumerate(cm)) and {m['order'] for m in cm} == set(range(6))
    assert [c[0] for c in hc] == [c[0] for c in dc]                                  # same ids ...
    assert not ({c[4] for c in hc} & {c[4] for c in dc}), 'seeds shared with the dry run'      # ... disjoint seeds
    assert G.sha_json(G.career_manifest(G.HOLDOUT_CORPUS)) != G.sha_json(G.career_manifest(G.DEV_CORPUS))
    a = G.ARMS
    assert a['FULL_G2L'][4] == 'learned' and a['FULL_G2L_chase'][4] == 'chase' and a['FULL'][1] == 'C_FULL'
    assert a['S_FULL'][2] == 'scripter' and a['X_FULL'][3] == 'strong' and G.GATED == ('FULL', 'FULL_G2L', 'FULL_G2L_chase')
    src = open(os.path.join(HERE, 'eval_g2.py')).read()
    assert "nbmode='mode'" in src and "forfeit" not in src.replace('no forfeit', '')


# ------------------------------------------------------------------ chase identity + discrimination (plays 2 + 6 careers, 1 rep)
def t_chase():
    import data_r2 as D2, g2_target as GT, brain_p4 as BP, eval_r2 as R
    cs = G.h7_smoke(6, G.DEV_CORPUS)
    assert len(cs) == 6
    off = BP.ChipsP4(R.chipset('C3', 2), off={1})                     # G2off: G2 chip OFF, M0 policy
    for c in cs[:2]:
        cid, t, _, k, seed = c
        ml = [G.ORDERS[k // 10][r % 3] for r in range(G.NRUNS)]
        r = G.run_career(('FULL_G2L_chase', cid, t, k, seed, 1, G.FADE_V4))
        e, n, _, per = GT.play_career_g2(cid, t, off, ml, 'casual', D2, seed=seed, nruns=G.NRUNS, goff=0, nbmode='mode', forget=dict(G.FADE_V4),
                                         provider=None, detail=True)
        ref = {m: (lambda xs: sum(xs) / len(xs))([b for mm, b in per if mm == m]) for m in G.MODES3}
        assert r['mean'] == e / n and all(r[m] == ref[m] for m in G.MODES3), (cid, r, e / n, ref)
    diff = 0
    for c in cs:
        cid, t, _, k, seed = c
        a = G.run_career(('FULL_G2L', cid, t, k, seed, 1, G.FADE_V4)); b = G.run_career(('FULL_G2L_chase', cid, t, k, seed, 1, G.FADE_V4))
        diff += a['mean'] != b['mean']
    print('   chase-vs-G2L differing careers:', diff, 'of 6', flush=True)
    assert diff >= 1, 'FULL_G2L never differs from chase on 6 careers: the test cannot tell the arms apart'


# ------------------------------------------------------------------ preflight / lock
def t_preflight():
    def refused(*a, **kw):
        try:
            G.preflight(*a, **kw); return None
        except SystemExit as e:
            return str(e)
    # dry: only the dev corpus
    assert refused('dry', G.DEV_CORPUS, reps=5) is None
    for c in (20261125, 20261121, 12345):
        assert 'dry run only' in (refused('dry', c, reps=5) or ''), c
    assert 'reps' in (refused('dry', G.DEV_CORPUS, reps=1) or '') and refused('dry', G.DEV_CORPUS, reps=1, smoke=6) is None
    root = tempfile.mkdtemp(prefix='g2pf-'); dd = tempfile.mkdtemp(prefix='g2dd-')
    real_ref = refused
    refused = lambda *a, **kw: real_ref(*a, **dict(kw, dry_dir=dd)) if a and a[0] == 'holdout' else real_ref(*a, **kw)
    try:
        G.write_manifest(root)
        # no READY yet -> refused (A8: the dry run must have computed all gates first)
        assert 'READY' in (refused('holdout', G.HOLDOUT_CORPUS, True, root, reps=5) or '')
        assert G.write_ready(dd, {'G2_S': False, 'G2_2': True, 'SHIP': False, 'PASS': False}) is False   # failed dry run -> no READY
        assert not os.path.exists(os.path.join(dd, 'READY.json'))
        assert G.write_ready(dd, {'G2_S': True, 'G2_2': True, 'SHIP': True, 'PASS': False}) is True
        rp = os.path.join(dd, 'READY.json'); passing = open(rp).read()
        for bad in ({'G2_S': False, 'G2_2': True, 'SHIP': True}, {'G2_S': True, 'G2_2': True, 'SHIP': False}, {}):         # READY edited to a failed / missing verdict
            rj = json.loads(passing); rj['gates'] = bad; open(rp, 'w').write(json.dumps(rj))
            assert 'does not record' in (refused('holdout', G.HOLDOUT_CORPUS, True, root, reps=5) or ''), bad
        for k, v in (('corpus', G.HOLDOUT_CORPUS), ('career_manifest_sha256', '0' * 64)):     # READY from a non-dev population
            rj = json.loads(passing); rj['manifest'][k] = v; open(rp, 'w').write(json.dumps(rj))
            assert 'dev corpus' in (refused('holdout', G.HOLDOUT_CORPUS, True, root, reps=5) or ''), k
        open(rp, 'w').write(passing)
        assert 'manifest' not in (refused('holdout', G.HOLDOUT_CORPUS, True, root, reps=5) or '') and refused('holdout', G.HOLDOUT_CORPUS, True, root, reps=5) is None
        assert not os.path.exists(os.path.join(root, 'HOLDOUT_LOCK')), 'preflight must not create the lock'
        assert 'holdout only' in (refused('holdout', G.DEV_CORPUS, True, root) or '')
        assert 'i-am-the-holdout' in (refused('holdout', G.HOLDOUT_CORPUS, False, root) or '')
        assert 'smoke' in (refused('holdout', G.HOLDOUT_CORPUS, True, root, smoke=6) or '')
        assert 'reps' in (refused('holdout', G.HOLDOUT_CORPUS, True, root, reps=4) or '')
        # changed key / extra key / missing key
        lines = open(os.path.join(root, 'manifest.txt')).read().split('\n')
        mp = os.path.join(root, 'manifest.txt'); orig = '\n'.join(lines)
        open(mp, 'w').write(orig.replace('seed_tag outguardx-g2-v1', 'seed_tag outguardx-g2-v2'))
        assert 'mismatch on seed_tag' in (refused('holdout', G.HOLDOUT_CORPUS, True, root) or '')
        open(mp, 'w').write(orig + 'extra_key 1\n')
        assert 'mismatch on extra_key' in (refused('holdout', G.HOLDOUT_CORPUS, True, root) or '')
        open(mp, 'w').write('\n'.join(l for l in lines if not l.startswith('nbmode ')))
        assert 'mismatch on nbmode' in (refused('holdout', G.HOLDOUT_CORPUS, True, root) or '')
        open(mp, 'w').write('seed_tag wrong\n' + orig)                 # duplicate key (r90 LOW)
        assert 'duplicate' in (refused('holdout', G.HOLDOUT_CORPUS, True, root) or '')
        open(mp, 'w').write(orig)
        assert refused('holdout', G.HOLDOUT_CORPUS, True, root) is None
        # dry-run READY recorded under a different config (non-corpus key) -> refused
        rp = os.path.join(dd, 'READY.json'); rj = json.load(open(rp)); good = json.dumps(rj)
        rj['manifest']['nbmode'] = 'shared'; open(rp, 'w').write(json.dumps(rj))
        assert 'differ on nbmode' in (refused('holdout', G.HOLDOUT_CORPUS, True, root) or '')
        open(rp, 'w').write(good)
        assert refused('holdout', G.HOLDOUT_CORPUS, True, root) is None
        G.create_lock(root)
        assert 'HOLDOUT_LOCK' in (refused('holdout', G.HOLDOUT_CORPUS, True, root) or '')
        try:
            G.create_lock(root); raise AssertionError('second lock accepted')
        except FileExistsError:
            pass
    finally:
        shutil.rmtree(root, ignore_errors=True); shutil.rmtree(dd, ignore_errors=True)
    # no manifest at all
    root = tempfile.mkdtemp(prefix='g2pf-')
    try:
        assert 'manifest.txt does not exist' in (refused('holdout', G.HOLDOUT_CORPUS, True, root) or '')
    finally:
        shutil.rmtree(root, ignore_errors=True)


def t_lock_before_play():
    root = tempfile.mkdtemp(prefix='g2lk-'); real = (G.G2F, G.play_arm, G.preflight, G.G2_DRY)
    try:
        G.write_manifest(root)
        G.G2F = root; G.G2_DRY = os.path.join(root, 'dry'); os.makedirs(G.G2_DRY)
        G.write_ready(G.G2_DRY, {'G2_S': True, 'G2_2': True, 'SHIP': True})

        def boom(*a, **k):
            assert os.path.exists(os.path.join(root, 'HOLDOUT_LOCK')), 'play started before the lock existed'
            raise RuntimeError('played')
        G.play_arm = boom
        a = types.SimpleNamespace(procs=1, corpus=G.HOLDOUT_CORPUS, i_am_the_holdout=True, smoke=None, reps=5, out=os.path.join(root, 'out'))
        try:
            G.cmd_holdout(a); raise AssertionError('no play attempted')
        except RuntimeError as e:
            assert str(e) == 'played'
        assert os.path.exists(os.path.join(root, 'HOLDOUT_LOCK'))
        a.reps = 4
        try:
            G.cmd_holdout(a); raise AssertionError('reps 4 accepted')
        except SystemExit:
            pass
    finally:
        G.G2F, G.play_arm, G.preflight, G.G2_DRY = real
        shutil.rmtree(root, ignore_errors=True)


# ------------------------------------------------------------------ manifest
def t_report():
    """report() runs end to end on a full synthetic result (the s29 dry run crashed in report after playing every arm)."""
    n = 4; res = {}
    for arm in G.GATED + G.REPORTED:
        r = arm_ = mkres(full=[0.06] * n, g2l=[0.05] * n, chase=[0.05] * n)['FULL_G2L' if 'G2L' in arm else 'FULL']
        res[arm] = dict(r, cid=[f'x#{i}' for i in range(n)], types=['x'] * n)
    res['G2off'] = dict(res['FULL_G2L_chase'])
    L, g = G.report(res, G.DEV_CORPUS, True)
    assert any(l.startswith('SHIP (v5') for l in L) and any(l.startswith('CLAIM') for l in L) and any('A1 CHECK' in l and f'{n}/{n}' in l for l in L) and 'G2_1' in g, L[-5:]
    res['G2off'] = dict(res['FULL_G2L_chase'], cid=list(reversed(res['FULL_G2L_chase']['cid'])))   # same numbers, careers reordered
    L, _ = G.report(res, G.DEV_CORPUS, True)
    assert any('A1 CHECK' in l and 'MISMATCH' in l for l in L), [l for l in L if 'A1' in l]


def t_stale_ready():
    """A new full default dry run deletes an older READY before playing (Codex r92 HIGH)."""
    root = tempfile.mkdtemp(prefix='g2sr-'); real = (G.G2_DRY, G.play_arm)
    try:
        G.G2_DRY = root
        assert G.write_ready(root, {'G2_S': True, 'G2_2': True, 'SHIP': True}) is True
        def boom(*a, **k):
            assert not os.path.exists(os.path.join(root, 'READY.json')), 'stale READY still present while playing'
            raise RuntimeError('played')
        G.play_arm = boom
        a = types.SimpleNamespace(procs=1, corpus=G.DEV_CORPUS, smoke=None, reps=5, out=None)
        try:
            G.cmd_dry(a); raise AssertionError('no play attempted')
        except RuntimeError as e:
            assert str(e) == 'played'
        assert not os.path.exists(os.path.join(root, 'READY.json'))
    finally:
        G.G2_DRY, G.play_arm = real
        shutil.rmtree(root, ignore_errors=True)


def t_manifest():
    h = G.manifest_dict(G.HOLDOUT_CORPUS); d = G.manifest_dict(G.DEV_CORPUS)
    assert set(h) == set(d)
    differ = {k for k in h if str(h[k]) != str(d[k])}
    assert differ == {'corpus', 'career_manifest_sha256'}, differ
    mods = json.loads(h['modules'])
    assert 'eval_g2.py' in mods and os.path.join('train', 'train_g2.py') in mods and 'g2_target.py' in mods
    bc = json.loads(h['baseline_chips'])
    assert set(bc) == {os.path.basename(q) for q in G.R.chip_paths('C3', 2) + G.R.chip_paths('C0', 3)} and len(bc) == 4, bc
    real_sf = G.sha_file
    G.sha_file = lambda q, f=real_sf: ('0' * 64 if os.path.basename(q) == os.path.basename(G.R.chip_paths('C3', 2)[1]) else f(q))
    try:
        assert G.manifest_dict(G.HOLDOUT_CORPUS)['baseline_chips'] != h['baseline_chips'], 'a changed FULL G2 chip must change the manifest'
    finally:
        G.sha_file = real_sf
    assert h['chip_sha256'] == G.CHIP_SHA256 and h['career_count'] == 600 and len(h['prereg_sha256']) == 64 and h['eval_g2_py'] == G.sha_file(G.__file__)
    for k in ('settings', 'arms', 'reps', 'replicate_goffs', 'fade', 'bands', 'gate_thresholds', 'seed_tag', 'offset', 'i0'):
        assert k in h, k
    real = G.CHIP_SHA256
    G.CHIP_SHA256 = '0' * 64
    try:
        G.manifest_dict(G.HOLDOUT_CORPUS); raise AssertionError('chip sha mismatch accepted')
    except AssertionError as e:
        assert 'chip sha256 mismatch' in str(e), e
    finally:
        G.CHIP_SHA256 = real


for _n, _f in (('t_g21 G2-1 boundary / upper', t_g21), ('t_g22 G2-2 bands inclusive / ordering', t_g22), ('t_g23 G2-3 vs chase', t_g23),
               ('t_nan_missing', t_nan_missing), ('t_params', t_params), ('t_preflight', t_preflight), ('t_lock_before_play', t_lock_before_play),
               ('t_ship', t_ship), ('t_report', t_report), ('t_stale_ready', t_stale_ready), ('t_manifest', t_manifest), ('t_chase', t_chase)):
    run_t(_n, _f)
assert not FAILS, FAILS
print(f'PASS ({time.time() - T0:.1f}s)')
