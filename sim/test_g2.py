"""Tests for sim/g2_target.py + sim/g2_label.py (G2 learned-target experiment, chunk G2a; prereg runs/s23/g2-prereg.txt v2).
Run (from sim/, through safe-run): uv run --no-project --with numpy --with pycryptodome python3 -I test_g2.py [section ...]
Plain asserts; each section prints "ok <name>"; last line PASS; exit 1 on failure.  No section reads corpus seeds 20261121 / 20261125.

Sections -> acceptance item:
  identity     (a) forced action 0 (and 11..15, and conf < thr) == G2off EXACTLY: state, nb, cs, events (every step) + career escapes / NB traces,
                   >= 30 careers, all 3 modes, fade v4, casual + scripter + strong + mode_feinter; a real target action must differ (discrimination).
  consistency  g2_target.plan_rolled / catch_prob7 with no target == modes.plan_mode / bots_modes.catch_prob (exact).
  planner      v5-G2 planner vs an independent oracle on the exhaustive guard-position grid (+ chip states): room = choose(pos, k-1, reserved),
               11..15 / conf < thr / stunned G2 == M0, reservation property.
  hidden       hide-word rule at the boundaries (r < P_TOP[c] follows; miss -> M0 plan incl. its own roll), shown target fixed.
  stun10       A10 (prereg v3): transit -> no stun; arrival -> stun; random placement -> no stun; fallback (miss / reserved target) -> baseline.
  stun         target-based stun (follows -> target, miss -> M0) against a recomputed oracle.
  borrow   (f) G1/G3 never borrow the new target; G2's M0 forecast stays borrowable.
  estimator(b) turn-1 term exact vs 20k-ish Monte Carlo of the real resolve; two-turn estimator unbiased vs a plain Monte Carlo; K=1 formula.
  isolation(c) replay leaves live state untouched (deep equality incl. rng.getstate, brain cache identity); same snapshot twice identical.
  dedupe       deduped == per-candidate evaluation (pairing), exactly.
  tiebreak (d) ties -> lowest id, non-positive -> 0 (unit + live rows).
  inputs   (e) the 219 chip inputs of a row are the live chip bits, unchanged by replays, and carry no hide-roll-derived field.
"""
import os, sys, copy, random, time, math, inspect, traceback
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
from fractions import Fraction
import maps, data as D, data_r2 as D2, ref, hive2, hive3, hive6, modes, bots_modes as B
import eval_r2 as R, brain_p4 as BP
import g2_target as T, g2_label as L
from hive3 import G1, G2, G3, G1B, GUARDS, PhaseMap
from modes import P_TOP

M, P = maps.HOUSE, hive3.DEFAULT
FADE = dict(L.FADE_V4)
T0 = time.time()
_CH = []


def chips():
    if not _CH:
        _CH.append(R.chipset('C3', 2))
    return _CH[0]


def mkbrain():
    return BP.ChipsP4(chips(), off={1})


def ok(name):
    print('ok', name, '(%.1fs)' % (time.time() - T0), flush=True)


def mode_list(i):
    o = L.ORDERS[i % 6]
    return [o[r % 3] for r in range(L.NRUNS)]


def exclude_forbidden(seed):
    assert seed // 1 not in T.FORBIDDEN_CORPORA


# ------------------------------------------------------------------ state collection
TYPES = ('aware', 'noisy_habit', 'mixture', 'habitual', 'rusher', 'safe', 'random', 'table', 'timer', 'as_feint')


def collect(ncareers=10, every=5, offset=0, maxn=None):
    """Live pre-move states from FULL-G1/G3 careers (G2 = action 0): list of dicts(st, nb, cs, brain, mode, shown, prev_seed, seed, move)."""
    out = []
    for j in range(ncareers):
        t = TYPES[(j + offset) % len(TYPES)]
        cid = f'{t}#{(j + offset) * 3 + 1}'
        seed = D2.career_seed(cid)
        brain = mkbrain()
        ctr = [0]
        cur = {}

        def on_row(s):
            if ctr[0] % every == 0:
                cur['snap'] = dict(st=s['st'], nb=s['nb'], cs=s['cs'], brain=s['brain'], mode=s['mode'], shown=s['shown'],
                                   run=s['run'], turn=s['turn'], cid=cid)
            else:
                cur['snap'] = None
            ctr[0] += 1

        def on_step(i):
            if cur.get('snap') is not None:
                sn = cur['snap']; sn['seed'] = i['seed']; sn['move'] = i['move']; out.append(sn)

        T.play_career_g2(cid, t, brain, mode_list(j), 'casual', D2, seed=seed, nruns=L.NRUNS, nbmode='mode', forget=dict(FADE),
                         on_row=on_row, on_step=on_step)
    return out if maxn is None else out[:maxn]


_STATES = {}


def states(n=10, every=5, offset=0):
    k = (n, every, offset)
    if k not in _STATES:
        _STATES[k] = collect(n, every, offset)
    return _STATES[k]


def cmp_ev(a, b):
    assert set(b) - set(a) == {'g2'} or set(b) == set(a), (set(a) ^ set(b))
    for k in a:
        assert a[k] == b[k], k


# ------------------------------------------------------------------ (a) identity
def run_identity(cids_types, kind, provider_f, label):
    """Per career: step-level (resolve7 vs modes.resolve on identical inputs) + career-level (escapes, per-run, NB trace vs play_career_mode)."""
    nsteps = 0; ndiff = 0
    for j, (cid, t) in enumerate(cids_types):
        seed = D2.career_seed(cid)
        ml = mode_list(j)
        b1 = mkbrain(); b2 = mkbrain()
        bad = []

        def on_step(i, b=b2):
            nonlocal nsteps
            nsteps += 1
            ref_ = modes.resolve(M, i['st0'], i['nb0'], i['cs0'], i['move'], i['seed'], P, b, i['mode'], i['shown'])
            assert ref_[0] == i['st'], ('state', cid)
            assert ref_[1] == i['nb'], ('nb', cid)
            assert ref_[2] == i['cs'], ('cs', cid)
            cmp_ev(ref_[3], i['ev'])

        tr1, tr2 = [], []
        r1 = T.play_career_g2(cid, t, b1, ml, kind, D2, seed=seed, nruns=L.NRUNS, nbmode='mode', forget=dict(FADE),
                              provider=provider_f(), detail=True, trace=tr1, on_step=on_step)
        r2 = B.play_career_mode(cid, t, b2, ml, kind, D2, seed=seed, nruns=L.NRUNS, nbmode='mode', forget=dict(FADE), detail=True, trace=tr2)
        assert r1 == r2, (label, cid, r1, r2)
        assert tr1 == tr2, (label, cid, 'trace')
        assert {m for m, _ in r1[3]} == {'easy', 'medium', 'hard'}
    return nsteps


def sec_identity():
    ids = [(f'{TYPES[j % len(TYPES)]}#{j * 5 + 2}', TYPES[j % len(TYPES)]) for j in range(33)]
    assert len(ids) >= 30
    n0 = run_identity(ids, 'casual', lambda: None, 'provider None')
    n1 = run_identity(ids, 'casual', lambda: T.forced(0, 3), 'forced act 0 conf 3')
    sp = [(f'habitual#{40 + j}', t) for j, t in enumerate(('strong', 'mode_feinter', 'strong', 'mode_feinter'))]
    run_identity(sp, 'casual', lambda: T.forced(0, 3), 'strong/mode_feinter')
    run_identity([(f'aware#{60 + j}', 'aware') for j in range(3)], 'scripter', lambda: T.forced(0, 3), 'scripter')
    for act, conf in ((11, 3), (13, 3), (15, 2), (3, 0), (7, 1)):     # invalid -> chase; conf below thr (thr is 1 or 2; conf 0 always inactive)
        if act <= 10 and conf >= 1:
            continue                                                # conf 1 may be >= thr at high alert: not an identity case
        run_identity(ids[:8], 'casual', lambda a=act, c=conf: T.forced(a, c), f'forced act {act} conf {conf}')
    # discrimination: a real target must change play on many careers
    ndiff = 0
    for j, (cid, t) in enumerate(ids[:20]):
        seed = D2.career_seed(cid); ml = mode_list(j)
        a = T.play_career_g2(cid, t, mkbrain(), ml, 'casual', D2, seed=seed, nruns=L.NRUNS, nbmode='mode', forget=dict(FADE), provider=T.forced(4, 3), detail=True)
        b = T.play_career_g2(cid, t, mkbrain(), ml, 'casual', D2, seed=seed, nruns=L.NRUNS, nbmode='mode', forget=dict(FADE), provider=None, detail=True)
        ndiff += a != b
    assert ndiff >= 5, f'a real target barely changes careers ({ndiff}/20): identity would be vacuous'
    print('   identity steps', n0, n1, 'target-changes', ndiff, '/20')
    ok('identity')


# ------------------------------------------------------------------ consistency with the existing planner
def sec_consistency():
    rnd = random.Random(11)
    n = 0
    for s in states(10, 4):
        st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
        view = hive6.briefing(M, st, nb, cs, P, brain)
        # plan_rolled with the words of a real seed == modes.plan_mode
        for _ in range(3):
            seed = rnd.getrandbits(256)
            words = {g: modes.hide_roll(seed, g) for g in GUARDS}
            a = modes.plan_mode(M, st, view, P, mode, shown, seed)
            b = T.plan_rolled(M, st, view, P, mode, shown, words, None)
            assert a['plan'] == b['plan'] and a['top_final'] == b['top_final'] and a['T_final'] == b['T_final'], (mode, shown)
            assert a['p1'] == b['p1']
            n += 1
        # exact catch probability with no target == bots_modes.catch_prob
        for mv in [m for m in range(4) if (view['mask'] >> m) & 1][:2]:
            assert T.catch_prob7(M, st, view, P, mode, shown, mv, None) == B.catch_prob(M, st, view, P, mode, shown, mv)
        assert sum(w for w, _ in T.outcomes(M, st, view, P, mode, shown, None)) == 1
    assert n > 100
    ok('consistency')


# ------------------------------------------------------------------ planner oracle
def oracle_g2(st, view, mode_easy_view, k, c):
    """Expected G2 planned room under the v5-G2 EASY plan for action (k, c), or None if G2 gets no entry; independent of g2_target."""
    if st['stun'][G2]:
        return None
    pm = PhaseMap(M, st['opening'], P)
    m0 = {e[0]: e for e in hive2.coordinate(pm, st, view)}
    active = 1 <= k <= 10 and c >= view['thr']
    if not active:
        return m0[G2][1]
    tgt = k - 1
    reserved = {m0[G1][1]} if G1 in m0 else set()
    if tgt in reserved:
        return m0[G2][1]
    p = st['pos'][G2]
    opts = [x for x in M.REACH[p] if x not in reserved]
    return p if not opts else min(opts, key=lambda x: (M.DIST[tgt][x], x))


def grid_states():
    """Exhaustive guard-position grid (1000 triples) on a fresh run, M0 view; plus every collected chip state."""
    out = []
    base = hive6.new_run(M)
    nb = hive6.new_nb()
    n = len(M.REACH)
    for p1 in range(n):
        for p2 in range(n):
            for p3 in range(n):
                out.append(dict(base, pos=(p1, p2, p3)))
    return out, nb


def sec_planner():
    grid, nb = grid_states()
    cnt = 0; nb_changes = 0
    for st in grid:
        view = hive6.briefing(M, st, nb, None, P, hive6.M0)
        pm = PhaseMap(M, st['opening'], P)
        m0plan = hive3.guard_plan(M, st, view, P)
        for k in range(16):
            for c in (3, 0):
                g2t = T.target_of(M, st, view, (k, c))
                o = T.plan_rolled(M, st, view, P, 'easy', None, {}, g2t, c)
                g2e = [e for e in o['plan'] if e[0] == G2]
                exp = oracle_g2(st, view, view, k, c)
                assert len(g2e) == 1 and g2e[0][1] == exp, (st['pos'], k, c, g2e, exp)
                if not (1 <= k <= 10 and c >= view['thr']):
                    assert o['plan'] == m0plan, ('inactive action must be the M0 plan', st['pos'], k, c)
                else:
                    nb_changes += o['plan'] != m0plan
                # reservation property: a guard with a free option never lands on a reserved room
                taken = []
                for e in o['plan']:
                    if e[0] in GUARDS:
                        free = [x for x in M.REACH[st['pos'][e[0]]] if x not in taken]
                        if free:
                            assert e[1] not in taken, ('reservation broken', st['pos'], k, c, o['plan'])
                        taken.append(e[1])
                cnt += 1
    assert nb_changes > 1000, nb_changes
    # stunned G2 is never planned, for any action
    st = dict(hive6.new_run(M), stun=(False, True, False))
    view = hive6.briefing(M, st, nb, None, P, hive6.M0)
    for k in range(16):
        g2t = T.target_of(M, st, view, (k, 3))
        assert g2t is None
        assert all(e[0] != G2 for e in T.plan_rolled(M, st, view, P, 'easy', None, {}, g2t, 3)['plan'])
    # chip states: oracle holds too
    for s in states(10, 7):
        st, nbs, cs = s['st'], s['nb'], s['cs']
        view = hive6.briefing(M, st, nbs, cs, P, s['brain'])
        for k in range(16):
            for c in (3, 1, 0):
                g2t = T.target_of(M, st, view, (k, c))
                o = T.plan_rolled(M, st, view, P, 'easy', None, {}, g2t, c)
                g2e = [e for e in o['plan'] if e[0] == G2]
                exp = oracle_g2(st, view, view, k, c)
                assert (g2e[0][1] if g2e else None) == exp, (k, c)
    print('   planner grid cases', cnt, 'target changes the plan in', nb_changes)
    ok('planner')


# ------------------------------------------------------------------ hide-word rule
def sec_hidden():
    n_checked = 0; shown_checked = 0; miss_eq = [0]
    for s in states(14, 3):
        st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
        if mode == 'easy':
            continue
        view = hive6.briefing(M, st, nb, cs, P, brain)
        for k in (3, 5, 8):
            for c in (2, 3):
                g2t = T.target_of(M, st, view, (k, c))
                if g2t is None:
                    continue
                hidden = G2 in B.hidden_guards(mode, shown)
                w0 = {g: 0 for g in GUARDS}
                follow = T.plan_rolled(M, st, view, P, mode, shown, w0, g2t, c)
                if not follow['follows']:                           # target already reserved (A10 fallback): no target branch to test
                    continue
                if not hidden:                                     # shown G2: fixed, no roll, always its pre-roll planned room
                    for r in (0, P_TOP[c] - 1, P_TOP[c], 65535):
                        o = T.plan_rolled(M, st, view, P, mode, shown, {**w0, G2: r}, g2t, c)
                        assert o['follows'] and o['plan'] == follow['plan']
                    shown_checked += 1
                    continue
                for r, want in ((0, True), (P_TOP[c] - 1, True), (P_TOP[c], False), (P_TOP[c] + 1, False), (65535, False)):
                    o = T.plan_rolled(M, st, view, P, mode, shown, {**w0, G2: r}, g2t, c)
                    assert o['follows'] == want, (r, c, want)
                    if want:
                        assert o['plan'] == follow['plan']
                    else:
                        # miss -> G2 plays its M0 plan (incl. its own M0 roll with the same word): the no-target plan under the same words
                        m0 = T.plan_rolled(M, st, view, P, mode, shown, {**w0, G2: r}, None, 3)
                        # (a shown guard is fixed at its PRE-ROLL room, which already assumed the target: compare only when that room is unchanged)
                        if shown is None or o['p1'] == m0['p1']:
                            assert o['plan'] == m0['plan'], ('miss must equal the M0 plan', mode, shown, r)
                            miss_eq[0] += 1
                n_checked += 1
    assert n_checked >= 20 and shown_checked >= 3 and miss_eq[0] >= 40, (n_checked, shown_checked, miss_eq)
    # the seed-derived path (resolve7) reads the same word: plan in ev == plan_rolled with that seed's words
    rnd = random.Random(5); nm = 0
    for s in states(14, 3):
        st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
        view = hive6.briefing(M, st, nb, cs, P, brain)
        sd = rnd.getrandbits(256)
        g2t = T.target_of(M, st, view, (6, 3))
        if g2t is None:
            continue
        ev = T.resolve7(M, st, nb, cs, s['move'], sd, P, brain, mode, shown, (6, 3))[3]
        words = {g: modes.hide_roll(sd, g) for g in T.roll_guards(view, mode, shown, g2t)}
        assert ev['plan'] == T.plan_rolled(M, st, view, P, mode, shown, words, g2t, 3)['plan']
        assert ev['g2']['target'] == g2t
        nm += 1
    assert nm > 20
    print('   hidden cases', n_checked, 'shown', shown_checked)
    ok('hidden')


# ------------------------------------------------------------------ stun
def sec_stun():
    rnd = random.Random(21)
    n_follow_stun = n_miss = n_miss_stun_m0 = n_total = 0
    for s in states(12, 2):
        st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
        view = hive6.briefing(M, st, nb, cs, P, brain)
        legal = [m for m in range(4) if (view['mask'] >> m) & 1]
        for k in range(1, 11):
            g2 = (k, 3)
            g2t = T.target_of(M, st, view, g2)
            if g2t is None:
                continue
            for _ in range(12):
                mv = rnd.choice(legal); sd = rnd.getrandbits(256)
                ev = T.resolve7(M, st, nb, cs, mv, sd, P, brain, mode, shown, g2)[3]
                fol = ev['g2']['follows']
                conf = [bool(x) for x in view['confident']]; Tt = list(ev['T_final'])
                if fol:
                    conf[G2] = True; Tt[G2] = g2t
                exp = tuple(bool(P['stun'] and conf[g] and g in ev['pos'] and not ev['pos'][g][1] and ev['pos'][g][0] == Tt[g]
                                 and not ev['caught'] and ev['dest'] != Tt[g]) for g in GUARDS)
                assert ev['stunned'] == exp, (mode, fol, ev['stunned'], exp)
                n_total += 1
                if fol and exp[G2]:
                    n_follow_stun += 1
                if not fol:
                    n_miss += 1
                    n_miss_stun_m0 += exp[G2]
    assert n_follow_stun >= 5, f'target-based stun never exercised ({n_follow_stun})'
    assert n_miss >= 20, n_miss
    print('   stun cases', n_total, 'follow-stuns', n_follow_stun, 'miss', n_miss, 'miss-stuns (M0 rule)', n_miss_stun_m0)
    ok('stun')


# ------------------------------------------------------------------ A10 stun (prereg v3)
def baseline_stun(view, ev, g):
    return bool(P['stun'] and view['confident'][g] and g in ev['pos'] and not ev['pos'][g][1] and ev['pos'][g][0] == ev['T_final'][g]
                and not ev['caught'] and ev['dest'] != ev['T_final'][g])


def sec_stun10():
    """A10: far target (transit) -> no stun; target reached, no catch -> stun; random placement -> no stun; fallback -> baseline stun exactly."""
    rnd = random.Random(31)
    far = far_nr = reach_stun = rand_on_target = fb = fb_reserved = 0
    grid, nbz = grid_states()
    pool = [(st, nbz, None, hive6.M0, 'easy', None) for st in rnd.sample(grid, 250)] + \
           [(s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']) for s in states(12, 3)]
    for st, nb, cs, brain, mode, shown in pool:
        view = hive6.briefing(M, st, nb, cs, P, brain)
        legal = [m for m in range(4) if (view['mask'] >> m) & 1]
        p2 = st['pos'][G2]
        for k in range(1, 11):
            g2 = (k, 3); g2t = T.target_of(M, st, view, g2)
            if g2t is None:
                continue
            for _ in range(10):
                mv = rnd.choice(legal); sd = rnd.getrandbits(256)
                ev = T.resolve7(M, st, nb, cs, mv, sd, P, brain, mode, shown, g2)[3]
                if G2 not in ev['pos']:
                    continue
                room, rand = ev['pos'][G2]
                fol = ev['g2']['follows']
                e1_ = [e for e in ev['plan'] if e[0] == G1]
                if fol and shown != G2:                     # (a shown G2 is fixed at its pre-roll room; G1 may legitimately roll onto the target after it)
                    assert not (e1_ and e1_[0][1] == g2t), 'target already reserved by G1: G2 must have fallen back (baseline stun)'
                if fol:
                    # transit: target not reachable in one step -> G2 is never on it by plan -> never stunned
                    if g2t not in M.REACH[p2] and not rand:
                        far_nr += 1
                        assert not ev['stunned'][G2], ('transit turn stunned', g2t, p2)
                    if g2t not in M.REACH[p2]:
                        far += 1
                        assert not (ev['stunned'][G2] and room != g2t)
                    # reached, not random, no catch, prisoner elsewhere -> stunned
                    if room == g2t and not rand and not ev['caught'] and ev['dest'] != g2t:
                        assert ev['stunned'][G2], ('arrival must stun', g2t)
                        reach_stun += 1
                    # random placement on the target room never stuns
                    if room == g2t and rand:
                        assert not ev['stunned'][G2], 'random placement stunned'
                        rand_on_target += 1
                else:
                    # fallback (hide-word miss or target already reserved): baseline predicate with the M0 view, exactly
                    assert ev['stunned'][G2] == baseline_stun(view, ev, G2), ('fallback must be baseline stun', mode)
                    fb += 1
                    e1 = [e for e in ev['plan'] if e[0] == G1]
                    if e1 and e1[0][1] == g2t:
                        fb_reserved += 1
    assert far_nr >= 100 and reach_stun >= 20 and rand_on_target >= 5 and fb >= 50 and fb_reserved >= 5, (far_nr, reach_stun, rand_on_target, fb, fb_reserved)
    print('   A10 cases: transit', far_nr, 'arrival-stuns', reach_stun, 'random-on-target', rand_on_target, 'fallback', fb, 'reserved-fallback', fb_reserved)
    ok('stun10')


# ------------------------------------------------------------------ (f) borrowing
def sec_borrow():
    """G1/G3 inputs are the M0 view: the new target is never borrowed; G2's M0 forecast stays borrowable."""
    n_discr = 0; n_m0_borrow = 0; n = 0
    pool = states(12, 2)
    for s in pool:
        st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
        view = hive6.briefing(M, st, nb, cs, P, brain)
        pm = PhaseMap(M, st['opening'], P)
        Tm, cm = view['T'], view['confident']
        for k in range(1, 11):
            g2t = T.target_of(M, st, view, (k, 3))
            if g2t is None:
                continue
            out = T.coordinate7(pm, st, Tm, cm, g2t)
            ent = {e[0]: e for e in out}
            for g in (G1, G3):
                if g not in ent:
                    continue
                _, nxt, tgt, src = ent[g]
                n += 1
                if src is None:
                    assert tgt == hive2.default_target(pm, st, g)
                else:
                    assert tgt == Tm[src], ('borrow/own target must be the M0 forecast of the sender', g, src, tgt, Tm[src])
                    if src == G2:
                        n_m0_borrow += 1
                        assert cm[G2], 'only a confident M0 G2 forecast can be borrowed'
                # the new target never leaks: if it differs from the M0 forecast, no G1/G3 target equals it via G2
                if g2t != Tm[G2]:
                    assert src != G2 or tgt == Tm[G2]
                    n_discr += (g2t in pm.REACH[st['pos'][g]]) and not cm[G2]
            # G1 plans first: it is independent of any G2 action
            assert ent.get(G1, (0, 0))[1:] == {e[0]: e for e in T.coordinate7(pm, st, Tm, cm, None)}.get(G1, (0, 0))[1:] if G1 in ent else True
    assert n_discr >= 15, f'borrow test not discriminating ({n_discr}): need states where the target is in REACH of G1/G3 and M0 G2 is silent'
    assert n_m0_borrow >= 3, n_m0_borrow
    print('   borrow checks', n, 'discriminating', n_discr, 'm0-borrows', n_m0_borrow)
    ok('borrow')


# ------------------------------------------------------------------ (b) estimator
def mc_two_turn(snap, g2, N, rnd):
    """Plain Monte Carlo of P(>= 1 catch in turns 1-2) with turn-1 action g2 and M0 G2 on turn 2, through resolve7 and real seeds only."""
    Mm, Pp = snap['M'], snap['P']
    rb = L.replay_brain(snap['brain'])
    st = snap['st']; nb, cs = snap['nb'], snap['cs']
    state = snap['rng'].getstate()
    hits = 0
    for _ in range(N):
        p = copy.deepcopy(snap['p']); mem = copy.deepcopy(snap['mem']); pmem = copy.deepcopy(snap['pmem'])
        r = random.Random(); r.setstate(state)
        lk = T.look7(snap['kind'], Mm, st, nb, cs, Pp, rb, snap['mode'], snap['shown'], g2)
        mv = snap['pol'].act(p, st, lk, nb, mem, pmem, r)
        s1 = rnd.getrandbits(256)
        st1, nb1, cs1, ev = T.resolve7(Mm, st, nb, cs, mv, s1, Pp, rb, snap['mode'], snap['shown'], g2)
        if ev['caught']:
            hits += 1; continue
        if st1['status'] != ref.ACTIVE:
            continue
        mem['k'] += 1
        sh2 = modes.shown_guard(st1, snap['mode'], snap['player'], snap['run'], s1)
        lk2 = T.look7(snap['kind'], Mm, st1, nb1, cs1, Pp, rb, snap['mode'], sh2, T.NO_TARGET)
        mv2 = snap['pol'].act(p, st1, lk2, nb1, mem, pmem, r)
        s2 = rnd.getrandbits(256)
        _, _, _, ev2 = T.resolve7(Mm, st1, nb1, cs1, mv2, s2, Pp, rb, snap['mode'], sh2, T.NO_TARGET)
        hits += ev2['caught']
    return hits / N


def capture(ncareers, every, offset, want_modes=None, ctypes=None):
    """Snapshots with player state copied (for label_row / mc), from FULL-G1/G3 careers."""
    out = []
    for j in range(ncareers):
        t = (ctypes or TYPES)[(j + offset) % len(ctypes or TYPES)]
        cid = f'{t}#{(j + offset) * 3 + 1}'
        seed = D2.career_seed(cid)
        brain = mkbrain(); ctr = [0]

        def on_row(s, t=t):
            ctr[0] += 1
            if (ctr[0] - 1) % every or (want_modes and s['mode'] not in want_modes):
                return
            sn = dict(s)
            for k in ('p', 'mem', 'pmem'):
                sn[k] = copy.deepcopy(s[k])
            r = random.Random(); r.setstate(s['rng'].getstate()); sn['rng'] = r
            sn['ctype'] = t
            out.append(sn)
        T.play_career_g2(cid, t, brain, mode_list(j), 'casual', D2, seed=seed, nruns=L.NRUNS, nbmode='mode', forget=dict(FADE), on_row=on_row)
    return out


_CAP = {}


def caps(key, *a, **k):
    if key not in _CAP:
        _CAP[key] = capture(*a, **k)
    return _CAP[key]


def sec_estimator():
    # (b1) turn-1 term: exact probability vs frequency of the real resolve over random seeds
    rnd = random.Random(99)
    N = 3000
    ncase = nmid = nroll = 0
    for s in states(12, 3):
        st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
        view = hive6.briefing(M, st, nb, cs, P, brain)
        legal = [m for m in range(4) if (view['mask'] >> m) & 1]
        for k, c in ((0, 3), (rnd.randint(1, 10), 3), (rnd.randint(1, 10), 2)):
            g2 = (k, c); g2t = T.target_of(M, st, view, g2)
            if rnd.random() < 0.5 and k and g2t is None:
                continue
            mv = rnd.choice(legal)
            ex = T.catch_prob7(M, st, view, P, mode, shown, mv, g2t, c)
            hits = sum(T.resolve7(M, st, nb, cs, mv, rnd.getrandbits(256), P, brain, mode, shown, g2)[3]['caught'] for _ in range(N))
            f = hits / N; pf = float(ex)
            sig = math.sqrt(max(pf * (1 - pf), 0) / N)
            assert abs(f - pf) <= 4.5 * sig + (0 if sig else 1e-12), (mode, shown, g2, mv, f, pf)
            ncase += 1; nmid += 0.03 < pf < 0.97; nroll += bool(T.roll_guards(view, mode, shown, g2t))
            if ncase >= 70:
                break
        if ncase >= 70:
            break
    assert nmid >= 25 and nroll >= 20, (ncase, nmid, nroll)
    print('   turn-1 exact vs MC: cases', ncase, 'non-trivial', nmid, 'with hide rolls', nroll)
    # (b2) two-turn estimator is unbiased vs a plain Monte Carlo (cases where the 2nd term matters)
    cand = caps('est', 24, 6, 0, ctypes=('aware', 'noisy_habit', 'habitual', 'safe', 'rusher', 'random'))
    scored = []
    for sn in cand:
        r = L.label_row(sn, K=8)
        p1, e0 = float(r['P1'][0]), float(r['E'][0])
        if 0.15 <= p1 <= 0.7 and e0 - p1 > 0.05:                  # exact turn-1 term in range AND a visible second term
            scored.append((abs(p1 - 0.4), p1, e0, sn))
    scored.sort(key=lambda x: x[0])
    picked = []; seen = set()
    for _, p1, e0, sn in scored:                                  # prefer distinct modes
        if sn['mode'] not in seen:
            picked.append(sn); seen.add(sn['mode'])
    picked += [x[3] for x in scored if x[3] not in picked]
    picked = picked[:3]
    print('   picked cases P1/E0/mode:', [(round(p1, 3), round(e0, 3), sn['mode']) for _, p1, e0, sn in scored[:3]])
    assert len(picked) == 3, len(picked)
    for sn in picked:
        for act in (0, 4):
            g2 = (act, 3)
            reps = []
            for rr in range(100):
                seeds = L.sample_seeds(f'est{rr}', rr, 0, 8)
                reps.append(float(L.label_row(sn, K=8, seeds=seeds, acts=(0, act))['E'][act]))
            mu = sum(reps) / len(reps); sd = math.sqrt(sum((x - mu) ** 2 for x in reps) / (len(reps) - 1)); se = sd / math.sqrt(len(reps))
            mcN = 5000
            ref_ = mc_two_turn(sn, g2, mcN, random.Random(1000 + act)); se_mc = math.sqrt(max(ref_ * (1 - ref_), 1e-9) / mcN)
            tol = 4.5 * math.sqrt(se * se + se_mc * se_mc)
            assert abs(mu - ref_) <= tol, (sn['mode'], act, mu, ref_, tol)
            # exact turn-1 term inside the estimator: P1 reported by label_row is the exact catch probability (not sampled)
            r0 = L.label_row(sn, K=8, seeds=L.sample_seeds('x', 0, 0, 8), acts=(0, act))
            r1 = L.label_row(sn, K=8, seeds=L.sample_seeds('y', 0, 0, 8), acts=(0, act))
            assert r0['P1'][act] == r1['P1'][act], 'turn-1 term must not depend on the sample seeds'
            naive = float(r0['P1'][act])        # P(c1) alone: the 2nd term must be visible vs the estimate
            assert mu >= naive - tol, 'E >= P(c1) up to noise'
            print(f'   two-turn est mode={sn["mode"]:6s} act={act} est={mu:.4f} (se {se:.4f}) mc={ref_:.4f} (se {se_mc:.4f}) P1={naive:.4f}')
    # (b3) K=1 with a fixed seed: E = P(c1) + 1(no c1) P(c2|s1), rebuilt by hand
    sn = picked[0]; sd = L.sample_seeds('k1', 1, 1, 1)
    r = L.label_row(sn, K=1, seeds=sd, acts=(0,))
    rb = L.replay_brain(sn['brain'])
    st = copy.deepcopy(sn['st']); view = hive6.briefing(M, st, sn['nb'], sn['cs'], P, rb)
    p, mem, pmem = copy.deepcopy(sn['p']), copy.deepcopy(sn['mem']), copy.deepcopy(sn['pmem'])
    rg = random.Random(); rg.setstate(sn['rng'].getstate())
    lk = T.look7(sn['kind'], M, st, sn['nb'], sn['cs'], P, rb, sn['mode'], sn['shown'], T.NO_TARGET)
    mv = D2.act(p, st, lk, sn['nb'], mem, pmem, rg)
    p1 = B.catch_prob(M, st, view, P, sn['mode'], sn['shown'], mv)
    s1, nb1, cs1, ev = T.resolve7(M, st, sn['nb'], sn['cs'], mv, sd[0], P, rb, sn['mode'], sn['shown'], T.NO_TARGET)
    e = p1
    if not ev['caught'] and s1['status'] == ref.ACTIVE:
        mem['k'] += 1
        sh2 = modes.shown_guard(s1, sn['mode'], sn['player'], sn['run'], sd[0])
        lk2 = B.look('casual', M, s1, nb1, cs1, P, rb, sn['mode'], sh2)
        mv2 = D2.act(p, s1, lk2, nb1, mem, pmem, rg)
        v2 = hive6.briefing(M, s1, nb1, cs1, P, rb)
        e += B.catch_prob(M, s1, v2, P, sn['mode'], sh2, mv2)
    assert r['E'][0] == e, (r['E'][0], e)
    ok('estimator')


# ------------------------------------------------------------------ (c) isolation, pairing
def snap_state(s):
    b = s['brain']
    return dict(st=copy.deepcopy(s['st']), nb=copy.deepcopy(s['nb']), cs=copy.deepcopy(s['cs']), p=copy.deepcopy(s['p']),
                mem=copy.deepcopy(s['mem']), pmem=copy.deepcopy(s['pmem']), rng=s['rng'].getstate(), grng=s['grng'].getstate(),
                last_bits=copy.deepcopy(b.last_bits), last_out=copy.deepcopy(b.last_out))


def sec_isolation():
    n = [0]; mixed = [0]
    dd = {}
    for j, t in enumerate(('table', 'mixture', 'aware', 'noisy_habit', 'mixture', 'table', 'safe')):
        cid = f'{t}#{j * 7 + 4}'
        seed = D2.career_seed(cid); brain = mkbrain(); ctr = [0]

        def on_row(s, t=t):
            ctr[0] += 1
            if ctr[0] % 9 != 1:
                return
            hive6.briefing(M, s['st'], s['nb'], s['cs'], P, brain)       # populate the live brain's cache
            key0 = brain._key; val0 = brain._val
            before = snap_state(s)
            s = dict(s, ctype=t)
            r1 = L.label_row(s, K=4)
            after = snap_state(s)
            for k in before:
                assert before[k] == after[k], ('live state changed', k, t)
            assert brain._key is key0 and brain._val is val0, 'live brain cache replaced'
            assert all(a is b for a, b in zip(brain._key, key0))
            r2 = L.label_row(s, K=4)
            assert r1['E'] == r2['E'] and r1['label'] == r2['label'], 'same snapshot twice must be identical'
            n[0] += 1
            mixed[0] += bool(before['p'].get('table')) or bool(before['pmem'])
        T.play_career_g2(cid, t, brain, mode_list(j), 'casual', D2, seed=seed, nruns=L.NRUNS, nbmode='mode', forget=dict(FADE), on_row=on_row)
    assert n[0] >= 40 and mixed[0] >= 5, (n[0], mixed[0])
    print('   isolation snapshots', n[0], 'with mutable player state', mixed[0])
    ok('isolation')


def sec_dedupe():
    nd = 0; ng = 0
    for sn in caps('dd', 8, 7, 3):
        a = L.label_row(sn, K=4)
        b = L.label_row(sn, K=4, dedupe=False)
        assert a['E'] == b['E'], 'deduped candidates must equal per-candidate evaluation (paired streams)'
        assert a['label'] == b['label']
        assert b['n_unique'] == len(L.ACTS)
        nd += a['n_unique'] < len(L.ACTS); ng += 1
    assert nd >= ng // 2 and ng >= 20, (nd, ng)
    print('   dedupe rows', ng, 'collapsing', nd)
    ok('dedupe')


# ------------------------------------------------------------------ (d) tie-break / non-positive
def sec_tiebreak():
    F = Fraction
    assert L.choose_label({a: F(0) for a in range(1, 11)}) == 0, 'all-zero gains -> 0'
    assert L.choose_label({a: F(-1, 3) for a in range(1, 11)}) == 0
    assert L.choose_label({1: F(-1), 2: F(0), 3: F(1, 7), 4: F(1, 7), 9: F(1, 7)}) == 3, 'tie -> lowest id'
    assert L.choose_label({1: F(1, 9), 2: F(1, 8), 7: F(1, 8), 10: F(1, 3)}) == 10
    assert L.choose_label({a: F(a % 3, 5) for a in range(1, 11)}) == 2
    assert L.choose_label({10: F(1, 2), 5: F(1, 2)}) == 5
    nties = nneg = nlab = 0
    for sn in caps('tb', 16, 3, 1):
        r = L.label_row(sn, K=8)
        g = {a: r['gain'][a] for a in range(1, 11)}
        mx = max(g.values())
        if mx <= 0:
            assert r['label'] == 0; nneg += 1
        else:
            win = min(a for a in g if g[a] == mx)
            assert r['label'] == win, (r['label'], win, g)
            nlab += 1
            nties += sum(1 for a in g if g[a] == mx) > 1
        assert r['gain'][0] == 0
    assert nties >= 5 and nneg >= 5 and nlab >= 5, (nties, nneg, nlab)
    print('   tiebreak rows: positive', nlab, 'with ties', nties, 'non-positive', nneg)
    ok('tiebreak')


# ------------------------------------------------------------------ (e) inputs
def sec_inputs():
    full = BP.ChipsP4(chips())                      # all three chips live: the G2 chip sees its own 219 bits
    assert full.chips[1]['n_in'] == 219
    nrow = 0; nleak_diff = 0
    for j, t in enumerate(('aware', 'noisy_habit', 'mixture', 'safe', 'habitual', 'rusher')):
        cid = f'{t}#{j * 5 + 9}'
        seed = D2.career_seed(cid); brain = BP.ChipsP4(chips(), off={1}); ctr = [0]
        pending = {}

        def on_row(s, t=t):
            ctr[0] += 1
            if ctr[0] % 4:
                pending.clear(); return
            st, nb, cs = s['st'], s['nb'], s['cs']
            bits0 = L.chip_inputs(brain, M, st, nb, cs, P)
            # the bits the real G2 chip would be fed in this very state (live path)
            base = hive3.briefing(M, st, nb, P)
            live = full.live_bits(M, st, nb, cs, base, P, G2)
            assert len(bits0) == 219 and list(bits0) == list(live)
            s2 = dict(s, ctype=t)
            L.label_row(s2, K=3)                                    # replays happen
            bits1 = L.chip_inputs(brain, M, st, nb, cs, P)
            assert list(bits0) == list(bits1), 'inputs changed after replay'
            pending.update(bits=list(bits0), st=st, nb=nb, cs=cs, mode=s['mode'], shown=s['shown'], run=s['run'])

        def on_step(i):
            nonlocal nrow, nleak_diff
            if not pending:
                return
            # what a leak would look like: the base view with this turn's hide rolls applied (hidden confident guards)
            st, nb, cs = pending['st'], pending['nb'], pending['cs']
            base = hive3.briefing(M, st, nb, P)
            hid = B.hidden_guards(pending['mode'], pending['shown'])
            top = list(base['top']); Tv = list(base['T'])
            pm = PhaseMap(M, st['opening'], P)
            for g in sorted(hid):
                if base['confident'][g] and modes.hide_roll(i['seed'], g) >= P_TOP[base['conf'][g]]:
                    top[g] = base['second'][g]; Tv[g] = pm.dest(st['room'], top[g])
            leaked = dict(base, top=tuple(top), T=tuple(Tv))
            lb = full.live_bits(M, st, nb, cs, leaked, P, G2)
            nrow += 1
            nleak_diff += list(lb) != pending['bits']
            pending.clear()
        T.play_career_g2(cid, t, brain, mode_list(j), 'casual', D2, seed=seed, nruns=L.NRUNS, nbmode='mode', forget=dict(FADE), on_row=on_row, on_step=on_step)
    assert nrow >= 60, nrow
    assert nleak_diff >= 3, f'inputs test cannot see a leak: only {nleak_diff} rows where a rolled view changes the bits'
    params = list(inspect.signature(L.chip_inputs).parameters)
    assert params == ['brain', 'M', 'st', 'nb', 'cs', 'P'], params          # no seed / roll / shown argument exists
    print('   input rows', nrow, 'rows where a rolled view WOULD change the bits', nleak_diff)
    ok('inputs')


SECTIONS = dict(identity=sec_identity, consistency=sec_consistency, planner=sec_planner, hidden=sec_hidden, stun=sec_stun, stun10=sec_stun10, borrow=sec_borrow,
                estimator=sec_estimator, isolation=sec_isolation, dedupe=sec_dedupe, tiebreak=sec_tiebreak, inputs=sec_inputs)

if __name__ == '__main__':
    want = sys.argv[1:] or list(SECTIONS)
    bad = 0
    for name in want:
        try:
            SECTIONS[name]()
        except Exception:
            bad += 1
            print('FAIL', name); traceback.print_exc()
    print('PASS' if not bad else f'FAILED {bad}')
    sys.exit(1 if bad else 0)
