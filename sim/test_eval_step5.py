"""Tests for eval_step5.py (decision functions, seed blocks, confirmation guards).  Run (from sim/):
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
    except AssertionError as e:
        import traceback
        FAILS.append(name); print(f'RED {name}: AssertionError: {e}  @ line {traceback.extract_tb(e.__traceback__)[-1].lineno}', flush=True)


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
            assert seed == D2.career_seed(cid, S.CONF_OFFSET, corpus)
            if fam == 'mixture_heldT':
                subs = tuple(s['type'] for s in D2.new_params('mixture', random.Random(seed))['subs'])
                assert subs == DP.subtypes(cid, corpus + S.CONF_OFFSET), (cid, subs)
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
        for key in S.CHECKED:
            lines = [(l if not l.startswith(key + ' ') else key + ' deadbeef') for l in orig.split('\n')]
            open(p, 'w').write('\n'.join(lines))
            assert f'mismatch on {key}' in (refused() or ''), key
        open(p, 'w').write(orig)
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


def t_manifest_contents():
    d = S.manifest_dict(S.FADE_V3)
    assert d['career_count'] == 300 and len(d['career_manifest_sha256']) == 64
    mods = json.loads(d['modules']); assert 'bots_modes.py' in mods and 'eval_step5.py' in mods and os.path.join('train', 'data.py') in mods
    assert len(json.loads(d['chips'])) == 4 and json.loads(d['fade']) == S.FADE_V3
    assert d['conf_offset'] == S.CONF_OFFSET == 70_000_000 and d['conf_i0'] == S.CONF_I0 == 200_000


def t_repro_check():
    old = json.load(open(S.STEP3_RESULTS))['results']['A_FULL_mode_on']
    sub = dict(cid=old['cid'][:5], **{k: list(old[k][:5]) for k in ('mean', 'easy', 'medium', 'hard')})
    assert S.check_persist_reproduces(sub) == []
    sub['medium'][2] += 1e-6
    assert len(S.check_persist_reproduces(sub)) == 1


def t_conf_report():
    res = mk()
    L, g = S.conf_report(res, S.FADE_V3, S.DEV_CORPUS, True)
    txt = '\n'.join(L)
    assert g['PASS'] and 'RESULT: PASS' in txt and 'DRY-RUN READINESS GATE' in txt and 'do NOT open 20261121' in txt
    assert 'alternating intent vs random intent under the same dodge policy' in txt and 'betray' in txt
    L, g = S.conf_report(mk(C_G1off=const(0.1, 0.05, 0.04)), S.FADE_V3, S.CONF_CORPUS, False)
    assert 'RESULT: FAIL' in '\n'.join(L) and 'DRY-RUN' not in '\n'.join(L)


def t_misc():
    assert S.parse_fade('easy=none,medium=soft,hard=full') == S.FADE_V3 and S.parse_fade(None) == S.FADE_V3
    assert S.forget_of('persist', S.FADE_V3) == {'easy': 'none', 'medium': 'none', 'hard': 'none'}
    assert S.forget_of('fade', S.FADE_V3) == S.FADE_V3
    assert S.DRY_RULE.startswith('DRY-RUN READINESS GATE') and 'do NOT open 20261121' in S.DRY_RULE


for _n, _f in (('bands edges inclusive', t_bands_edges), ('dev_decision', t_dev_decision), ('gates baseline PASS', t_gates_base),
               ('gates Ga', t_gates_Ga), ('gates Gb', t_gates_Gb), ('gates Gc', t_gates_Gc), ('gates Gbait', t_gates_Gbait),
               ('E1a confirmation mixture subs == new_params subs, TEST_FAM', t_e1_subs),
               ('E1b confirmation seeds disjoint from all other corpora', t_e1_disjoint),
               ('preflight / manifest / lock guards', t_preflight), ('manifest contents', t_manifest_contents),
               ('step3 reproduction check', t_repro_check), ('conf_report header/estimand/result', t_conf_report), ('misc', t_misc)):
    run_t(_n, _f)
assert not FAILS, FAILS
dt = time.time() - T0
print(f'PASS ({dt:.1f}s)')
