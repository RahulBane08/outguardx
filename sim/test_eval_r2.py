"""Tests for eval_r2. Run: python3 -I test_eval_r2.py [chipdir with smoke chips]"""
import os, sys, json, builtins
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
import numpy as np
import eval_r2 as V
import eval_p4 as E
import brain_p4 as BP
import data_r2 as D2
def main():
    global ok
    ok = lambda s: print('ok  ', s, flush=True)
    CD = sys.argv[1] if len(sys.argv) > 1 else V.CHIPDIR

    # tie rule (objective = escape rate, lowest best); C1<C2<C3 simplest first
    assert V.pick_rw({'C1': .200, 'C2': .205, 'C3': .198}) == 'C1'          # C3 best by 0.2pp -> simplest C1
    assert V.pick_rw({'C1': .204, 'C2': .210, 'C3': .200}) == 'C3'          # by 0.4pp -> C3
    assert V.pick_rw({'C1': .210, 'C2': .202, 'C3': .200}) == 'C2'          # C2 within 0.2pp, C1 not
    assert V.pick_rw({'C1': .203, 'C2': .205, 'C3': .200}) == 'C1'          # exactly 0.3pp is within
    ok('tie rule')
    # median rule
    assert V.pick_median({1: .5, 2: .3, 3: .4, 4: .2, 5: .6}) == 3
    assert V.pick_median({1: .4, 2: .4, 3: .1, 4: .9, 5: .8}) == 1          # median value .4 held by s1,s2 -> lower seed
    assert V.pick_median({1: .4, 2: .4, 3: .4, 4: .9, 5: .1}) == 1          # median value .4 held by s1,s2,s3 -> s1
    ok('median rule incl. tie')

    # no forbidden file is opened by the selection path (manifest read + chips + a 2-career eval)
    opened = []; _open = builtins.open
    builtins.open = lambda f, *a, **k: (opened.append(str(f)), _open(f, *a, **k))[1]
    try:
        careers = V.val_careers(2)
        cs = V.chipset('C1', 1, CD)
        v1 = V.val_objective(cs, careers, 1)
        v1b = V.val_objective(V.chipset('C1', 1, CD), careers, 1)
        json.dumps(V.pick_rw({'C1': 1, 'C2': 1, 'C3': 1}))
    finally:
        builtins.open = _open
    bad = ('test.pkl', 'test_manifest.json', 'long_manifest.json')
    assert opened and not any(p.endswith(bad) for p in opened), opened
    assert any(p.endswith('manifest.json') for p in opened)
    ok('never opens test.pkl / test_manifest / long_manifest')

    # determinism
    assert (v1 == v1b).all(); ok('determinism')
    # replicates differ: offset changes some outcomes (over a few careers, raw runs)
    cids = V.val_careers(6)
    diff = 0
    for cid, t in cids:
        a = E.play_career(cid, t, BP.ChipsP4(cs), goff=0, pol=D2, seed=D2.career_seed(cid))
        b = E.play_career(cid, t, BP.ChipsP4(cs), goff=V.REP_STEP, pol=D2, seed=D2.career_seed(cid))
        diff += a != b
    assert diff > 0, 'offset changed no outcome'
    assert V.REP_STEP == 1_000_000_007 and V.REPS == 5
    ok(f'replicates differ ({diff}/6 careers changed)')
    # career_value really averages the 5 offsets r*REP_STEP (not 5x offset 0)
    def raw(cid, t, g):
        e, n = E.play_career(cid, t, BP.ChipsP4(cs), goff=g, pol=D2, seed=D2.career_seed(cid)); return e / n
    nd = 0
    for cid, t in cids:
        want = sum(raw(cid, t, r * V.REP_STEP) for r in range(V.REPS)) / V.REPS
        assert abs(V.career_value((cid, t, cs)) - want) < 1e-12
        nd += abs(want - raw(cid, t, 0)) > 1e-12
    assert nd > 0, 'replicate average equals offset-0 value on every career'
    ok(f'career_value = mean over offsets r*1_000_000_007 ({nd}/6 differ from offset 0)')
    # parallel == serial
    assert (V.val_objective(cs, careers, 2) == v1).all(); ok('procs=2 == procs=1')

    # val ids == manifest val ids, disjoint from test ids (ids read only here, via helper)
    import _test_ids
    val = [c for c, _ in V.val_careers()]
    assert val == json.load(_open(os.path.join(D2.OUTDIR, 'manifest.json')))['splits']['val']['career_ids'] and len(val) == 537
    t = set(_test_ids.test_ids())
    assert t and not (set(val) & t) and len(set(val)) == len(val)
    ok(f'val ids = manifest val ({len(val)}), disjoint from {len(t)} test ids')
    print('ALL PASS')



if __name__ == "__main__":
    main()