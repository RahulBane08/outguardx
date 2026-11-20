"""Tests for eval_final_r2. Run: python3 -I test_eval_final_r2.py <chipdir with smoke chips + selection.json (rw=C2 seeds 1..5, C0 seeds 1..5)>
Plain asserts; each section prints ok."""
import os, sys, json, builtins, tempfile, shutil, hashlib
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
import numpy as np
import eval_final_r2 as F
import eval_r2 as R2
import eval_p4 as E
import brain_p4 as BP
import data_r2 as D2
import ref

ok = lambda s: print('ok  ', s, flush=True)
const = lambda c, n=100: np.full(n, c, float)


def moves_of(brain, cid, goff=0):
    mv = []; t = cid.rsplit('#', 1)[0]
    r = E.play_career(cid, t, brain, goff=goff, moves=mv, pol=D2, seed=D2.career_seed(cid))
    return r, bytes(mv)


def main():
    CD = sys.argv[1]
    ch = R2.chipset('C2', 1, CD)

    # ---- 1. HISToff default off, bit-identical
    for cid in ('timer#0', 'aware#3'):
        a = moves_of(BP.ChipsP4(ch), cid); b = moves_of(BP.ChipsP4(ch, hist=True), cid)
        assert a == b, 'hist=True differs from default'
    # golden sha of the pre-change brain (C2 s1 smoke chips), recorded before ChipsP4 was edited
    gold = {'timer#0': ((1, 5), 'dae24d96f49eea01'), 'aware#3': ((0, 3), 'c8334dd143a22c37')}
    for cid, (res, sha) in gold.items():
        r, mv = moves_of(BP.ChipsP4(ch), cid)
        assert r == res and hashlib.sha256(mv).hexdigest()[:16] == sha, (cid, r)
    ok('HISToff default off: same moves as hist=True and as the pre-change golden')

    # ---- 2. HISToff zeroes the last-6 block and PF; notebooks never learn
    on = BP.ChipsP4(ch); off = BP.ChipsP4(ch, hist=False)
    seen = {'last': 0, 'pf': 0}
    import hive6
    M, P = E.M, E.P
    mv = []
    # replay one career by hand so we can read live_bits of both brains in the same states
    import random, hive3
    cid = 'aware#3'; seed = D2.career_seed(cid); rng = random.Random(seed)
    p = D2.new_params('aware', rng); nb = hive6.new_nb(); cs_on = on.new_state()
    nrun = rng.randint(3, 6); grng = random.Random(seed * 1000)
    names = BP.DP.feature_names(6)
    nF = len(names['F']); l0 = 8; l1 = l0 + 24
    for run in range(nrun):
        st = hive6.new_run(M); mem = {'k': 0}; pmem = {}
        if p['type'] == 'mixture' and p['per'] == 'run':
            pmem['cur'] = rng.choices(range(len(p['subs'])), p['w'])[0]
        while st['status'] == ref.ACTIVE:
            v = hive6.briefing(M, st, nb, cs_on, P, on)
            lk = (v, v['confident'], v['top'], hive3.guard_plan(M, st, v, P))
            mvv = D2.act(p, st, lk, nb, mem, pmem, rng)
            # off-brain bits at the SAME state, fed the history brain's cs (non-empty last-6 and notebooks)
            boff = off.live_bits(M, st, nb, cs_on, v, P, 1)
            bon = on.live_bits(M, st, nb, cs_on, v, P, 1)
            assert all(x == 0 for x in boff[l0:l1]), 'HISToff last-6 block not zero'
            assert all(x == 0 for x in boff[nF:nF + 36]), 'HISToff PF not zero'
            seen['last'] += any(bon[l0:l1]); seen['pf'] += any(bon[nF:nF + 36])
            assert boff[:l0] == bon[:l0] and boff[l1:nF] == bon[l1:nF], 'HISToff changed non-history columns'
            st, nb, cs_on, ev = hive6.resolve(M, st, nb, cs_on, mvv, grng.getrandbits(256), P, on)
            if ev['caught']:
                mem = {'k': 0}
            else:
                mem['k'] += 1
    assert seen['last'] > 0 and seen['pf'] > 0, 'control: history brain must have nonzero last-6 and PF'
    ok('HISToff zeroes last-6 block and PF (history brain does not)')
    # notebooks off for real: after a full career under HISToff / NBoff the personal notebooks are still zero
    for kw in (dict(hist=False), dict(memory=False)):
        br = BP.ChipsP4(ch, **kw); nb2 = hive6.new_nb(); cs = br.new_state()
        for i in range(30):
            cs = br.learn(M, dict(room=i % 8, hist=i % 16, turn=i + 1), cs, i % 4)
        assert cs[0] == (0, 0, 0), kw
    cs = BP.ChipsP4(ch).new_state()
    for i in range(30):
        cs = BP.ChipsP4(ch).learn(M, dict(room=i % 8, hist=i % 16, turn=i + 1), cs, i % 4)
    assert cs[0] != (0, 0, 0), 'control: notebooks do learn with memory on'
    ok('HISToff and NBoff keep personal notebooks at zero; memory on learns')

    # ---- 3. gate logic
    n = 100
    base = dict(fj=const(0.0), g=[const(0.02)] * 3, aa=const(0.0))
    G = lambda **o: F.gates(o.get('fj', base['fj']), o.get('g', base['g']), o.get('aa', base['aa']), B_=2000)
    assert G()['overall']
    # (1) upper < +0.005
    assert G(fj=const(0.004))['g1']['ok'] and not G(fj=const(0.006))['g1']['ok'] and not G(fj=const(0.006))['overall']
    # (2) mean >= 0.010 per guard, each guard independent
    for i in range(3):
        for v, want in ((0.0101, True), (0.0099, False)):
            g = [const(0.02)] * 3; g[i] = const(v)
            r = G(g=g)
            assert r['g2'][i]['ok'] == want and r['overall'] == want, (i, v)
    # (2) lower > 0
    z = np.random.default_rng(0).normal(size=200); z = (z - z.mean()) / z.std()
    d = 0.0115 + z * 0.0115 / 2.17 * np.sqrt(200)       # mean 1.15pp, 95% lower > 0 but 98.33% lower <= 0
    _, l95, _ = F.boot(d, 95, 2000); m, l98, _ = F.boot(d, 98.33, 2000)
    assert l95 > 0 and l98 <= 0 and m >= 0.010, (l95, l98)
    r = G(g=[d, const(0.02, 200), const(0.02, 200)], fj=const(0.0, 200), aa=const(0.0, 200))
    assert not r['g2'][0]['ok'] and r['g2'][0]['level'] == 98.33 and not r['overall'], '98.33% level must be used for guards, not 95%'
    assert F.GUARD_LEVEL == 98.33 and F.LEVEL == 95.0
    # guard lower of the 98.33 CI is below the 95 CI lower (wider interval is the one used)
    assert r['g2'][0]['lo'] <= 0 < l95
    # (3) AA CI contains 0
    assert G(aa=const(0.0))['g3']['ok'] and not G(aa=const(0.01))['g3']['ok'] and not G(aa=const(-0.01))['g3']['ok']
    assert not G(aa=const(0.01))['overall']
    ok('gates: each of the three flips PASS->FAIL across its threshold; guards use 98.33%')

    # ---- 4. stats purity / determinism / equality with eval_p4.boot
    x = np.random.default_rng(1).normal(0.01, 0.05, 150)
    assert F.boot(x, 95, 3000) == F.boot(x, 95, 3000)
    assert F.boot(x, 95) == E.boot(x, 95)
    A = np.random.default_rng(2).normal(0.2, 0.05, (5, 80)); Bm = A + 0.01 + np.random.default_rng(3).normal(0, .01, (5, 80))
    t1 = F.two_way_boot(A, Bm, 1000); assert t1 == F.two_way_boot(A, Bm, 1000)
    assert abs(t1[0] - (A.mean(0) - Bm.mean(0)).mean()) < 1e-12 and t1[1] < t1[0] < t1[2]
    # seed resampling widens the CI relative to careers-only when seeds differ
    A2 = A + np.arange(5)[:, None] * 0.01
    w1 = F.two_way_boot(A2, Bm, 1000); w0 = F.boot((A2 - Bm).mean(0), 95, 1000)
    assert (w1[2] - w1[1]) > (w0[2] - w0[1]), 'two-way CI should include seed variance'
    ok('stats: deterministic, = eval_p4.boot, two-way CI includes seed variance')

    # ---- 5. AA offset actually used in play
    assert F.cond_goff('AA', 2) == 2 * F.REP_STEP + F.AA_OFFSET and F.cond_goff('FULL', 2) == 2 * F.REP_STEP
    assert all(F.cond_goff(c, 0) == 0 for c in F.CONDS if c != 'AA') and F.cond_goff('AA', 0) == E.AA_OFFSET
    seen_goff = {}
    _pc = F.E.play_career
    def spy(cid, ctype, brain, goff=0, **k):
        seen_goff.setdefault(len(seen_goff), goff); return _pc(cid, ctype, brain, goff=goff, **k)
    F.E.play_career = spy
    try:
        sets = dict(FULL=ch, JOINT=R2.chipset('C0', 1, CD))
        F.career_vals(('timer#0', 'timer', D2.career_seed('timer#0'), None, ('AA',)), sets)
        aa = sorted(seen_goff.values()); seen_goff.clear()
        F.career_vals(('timer#0', 'timer', D2.career_seed('timer#0'), None, ('FULL',)), sets)
        fu = sorted(seen_goff.values())
    finally:
        F.E.play_career = _pc
    assert aa == [r * F.REP_STEP + F.AA_OFFSET for r in range(5)] and fu == [r * F.REP_STEP for r in range(5)], (aa, fu)
    ok('AA plays goff = r*REP_STEP + AA_OFFSET; FULL plays r*REP_STEP')

    # ---- 6. once-only guard (temp results dir; test split never read: guard trips before/after on tmp files)
    tmp = tempfile.mkdtemp()
    try:
        try:
            F.run_final(tmp); raise AssertionError('ran without selection.json')
        except SystemExit as e:
            assert 'selection.json' in str(e)
        assert not os.path.exists(os.path.join(tmp, F.LOCK)), 'lock created without selection.json'
        json.dump(dict(rw='C2', deployed_seed=dict(C2=1, C0=1)), open(os.path.join(tmp, 'selection.json'), 'w'))
        open(os.path.join(tmp, F.LOCK), 'w').write('x')
        opened = []; _open = builtins.open
        builtins.open = lambda f, *a, **k: (opened.append(str(f)), _open(f, *a, **k))[1]
        try:
            try:
                F.run_final(tmp); raise AssertionError('ran with FINAL_LOCK present')
            except SystemExit as e:
                assert 'FINAL_LOCK' in str(e)
        finally:
            builtins.open = _open
        assert not any('test' in os.path.basename(p) or 'long_manifest' in p for p in opened if 'FINAL' not in p), opened
        assert not os.path.exists(os.path.join(tmp, 'final.json'))
        # first run creates the lock before playing: make the run fail right after the lock (no manifests in tmp)
        os.remove(os.path.join(tmp, F.LOCK))
        _od = D2.OUTDIR; D2.OUTDIR = tmp                      # test_manifest.json absent -> run dies after the lock
        try:
            try:
                F.run_final(tmp)
            except FileNotFoundError:
                pass
            assert os.path.exists(os.path.join(tmp, F.LOCK)), 'lock must exist before anything is played/read'
            try:
                F.run_final(tmp); raise AssertionError('second run allowed')
            except SystemExit as e:
                assert 'already run' in str(e)
        finally:
            D2.OUTDIR = _od
    finally:
        shutil.rmtree(tmp)
    ok('once-only guard: refuses without selection.json / with FINAL_LOCK; lock precedes any read; second run refused')

    # ---- 7. smoke never opens test.pkl / test_manifest.json / long_manifest.json, writes no lock
    out = tempfile.mkdtemp()
    opened = []; _open = builtins.open
    builtins.open = lambda f, *a, **k: (opened.append(str(f)), _open(f, *a, **k))[1]
    _pc2 = F.real_top1; F.real_top1 = lambda sets: {}        # real logs are not a split; skip for speed
    try:
        F.smoke(2, CD, out, procs=1, seeds=(1, 2))
    finally:
        builtins.open = _open; F.real_top1 = _pc2
    names = {os.path.basename(p) for p in opened}
    assert not names & {'test.pkl', 'test_manifest.json', 'long_manifest.json'}, names
    assert 'manifest.json' in names and os.path.isfile(os.path.join(out, 'final.json')) and os.path.isfile(os.path.join(out, 'final.txt'))
    assert not os.path.exists(os.path.join(out, F.LOCK)) and not os.path.exists(os.path.join(CD, F.LOCK))
    shutil.rmtree(out)
    ok('smoke: no test/long manifest opened, no lock, final.json/txt written')
    print('ALL OK', flush=True)


if __name__ == '__main__':
    main()
