"""Tests for eval_step5.py (v4: decision functions, H7/T5 seed blocks, confirmation guards).  Run (from sim/):
uv run --no-project --with numpy --with pycryptodome python3 -I test_eval_step5.py
Failures are collected so a mutation shows which test went RED.  No career is played; no real manifest/lock is touched."""
import os, sys, json, random, shutil, time, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import eval_step5 as S
import eval_modes as EM
import data as D
import data_r2 as D2
import data_p4 as DP
import bots_modes as B

T0 = time.time()
FAILS = []


def run_t(name, fn):
    try:
        fn(); print('ok', name, flush=True)
    except Exception as e:
        import traceback
        FAILS.append(name); print(f'RED {name}: {type(e).__name__}: {e}  @ line {traceback.extract_tb(e.__traceback__)[-1].lineno}', flush=True)


# ------------------------------------------------------------------ dev_decision
BASE_PT = {'easy': 0.10, 'medium': 0.05, 'hard': 0.04}
OK_LOWS = (0.01, 0.01)


def t_bands_edges():
    assert S.BANDS == {'easy': (0.08, 0.12), 'medium': (0.035, 0.07), 'hard': (0.025, 0.05)}
    for m, (lo, hi) in S.BANDS.items():
        assert S.in_band(m, lo) and S.in_band(m, hi), (m, 'inclusive edges')
        assert not S.in_band(m, lo - 1e-9) and not S.in_band(m, hi + 1e-9), (m, 'just outside')


def t_dev_decision():
    dd = S.dev_decision
    assert dd(BASE_PT, OK_LOWS) == 'GO'
    for m, (lo, hi) in S.BANDS.items():                         # edges inclusive -> GO
        assert dd(dict(BASE_PT, **{m: lo}), OK_LOWS) == 'GO', (m, lo)
        assert dd(dict(BASE_PT, **{m: hi}), OK_LOWS) == 'GO', (m, hi)
    for m, (lo, hi) in S.BANDS.items():                         # just above band -> STOP, even when another mode is below
        r = dd(dict(BASE_PT, **{m: hi + 1e-6}), OK_LOWS)
        assert r[0] == 'STOP', (m, r)
        other = 'hard' if m != 'hard' else 'medium'
        r = dd(dict(BASE_PT, **{m: hi + 1e-6, other: 0.001}), OK_LOWS)
        assert r[0] == 'STOP', ('above beats below', m, r)
    # hard below band: step Hard first
    r = dd(dict(BASE_PT, hard=0.0249), OK_LOWS)
    assert r == ('FALLBACK', {'easy': 'none', 'medium': 'soft', 'hard': 'soft'}), r
    # hard AND medium below, hard=full: Hard step first (medium untouched)
    r = dd(dict(BASE_PT, hard=0.01, medium=0.01), OK_LOWS)
    assert r == ('FALLBACK', {'easy': 'none', 'medium': 'soft', 'hard': 'soft'}), r
    # hard already soft, medium below -> medium none
    f2 = {'easy': 'none', 'medium': 'soft', 'hard': 'soft'}
    r = dd(dict(BASE_PT, hard=0.01, medium=0.01), OK_LOWS, f2)
    assert r == ('FALLBACK', {'easy': 'none', 'medium': 'none', 'hard': 'soft'}), r
    # medium below, hard in band, medium soft -> medium none
    r = dd(dict(BASE_PT, medium=0.0349), OK_LOWS)
    assert r == ('FALLBACK', {'easy': 'none', 'medium': 'none', 'hard': 'full'}), r
    # nothing left: hard soft + medium none and still below -> STOP; easy below -> STOP
    f3 = {'easy': 'none', 'medium': 'none', 'hard': 'soft'}
    assert dd(dict(BASE_PT, hard=0.01), OK_LOWS, f3)[0] == 'STOP'
    assert dd(dict(BASE_PT, medium=0.01), OK_LOWS, f3)[0] == 'STOP'
    assert dd(dict(BASE_PT, easy=0.0799), OK_LOWS)[0] == 'STOP'
    assert dd(dict(BASE_PT, hard=0.01), OK_LOWS, {'easy': 'none', 'medium': 'soft', 'hard': 'none'})[0] == 'STOP'
    # ordering lows: <= 0 -> STOP (0 exactly and negative), tiny positive -> GO, either one
    assert dd(BASE_PT, (0.0, 0.01))[0] == 'STOP' and dd(BASE_PT, (0.01, 0.0))[0] == 'STOP'
    assert dd(BASE_PT, (-0.001, 0.01))[0] == 'STOP'
    assert dd(BASE_PT, (1e-9, 1e-9)) == 'GO'


# ------------------------------------------------------------------ gates
N = 300
FAMS = [f for f in S.FAMILIES for _ in range(S.PER_FAMILY)]
CIDS = [f'{f}#{i}' for i, f in enumerate(FAMS)]
AS_IDX = [i for i, f in enumerate(FAMS) if f == 'as_feint']


def const(e, m, h):
    return {'easy': np.full(N, e), 'medium': np.full(N, m), 'hard': np.full(N, h)}


def mk(**kw):
    """PASS baseline; overrides replace whole settings (dict of per-mode arrays)."""
    base = const(0.10, 0.05, 0.04)
    res = {}
    for n in ('C_FULL', 'C_JOINT', 'S_FULL', 'S_JOINT', 'X_FULL', 'X_JOINT', 'C_G2off', 'C_NBoff'):
        res[n] = {k: v.copy() for k, v in base.items()}
    for g in ('C_G1off', 'C_G3off'):
        res[g] = {k: v + 0.02 for k, v in base.items()}
    res['C_ctrl'] = {k: v[:S.PER_FAMILY] - 0.02 for k, v in base.items()}
    for n, v in res.items():
        v['mean'] = (v['easy'] + v['medium'] + v['hard']) / 3
        v['cid'] = CIDS if n != 'C_ctrl' else [CIDS[i] for i in AS_IDX]
        v['fam'] = FAMS if n != 'C_ctrl' else ['as_feint'] * S.PER_FAMILY
        v['counts'] = {'easy|betray': 3, 'easy|cond': 40}; v['forf'] = [0] * len(v['cid'])
    for k, v in kw.items():
        res[k].update(v)
    return res


def gate(res):
    return S.gates(res, 2000)


def noisy(mean, amp=0.2, n=N):
    return np.where(np.arange(n) % 2 == 0, mean + amp, mean - amp)


def t_gates_base():
    g = gate(mk())
    assert g['PASS'] and g['Ga'] and g['Gb'] and g['Gc'] and g['Gbait'], {k: v for k, v in g.items() if k != 'numbers'}


def t_gates_Ga():
    def with_full(e, m, h):
        return gate(mk(C_FULL=const(e, m, h)))
    for mode, (lo, hi) in S.BANDS.items():                       # just outside band flips Ga_<mode>_band, nothing else matters
        for x in (lo - 5e-4, hi + 5e-4):
            vals = dict(easy=0.10, medium=0.05, hard=0.04); vals[mode] = x
            g = with_full(vals['easy'], vals['medium'], vals['hard'])
            assert g[f'Ga_{mode}_band'] is False and not g['Ga'] and not g['PASS'], (mode, x)
        vals = dict(easy=0.10, medium=0.05, hard=0.04)
        g = with_full(vals['easy'], vals['medium'], vals['hard'])
        assert g[f'Ga_{mode}_band'] is True
    # ordering: easy == medium (lower CI == 0, not > 0) fails; medium == hard fails
    g = with_full(0.05, 0.05, 0.04); assert g['Ga_easy_gt_medium'] is False and not g['PASS']
    g = with_full(0.10, 0.04, 0.04); assert g['Ga_medium_gt_hard'] is False and not g['PASS']
    # noisy paired difference with positive mean but lower bound <= 0 must fail ordering
    e = noisy(0.10, 0.2); mdl = np.full(N, 0.095)
    g = gate(mk(C_FULL=dict(easy=e, medium=mdl)))
    assert g['Ga_easy_gt_medium'] is False


def t_gates_Gb():
    for nm, (f_, j_) in (('casual', ('C_FULL', 'C_JOINT')), ('scripter', ('S_FULL', 'S_JOINT')), ('strong', ('X_FULL', 'X_JOINT'))):
        for d, ok in ((0.0049, True), (0.0051, False)):          # FULL - JOINT = d (medium)
            j = const(0.10, 0.05 - d, 0.04)
            g = gate(mk(**{j_: j}))
            assert g[f'Gb_{nm}'] is ok, (nm, d, g[f'Gb_{nm}'])
            assert g['Gb'] is ok and g['PASS'] is ok, (nm, d)
        # upper bound, not the mean: mean 0 but wide CI -> fails
        wide = const(0.10, 0.05, 0.04); wide['medium'] = noisy(0.05, 0.1)
        g = gate(mk(**{j_: wide}))
        assert g[f'Gb_{nm}'] is False, (nm, 'upper bound must be used')


def t_gates_Gc():
    # spec: G1off - FULL and G3off - FULL: mean >= 0.010 and 98.33% lower > 0  (sign as written: Goff - FULL)
    for gname in ('G1off', 'G3off'):
        key = f'C_{gname}'
        for d, ok in ((0.0105, True), (0.0095, False)):
            r = const(0.10, 0.05 + d, 0.04)
            g = gate(mk(**{key: r}))
            assert g[f'Gc_{gname}'] is ok, (gname, d)
            assert g['Gc'] is ok and g['PASS'] is ok, (gname, d)
        # mean >= 0.010 but lower <= 0
        r = const(0.10, 0.05, 0.04); r['medium'] = noisy(0.05 + 0.012, 0.2)
        g = gate(mk(**{key: r}))
        assert g[f'Gc_{gname}'] is False, (gname, 'lower bound must be > 0', g['numbers'][f'Gc_{gname}'])
    # sign: an off chip that does WORSE than FULL (Goff - FULL < 0) must fail
    assert gate(mk(C_G1off=const(0.10, 0.03, 0.04)))['Gc_G1off'] is False


def t_gates_Gbait():
    for m in S.MODES3:
        for d, ok in ((0.0055, True), (0.0045, False)):           # as_feint - ctrl = d
            ctrl = {k: v[:S.PER_FAMILY] for k, v in const(0.10, 0.05, 0.04).items()}
            ctrl[m] = np.full(S.PER_FAMILY, dict(easy=0.10, medium=0.05, hard=0.04)[m] - d)
            for k in S.MODES3:
                if k != m:
                    ctrl[k] = ctrl[k] - 0.02
            g = gate(mk(C_ctrl=ctrl))
            assert g[f'Gbait_{m}'] is ok and g['Gbait'] is ok and g['PASS'] is ok, (m, d)
        # mean ok, lower <= 0 (paired on 60 careers)
        ctrl = {k: v[:S.PER_FAMILY] - 0.02 for k, v in const(0.10, 0.05, 0.04).items()}
        base = dict(easy=0.10, medium=0.05, hard=0.04)[m]
        ctrl[m] = base - 0.012 + np.where(np.arange(S.PER_FAMILY) % 2 == 0, 0.2, -0.2)
        g = gate(mk(C_ctrl=ctrl))
        assert g[f'Gbait_{m}'] is False, (m, g['numbers'][f'Gbait_{m}'])
    # paired on the as_feint careers only: a big gap on the OTHER families must not leak in
    res = mk()
    arr = res['C_FULL']['medium'].copy(); arr[[i for i in range(N) if i not in AS_IDX]] = 0.30
    res['C_FULL']['medium'] = arr
    g = gate(res)
    assert abs(g['numbers']['Gbait_medium'][0] - 0.02) < 1e-9, g['numbers']['Gbait_medium']
    res = mk(); res['C_ctrl']['cid'] = list(reversed(res['C_ctrl']['cid']))
    try:
        gate(res)
    except AssertionError:
        return
    raise AssertionError('misaligned cids accepted')


# ------------------------------------------------------------------ E1 seeds
def t_e1_subs():
    C = S.CONF_CORPUS
    for corpus in (S.CONF_CORPUS, S.DEV_CORPUS):
        cs = S.conf_careers(corpus)
        assert len(cs) == 300 and len({c[0] for c in cs}) == 300
        n_mix = 0
        for cid, t, fam, k, seed in cs:
            assert seed == S.conf_seed(cid, corpus)
            if fam == 'mixture_heldT':
                subs = tuple(s['type'] for s in D2.new_params('mixture', random.Random(seed))['subs'])
                assert any(s in DP.TEST_FAM for s in subs), (cid, subs)
                n_mix += 1
        assert n_mix == 60


def t_e1_disjoint():
    TR = D2.TYPES_R2
    span = S.CONF_I0 + D2.LONG_I0                              # i in 0 .. CONF_I0 + LONG_I0 (wider than LONG_I0 + 1000 so offset 0 is caught)
    ranges = []                                                # (lo, hi) inclusive seed ranges of every existing/dev corpus block
    for corpus in (20261118, 20261120, 20261121, 20261122):
        for off in (0, D2.LONG_OFFSET):
            for k in range(len(TR)):
                base = corpus + off + 7919 * k
                ranges.append((base, base + span, f'{corpus}+{off} type {TR[k]}'))
    for corpus in (20261121, 20261122):                          # legacy v3 linear CONF block (the v3 dry run played 20261122's)
        for k in range(len(TR) + 1):
            base = corpus + S.CONF_OFFSET + 7919 * k
            ranges.append((base, base + span, f'legacy CONF block {corpus} k={k}'))
    base = EM.CORPUS + 7919 * len(TR)
    ranges.append((base, base + span, 'mode_feinter'))
    n = 0
    for C in (S.CONF_CORPUS, S.DEV_CORPUS):
        seeds = [c[4] for c in S.conf_careers(C)]
        assert len(set(seeds)) == len(seeds)
        for s in seeds:
            for lo, hi, what in ranges:
                assert not (lo <= s <= hi), (C, s, 'collides with', what)
            n += 1
    assert n == 600
    # and the confirmation set never contains the forbidden dev-corpus seed value in dev
    assert all(c[4] != EM.FORBIDDEN for c in S.dev_careers())


# ------------------------------------------------------------------ guards
def t_preflight():
    root = tempfile.mkdtemp(dir=os.path.join(S.TAPEOUT, 'runs', 's23', 'work'), prefix='t5-guard-')
    try:
        fade = S.FADE_V3
        assert S.preflight(S.DEV_CORPUS, False, fade, root) == 'dry'
        assert S.preflight(S.DEV_CORPUS, True, fade, root) == 'dry'
        S.write_manifest(fade, root)                           # a manifest exists: only the corpus check can refuse a bad corpus
        for bad in (1, 20261120, 20261123, 20261118):
            for flag in (False, True):
                got = None
                try:
                    got = S.preflight(bad, flag, fade, root)
                except SystemExit:
                    pass
                assert got is None, (bad, flag, 'bad corpus accepted', got)
        os.remove(os.path.join(root, 'manifest.txt'))
        def refused(flag=True, f=fade):
            try:
                S.preflight(S.CONF_CORPUS, flag, f, root)
            except SystemExit as e:
                return str(e)
            return None
        assert 'i-am-the-confirmation' in refused(False)
        assert 'manifest.txt does not exist' in refused()
        S.write_manifest(fade, root)
        assert refused() is None and S.preflight(S.CONF_CORPUS, True, fade, root) == 'confirm'
        assert 'mismatch on fade' in (refused(True, {'easy': 'none', 'medium': 'none', 'hard': 'full'}) or '')
        # tampered recorded hashes
        p = os.path.join(root, 'manifest.txt'); orig = open(p).read()
        for key in S.manifest_dict(fade):
            lines = [(l if not l.startswith(key + ' ') else key + ' deadbeef') for l in orig.split('\n')]
            open(p, 'w').write('\n'.join(lines))
            assert f'mismatch on {key}' in (refused() or ''), key
        open(p, 'w').write(orig)
        assert refused() is None
        # F1: key-set must match too (extra / missing key)
        open(p, 'w').write(orig + 'bogus_key 1\n'); assert 'mismatch on bogus_key' in (refused() or '')
        open(p, 'w').write(orig.split('\n', 1)[1]); assert 'mismatch on prereg_version' in (refused() or '')
        open(p, 'w').write(orig)
        # (a) one imported sim module changed, (b) one chip hash changed, (c) settings changed: all refused
        real_sha = S.sha_file
        mods = json.loads(S.manifest_dict(fade)['modules'])
        chipnames = set(json.loads(S.manifest_dict(fade)['chips']))
        victim = next(m for m in mods if m not in ('eval_step5.py', 'bots_modes.py'))
        def sha_tampered(match):
            return lambda q: ('0' * 64 if match(q) else real_sha(q))
        try:
            S.sha_file = sha_tampered(lambda q: os.path.relpath(q, S.HERE) == victim)
            assert 'mismatch on modules' in (refused() or ''), victim
            S.sha_file = sha_tampered(lambda q: os.path.basename(q) in chipnames)
            assert 'mismatch on chips' in (refused() or '')
        finally:
            S.sha_file = real_sha
        real_ps = S.POP_SETTINGS
        try:
            S.POP_SETTINGS = {p_: dict(v) for p_, v in real_ps.items()}
            n0 = next(iter(S.POP_SETTINGS['T5'])); S.POP_SETTINGS['T5'][n0] = tuple(S.POP_SETTINGS['T5'][n0]) + ('tampered',)
            assert 'mismatch on settings' in (refused() or '')
        finally:
            S.POP_SETTINGS = real_ps
        assert refused() is None
        S.create_lock(root)
        assert 'CONFIRM_LOCK' in (refused() or ''), 'lock must refuse'
        overwrote = True
        try:
            S.create_lock(root)
        except FileExistsError:
            overwrote = False
        assert not overwrote, 'second create_lock must fail'
    finally:
        shutil.rmtree(root, ignore_errors=True)


def t_preflight_reps():
    root = tempfile.mkdtemp(dir=os.path.join(S.TAPEOUT, 'runs', 's23', 'work'), prefix='t5-reps-')
    def refused(C, reps, smoke=None, flag=True):
        try:
            S.preflight(C, flag, S.FADE_V3, root, reps=reps, smoke=smoke)
        except SystemExit as e:
            return str(e)
        return None
    try:
        S.write_manifest(S.FADE_V3, root)
        assert 'reps' in (refused(S.CONF_CORPUS, 1) or ''), 'confirm with reps 1 must be refused'
        assert 'reps' in (refused(S.CONF_CORPUS, S.R.REPS + 1) or '')
        assert 'smoke' in (refused(S.CONF_CORPUS, S.R.REPS, smoke=5) or '')
        assert refused(S.CONF_CORPUS, S.R.REPS) is None
        assert not os.path.exists(os.path.join(root, 'CONFIRM_LOCK')), 'preflight must not create the lock'
        assert 'reps' in (refused(S.DEV_CORPUS, 1, flag=False) or ''), 'full dry run with reps 1 must be refused'
        assert refused(S.DEV_CORPUS, S.R.REPS, flag=False) is None
        assert refused(S.DEV_CORPUS, 1, smoke=3, flag=False) is None, 'smoke dry run may use other reps'
        # cmd_confirm path: refused before the lock is created (SystemExit raised in preflight, lock only after)
        import types
        a = types.SimpleNamespace(procs=1, fade=None, corpus=S.CONF_CORPUS, i_am_the_confirmation=True, smoke=None, reps=1, out=None)
        real_step5 = S.STEP5
        S.STEP5 = root
        try:
            try:
                S.cmd_confirm(a); raise AssertionError('cmd_confirm accepted reps 1')
            except SystemExit as e:
                assert 'reps' in str(e)
        finally:
            S.STEP5 = real_step5
        assert not os.path.exists(os.path.join(root, 'CONFIRM_LOCK'))
    finally:
        shutil.rmtree(root, ignore_errors=True)


def t_manifest_contents():
    d = S.manifest_dict(S.FADE_V3)
    assert d['career_count'] == 300 and len(d['career_manifest_sha256']) == 64
    mods = json.loads(d['modules']); assert 'bots_modes.py' in mods and 'eval_step5.py' in mods and os.path.join('train', 'data.py') in mods
    assert len(json.loads(d['chips'])) == 4 and json.loads(d['fade']) == S.FADE_V3
    assert d['prereg_version'] == 'v4' and d['prereg_sha256'] == S.sha_file(S.PREREG) and len(d['prereg_sha256']) == 64
    assert d['career_count_h7'] == 600 and len(d['career_manifest_h7_sha256']) == 64 and d['career_manifest_h7_sha256'] != d['career_manifest_sha256']
    st = json.loads(d['settings']); assert set(st) == {'H7', 'T5'} and len(st['H7']) == 13 and set(st['T5']) == {'C_FULL', 'C_JOINT', 'C_persist'}
    assert not hasattr(S, 'CHECKED')                           # preflight compares every manifest key
    assert d['conf_offset'] == S.CONF_OFFSET == 70_000_000 and d['conf_i0'] == S.CONF_I0 == 200_000


def t_repro_check():
    old = json.load(open(S.STEP3_RESULTS))['results']['A_FULL_mode_on']
    sub = dict(cid=old['cid'][:5], **{k: list(old[k][:5]) for k in ('mean', 'easy', 'medium', 'hard')})
    assert S.check_persist_reproduces(sub) == []
    sub['medium'][2] += 1e-6
    assert len(S.check_persist_reproduces(sub)) == 1


def t5_res(res):
    return {k: res[k] for k in ('C_FULL', 'C_JOINT')} | {'C_persist': {k: (v.copy() if hasattr(v, 'copy') else v) for k, v in res['C_FULL'].items()}}


def t_conf_report():
    res = mk()
    L, g = S.conf_report(res, t5_res(res), S.FADE_V3, S.DEV_CORPUS, True)
    txt = '\n'.join(L)
    assert g['PASS'] and 'RESULT: PASS' in txt
    assert 'v4 DRY-RUN READINESS (recorded before results): if Ga fails in the dry run, do NOT open 20261121; ask Rahul.' in txt
    assert 'v4 PASS = difficulty bands and ordering confirmed on the H7 casual population only.' in txt
    assert 'REPORTED (v4: not gated)' in txt and 'H7' in txt and 'T5' in txt
    assert S.P2_WORDING not in txt, 'P2 wording only when Gb/Gc fail'
    assert 'alternating intent vs random intent under the same dodge policy' in txt and 'betray' in txt
    # Ga passes, Gc fails -> still PASS, P2 wording printed, claim limit printed
    L, g = S.conf_report(mk(C_G1off=const(0.1, 0.05, 0.04)), None, S.FADE_V3, S.CONF_CORPUS, False)
    txt = '\n'.join(L)
    assert g['PASS'] and 'RESULT: PASS' in txt and 'DRY-RUN' not in txt
    assert 'Neither FULL superiority nor the pre-specified non-inferiority requirement was established across all prisoner policies.' in txt
    # Ga fails -> FAIL, no claim-limit-after-PASS line count change
    L, g = S.conf_report(mk(C_FULL=const(0.10, 0.05, 0.06)), None, S.FADE_V3, S.CONF_CORPUS, False)
    assert not g['PASS'] and 'RESULT: FAIL' in '\n'.join(L)
    assert '\n'.join(L).count(S.CLAIM_LIMIT) == 1, 'claim limit appears in the header only on FAIL'


# ------------------------------------------------------------------ v4: gates_v4
def one(e, m, h):
    """a single-career res: means are exact (no float drift) so inclusive band edges can be tested exactly"""
    return {'C_FULL': {'easy': np.array([e]), 'medium': np.array([m]), 'hard': np.array([h])}}


def _o(d):
    return one(d['easy'], d['medium'], d['hard'])


def t_gates_v4_band_edges():
    base = dict(easy=0.10, medium=0.05, hard=0.04)
    assert S.gates_v4(one(base['easy'], base['medium'], base['hard']), 500)['PASS'] is True
    # per mode: lo edge, hi edge inclusive -> that mode's band flag True; 1e-9 outside -> False and PASS False.  Other modes stay in band
    # and ordering holds (hard=0.03 when medium sits at 0.035; medium=0.06 when hard sits at 0.05).
    cases = {'easy': (dict(medium=0.05, hard=0.04), 0.08, 0.12),
             'medium': (dict(easy=0.10, hard=0.03), 0.035, 0.07),
             'hard': (dict(easy=0.10, medium=0.06), 0.025, 0.05)}
    for mode, (others, lo, hi) in cases.items():
        for x in (lo, hi):
            g = S.gates_v4(_o(dict(others, **{mode: x})), 500)
            assert g[f'Ga_{mode}_band'] is True and g['Ga'] is True and g['PASS'] is True, (mode, x, g)
        for x in (lo - 1e-9, hi + 1e-9):
            g = S.gates_v4(_o(dict(others, **{mode: x})), 500)
            assert g[f'Ga_{mode}_band'] is False and g['PASS'] is False, (mode, x, g)
            for o in S.MODES3:
                if o != mode:
                    assert g[f'Ga_{o}_band'] is True, (mode, x, o)


def t_gates_v4_ordering():
    # lower bound exactly 0 with a POSITIVE mean must FAIL: 4 careers with diff exactly 0, 1 with diff 0.02 (P(all-zero resample)=0.33 > 2.5%)
    z = np.array([0.10, 0.10, 0.10, 0.10, 0.10]); pos = np.array([0.10, 0.10, 0.10, 0.10, 0.08])
    res = {'C_FULL': {'easy': z, 'medium': pos, 'hard': np.full(5, 0.04)}}
    g = S.gates_v4(res, 2000)
    mm, lo, hi = g['numbers']['Ga_easy_gt_medium']
    assert lo == 0.0 and mm > 0, (mm, lo)
    assert g['Ga_easy_gt_medium'] is False and g['PASS'] is False
    res = {'C_FULL': {'easy': np.full(5, 0.10), 'medium': z, 'hard': pos}}
    g = S.gates_v4(res, 2000)
    mm, lo, hi = g['numbers']['Ga_medium_gt_hard']
    assert lo == 0.0 and mm > 0 and g['Ga_medium_gt_hard'] is False and g['PASS'] is False, (mm, lo)
    # discriminating twin: every diff just above 0 -> lower > 0 -> the flag is True
    tiny = np.array([0.10 - 1e-9] * 5)
    g = S.gates_v4({'C_FULL': {'easy': z, 'medium': tiny, 'hard': np.full(5, 0.04)}}, 2000)
    assert g['numbers']['Ga_easy_gt_medium'][1] > 0 and g['Ga_easy_gt_medium'] is True
    # negative direction (medium > easy) fails
    g = S.gates_v4({'C_FULL': {'easy': np.full(5, 0.05), 'medium': np.full(5, 0.06), 'hard': np.full(5, 0.04)}}, 2000)
    assert g['Ga_easy_gt_medium'] is False


def t_gates_v4_ignores_rest():
    res = mk(C_JOINT=const(0.10, 0.03, 0.04), C_G1off=const(0.10, 0.05, 0.04), C_G3off=const(0.10, 0.05, 0.04),
             C_ctrl={k: v[:S.PER_FAMILY] for k, v in const(0.10, 0.05, 0.04).items()})
    gr = gate(res)
    assert gr['Gb'] is False and gr['Gc'] is False and gr['Gbait'] is False and gr['PASS'] is False, 'inputs must make Gb, Gc, bait fail'
    g = S.gates_v4(res, 2000)
    assert g['Ga'] is True and g['PASS'] is True, g
    # and it reads only C_FULL
    assert S.gates_v4({'C_FULL': res['C_FULL']}, 2000)['PASS'] is True
    # a failing Ga still fails when everything else is perfect
    assert S.gates_v4(mk(C_FULL=const(0.10, 0.05, 0.06)), 2000)['PASS'] is False


# ------------------------------------------------------------------ v4: H7 population
def t_h7_population():
    for C in (S.CONF_CORPUS, S.DEV_CORPUS):
        cs = S.h7_careers(C)
        assert len(cs) == 600 and len({c[0] for c in cs}) == 600 and len({c[4] for c in cs}) == 600
        assert tuple(dict.fromkeys(c[1] for c in cs)) == EM.TYPES10 == tuple(D.BASE) + ('mode_feinter',)
        for t in EM.TYPES10:
            mine = [c for c in cs if c[1] == t]
            assert [c[3] for c in mine] == list(range(60))
            assert [c[0] for c in mine] == [f'{t}#{S.CONF_I0 + i}' for i in range(60)]
            assert all(c[2] == t for c in mine)
            assert [c[3] // 10 for c in mine] == sorted(c[3] // 10 for c in mine) and sorted(set(c[3] // 10 for c in mine)) == list(range(6))
            for c in mine:
                assert c[4] == S.conf_seed(c[0], C)
    # as_feint / table appear in BOTH populations (H7 and T5): allowed only as identical careers (same cid, same type, same seed, same order)
    h = {c[0]: c for c in S.h7_careers(S.CONF_CORPUS)}; t5 = {c[0]: c for c in S.conf_careers(S.CONF_CORPUS)}
    shared = set(h) & set(t5)
    assert shared == {f'{t}#{S.CONF_I0 + i}' for t in ('as_feint', 'table') for i in range(60)}, sorted(shared)[:3]
    for cid in shared:
        a, b = h[cid], t5[cid]
        assert (a[1], a[3], a[4]) == (b[1], b[3], b[4]), (cid, a, b)          # same type, same career index (=> same order), same seed
    # no seed is shared by two DIFFERENT careers across the two populations
    by_seed = {}
    for c in list(h.values()) + list(t5.values()):
        by_seed.setdefault(c[4], set()).add(c[0])
    assert all(len(v) == 1 for v in by_seed.values()), [v for v in by_seed.values() if len(v) > 1][:3]


def t_h7_disjoint():
    TR = D2.TYPES_R2
    span = S.CONF_I0 + D2.LONG_I0
    ranges = []
    for corpus in (20261118, 20261120, 20261121, 20261122):
        for off in (0, D2.LONG_OFFSET):
            for k in range(len(TR)):
                base = corpus + off + 7919 * k
                ranges.append((base, base + span, f'{corpus}+{off} type {TR[k]}'))
    for corpus in (20261121, 20261122):
        for k in range(len(TR) + 1):
            base = corpus + S.CONF_OFFSET + 7919 * k
            ranges.append((base, base + span, f'legacy CONF block {corpus} k={k}'))
    base = EM.CORPUS + 7919 * len(TR)
    ranges.append((base, base + span, 'eval_modes mode_feinter'))
    for C in (S.CONF_CORPUS, S.DEV_CORPUS):
        for cid, t, fam, i, s in S.h7_careers(C):
            for lo, hi, what in ranges:
                assert not (lo <= s <= hi), (C, cid, s, 'collides with', what)


def t_mode_feinter_seed():
    for C in (S.CONF_CORPUS, S.DEV_CORPUS):
        for i in (0, 1, 59):
            assert S.h7_seed('mode_feinter', i, C) == S.conf_seed(f'mode_feinter#{S.CONF_I0 + i}', C)
    assert all(S.h7_seed('mode_feinter', i, S.CONF_CORPUS) != EM.career_seed('mode_feinter', j) for i in range(60) for j in range(60))


def t_conf_vs_dry_disjoint():
    """v4 provenance: no confirmation career (C=20261121, H7 + T5) shares a seed with ANY dry-run career (C=20261122, H7 + T5,
    hash seeds) nor with the v3 dry run (legacy linear seeds of the T5 ids at 20261122, incl. skipped mixture ids)."""
    conf = {c[4] for c in S.h7_careers(S.CONF_CORPUS)} | {c[4] for c in S.conf_careers(S.CONF_CORPUS)}
    dry = {c[4] for c in S.h7_careers(S.DEV_CORPUS)} | {c[4] for c in S.conf_careers(S.DEV_CORPUS)}
    v3 = {S.legacy_conf_seed(f'{t}#{S.CONF_I0 + j}', S.DEV_CORPUS) for t in D2.TYPES_R2 for j in range(2000)}
    assert len(conf) == 600 + 300 - 120, len(conf)              # as_feint/table shared identically between H7 and T5
    assert not conf & dry, sorted(conf & dry)[:3]
    assert not conf & v3, sorted(conf & v3)[:3]
    # exact check against the v3 dry run actually played (every cid in its results.json)
    rp = os.path.join(S.TAPEOUT, 'runs', 's23', 'step5', 'dryrun', 'results.json')
    if not os.path.exists(rp):
        print(f'  SKIP exact v3 dry-run check: {rp} missing', flush=True)
        return
    played = {cid for r in json.load(open(rp))['results'].values() for cid in r['cid']}
    assert played, 'v3 results.json has no cids'
    envelope = {f'{t}#{S.CONF_I0 + j}' for t in D2.TYPES_R2 for j in range(2000)}
    assert played <= envelope, sorted(played - envelope)[:3]      # the 2,000-id envelope covers everything played
    v3_played = {S.legacy_conf_seed(cid, 20261122) for cid in played}
    assert len(v3_played) > 0 and not conf & v3_played, sorted(conf & v3_played)[:3]


def t_preflight_prereg():
    root = tempfile.mkdtemp(dir=os.path.join(S.TAPEOUT, 'runs', 's23', 'work'), prefix='t5-prereg-')
    real = S.PREREG
    try:
        copy = os.path.join(root, 'prereg-copy.txt'); shutil.copy(real, copy)
        S.PREREG = copy
        S.write_manifest(S.FADE_V3, root)
        assert S.preflight(S.CONF_CORPUS, True, S.FADE_V3, root) == 'confirm'
        open(copy, 'a').write('x')                              # one byte appended to the pre-registration
        try:
            S.preflight(S.CONF_CORPUS, True, S.FADE_V3, root)
            raise AssertionError('preflight accepted a changed prereg file')
        except SystemExit as e:
            assert 'mismatch on prereg_sha256' in str(e), str(e)
        open(copy, 'wb').write(open(real, 'rb').read())         # restore -> accepted again
        assert S.preflight(S.CONF_CORPUS, True, S.FADE_V3, root) == 'confirm'
    finally:
        S.PREREG = real
        shutil.rmtree(root, ignore_errors=True)


def t_misc():
    assert S.parse_fade('easy=none,medium=soft,hard=full') == S.FADE_V3 and S.parse_fade(None) == S.FADE_V3
    assert S.forget_of('persist', S.FADE_V3) == {'easy': 'none', 'medium': 'none', 'hard': 'none'}
    assert S.forget_of('fade', S.FADE_V3) == S.FADE_V3
    assert S.DRY_RULE.startswith('v4 DRY-RUN READINESS') and 'do NOT open 20261121' in S.DRY_RULE
    assert S.DRY_DIR == 'dryrun-v4' and os.path.basename(S.STEP5) == 'step5' and S.DRY_DIR != 'dryrun'   # the v3 dry run output is never overwritten
    assert S.POPS == ('H7', 'T5') and S.PREREG_VERSION == 'v4'
    assert set(S.T5_SETTINGS) == {'C_FULL', 'C_JOINT', 'C_persist'} and len(S.CONF_SETTINGS) == 13


for _n, _f in (('bands edges inclusive', t_bands_edges), ('dev_decision', t_dev_decision), ('gates baseline PASS', t_gates_base),
               ('gates Ga', t_gates_Ga), ('gates Gb', t_gates_Gb), ('gates Gc', t_gates_Gc), ('gates Gbait', t_gates_Gbait),
               ('E1a confirmation mixture subs == new_params subs, TEST_FAM', t_e1_subs),
               ('E1b confirmation seeds disjoint from all other corpora', t_e1_disjoint),
               ('preflight / manifest / lock guards', t_preflight), ('manifest contents', t_manifest_contents), ('preflight reps/smoke guards', t_preflight_reps),
               ('step3 reproduction check', t_repro_check),
               ('v4 gates_v4 band edges (inclusive, exact)', t_gates_v4_band_edges), ('v4 gates_v4 ordering lower=0 fails', t_gates_v4_ordering),
               ('v4 gates_v4 ignores Gb/Gc/bait', t_gates_v4_ignores_rest), ('v4 H7 population + T5 overlap identical', t_h7_population),
               ('v4 H7 seeds disjoint from all corpora', t_h7_disjoint), ('v4 mode_feinter seed formula', t_mode_feinter_seed),
               ('v4 confirmation seeds disjoint from v4 + v3 dry runs', t_conf_vs_dry_disjoint),
               ('v4 preflight refuses changed prereg', t_preflight_prereg), ('conf_report header/estimand/result', t_conf_report), ('misc', t_misc)):
    run_t(_n, _f)
assert not FAILS, FAILS
dt = time.time() - T0
print(f'PASS ({dt:.1f}s)')
