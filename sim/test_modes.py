"""Tests for sim/modes.py (PRISON-GAME.md 16.10 v4, H1-H6 + D1).

Run: uv run --no-project --with numpy --with pycryptodome python3 -I sim/test_modes.py
Plain asserts with messages; each section prints "ok <name>"; last line PASS; exit 1 on failure.

Contract-only H6 items (not testable in the Python reference; NOT faked here):
  TODO step 6 (Solidity): (c) think() cache after commit
  TODO step 6 (Solidity): (d) session key change
  TODO step 6 (Solidity): (e) retry reuses seed/cache
  TODO step 6 (Solidity): (f) forfeit never beats reveal
  TODO step 3 (experiment): (h) selective_forfeiter experiment

Mutations observed RED (each applied to a scratch copy of modes.py, suite went RED at the named section):
  M-a  easy mode takes the rolled path                         -> sec_easy_plain / easy bit-identity
  M-b  roll reads the pre-commit value                         -> sec_roll / sec_a_two_seeds
  M-c  shown guard re-plans + is rollable                      -> sec_arrow_truth / sec_a_two_seeds
  M-d  stun reads the pre-roll T                               -> sec_h5 / sec_h5_construct
  M-e  odds use 1/len(opts) pick instead of pick % n           -> sec_odds
  M-1  medium fixed room not added to reserved                 -> sec_oracle (medium/hard oracle)
  M-2  hidden re-plan uses pre-roll view T, not T_final        -> sec_oracle
  M-3  hidden pass iterates SENDERS instead of ORDER           -> sec_oracle
  M-4  borrow from s uses T_final of a (rollable) shown s      -> sec_oracle
"""
import os, sys, random, math, copy, inspect, time, traceback
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import maps, data as D, ref, hive2, hive3, hive6, modes
from hive3 import G1, G2, G3, G1B, GUARDS, PhaseMap
from modes import P_TOP

M, P = maps.HOUSE, hive3.DEFAULT
T0 = time.time()


def ok(name):
    print('ok', name, '(%.1fs)' % (time.time() - T0), flush=True)


# ------------------------------------------------------------------ state pool
def build_pool(n_careers, brain=hive6.M0):
    """Pre-commit states from bot careers (modes.resolve easy only to advance).  Entry: dict."""
    pool = []
    for i in range(n_careers):
        rng = random.Random(i)
        p = D.new_params(D.TYPES[i % len(D.TYPES)], rng)
        nb = hive6.new_nb(); cs = brain.new_state()
        for run in range(4):
            grng = random.Random(i * 1000 + run)
            st = hive6.new_run(M); mem = {'k': 0}; pmem = {}
            while st['status'] == ref.ACTIVE:
                v = hive6.briefing(M, st, nb, cs, P, brain)
                lk = (v, v['confident'], v['top'], hive3.guard_plan(M, st, v, P))
                mv = D.act(p, st, lk, nb, mem, pmem, rng)
                pool.append(dict(st=st, nb=nb, cs=cs, brain=brain, view=v, move=mv, nat=True))
                st, nb, cs, ev = modes.resolve(M, st, nb, cs, mv, grng.getrandbits(256), P, brain, 'easy', None)
                if ev['caught']:
                    mem = {'k': 0}
                else:
                    mem['k'] += 1
    return pool


def synth(pool, n, seed):
    """Hand-built variants of natural states: random guard rooms, random stun pattern, random lockdown.
    (Used to reach corner cases that a bot career rarely produces.)"""
    rng = random.Random(seed); out = []
    for _ in range(n):
        e = rng.choice(pool)
        st = dict(e['st'])
        st['pos'] = tuple(rng.randrange(10) for _ in GUARDS)
        st['stun'] = tuple(rng.random() < 0.3 for _ in GUARDS)
        st['alert'] = rng.choice((0, 1, 2, 3, 3))
        v = hive6.briefing(M, st, e['nb'], e['cs'], P, e['brain'])
        out.append(dict(st=st, nb=e['nb'], cs=e['cs'], brain=e['brain'], view=v, move=e['move'], nat=False))
    return out


def synth_blocked(pool, n, seed):
    """HAND-CONSTRUCTED states where a guard's whole REACH is already reserved when it is planned
    ("all REACH rooms reserved"): rare naturally (bot careers give ~3), so guard rooms are re-drawn by
    rejection search until blocked_guards() fires for the shown-guard pass or the hidden pass."""
    rng = random.Random(seed); out = []; tries = 0
    while len(out) < n and tries < 400000:
        tries += 1
        e = rng.choice(pool)
        st = dict(e['st'], stun=(False, False, False), alert=rng.choice((0, 3)))
        st['pos'] = tuple(rng.randrange(10) for _ in GUARDS)
        v = hive6.briefing(M, st, e['nb'], e['cs'], P, e['brain'])
        pm = PhaseMap(M, st['opening'], P)
        s = rng.choice(GUARDS)
        p1 = modes.coordinate(pm, st, v['T'], v['confident'], None)
        e1 = next(x for x in p1 if x[0] == s)
        coord = modes.coordinate(pm, st, v['T'], v['confident'], {s: e1[1]})
        if blocked_guards(pm, st, coord, {s: e1[1]}) or s in blocked_guards(pm, st, p1, {}):
            out.append(dict(st=st, nb=e['nb'], cs=e['cs'], brain=e['brain'], view=v, move=e['move'], nat=False))
    assert len(out) == n, ('could not construct blocked states', len(out), tries)
    return out


def seeds_for(rs, n):
    return [rs.getrandbits(256) for _ in range(n)]


def eligible(st):
    return [g for g in GUARDS if not st['stun'][g]]


def pbrief(e, mode, shown):
    return modes.public_briefing(M, e['st'], e['nb'], e['cs'], P, e['brain'], mode, shown)


def blocked_guards(pm, st, coord, fixed):
    """Guards (not fixed) whose whole REACH was reserved when they were planned."""
    res = set(fixed.values()); out = []
    for g, nxt, _, _ in coord:
        if g in fixed:
            continue
        if all(r in res for r in pm.REACH[st['pos'][g]]):
            out.append(g)
        res.add(nxt)
    return out


def plan_rooms(plan):
    return {g: r for g, r, _, _ in plan}


RS = random.Random(20261120)
POOL = build_pool(250)
SYN = synth(POOL, 3000, 7)
BLK = synth_blocked(POOL, 300, 11)
ALL = POOL + SYN
print('pool', len(POOL), 'natural +', len(SYN), 'synthetic; build %.1fs' % (time.time() - T0), flush=True)
assert len(POOL) > 4000, len(POOL)


# ------------------------------------------------------------------ (g) shown_guard uniform
def sec_shown_uniform():
    rng = random.Random(100)   # pinned stream; 4-sd cells (chance fail ~6e-5 each)
    pats = {3: [(False, False, False)],
            2: [(True, False, False), (False, True, False), (False, False, True)],
            1: [(True, True, False), (True, False, True), (False, True, True)]}
    N = 3000
    for size, plist in pats.items():
        for stun in plist:
            st = dict(stun=stun, turn=0)
            elig = [g for g in GUARDS if not stun[g]]
            assert len(elig) == size
            for label, turn in (('t0', 0), ('t>0', 3)):
                st = dict(stun=stun, turn=turn)
                cnt = {g: 0 for g in GUARDS}
                for _ in range(N):
                    if turn == 0:
                        s = modes.shown_guard(st, 'medium', rng.getrandbits(160), rng.getrandbits(64), None)
                    else:
                        s = modes.shown_guard(st, 'medium', 0xa1, 7, rng.getrandbits(256))
                    assert s is not None and s in GUARDS
                    assert not stun[s], f'shown a stunned guard {s} stun={stun} {label}'
                    cnt[s] += 1
                p = 1 / size; sd = math.sqrt(N * p * (1 - p))
                for g in GUARDS:
                    if g in elig:
                        assert abs(cnt[g] - N * p) <= 4 * sd, f'not uniform size={size} stun={stun} {label} {cnt}'
                    else:
                        assert cnt[g] == 0, (stun, label, cnt)
    for turn in (0, 4):
        st = dict(stun=(True, True, True), turn=turn)
        assert modes.shown_guard(st, 'medium', 1, 2, 3) is None, 'all stunned -> None'
    for mode in ('easy', 'hard'):
        for turn in (0, 2):
            assert modes.shown_guard(dict(stun=(False,) * 3, turn=turn), mode, 1, 2, 3) is None, mode
    ok('g shown_guard uniform / never stunned / all stunned None')


# ------------------------------------------------------------------ (b) nothing before reveal depends on the seed
def sec_no_seed_before_reveal():
    assert 'seed' not in inspect.signature(modes.public_briefing).parameters
    assert list(inspect.signature(modes.shown_guard).parameters) == ['st', 'mode', 'player', 'run_id', 'prev_seed']
    rng = random.Random(5)
    for e in rng.sample(POOL, 400):
        st = e['st']
        for turn_case in (0, 5):
            stt = dict(st, turn=turn_case)
            prev = rng.getrandbits(256)
            s = modes.shown_guard(stt, 'medium', 0xa1, 3, prev)
            if turn_case == 0:
                # turn 0: only (player, run_id) matter, never prev_seed
                assert s == modes.shown_guard(stt, 'medium', 0xa1, 3, rng.getrandbits(256)), 'turn0 reads prev_seed'
            else:
                # turn t>0: only prev_seed (= seed of turn t-1) matters, not player/run_id; seed[t] is not an input
                assert s == modes.shown_guard(stt, 'medium', rng.getrandbits(160), rng.getrandbits(64), prev), \
                    't>0 shown depends on player/run_id'
        # the full chain: shown for turn t is fixed before any seed[t] is chosen; changing seed[t] only changes
        # the NEXT turn's shown (through prev_seed), never this one
        sh = modes.shown_guard(st, 'medium', 0xa1, 3, 111)
        b0 = pbrief(e, 'medium', sh)
        for seed in seeds_for(rng, 3):
            modes.plan_mode(M, st, e['view'], P, 'medium', sh, seed)
            assert modes.shown_guard(st, 'medium', 0xa1, 3, 111) == sh
            assert pbrief(e, 'medium', sh) == b0, 'public briefing changed after a seed was used'
    ok('b nothing before reveal depends on seed[t]')


# ------------------------------------------------------------------ D1 odds
def brute_k_numpy(opts, planned):
    v = np.arange(65536)
    return int((np.array(opts)[v % len(opts)] == planned).sum())


def brute_num(q, opts, planned):
    rolls = np.arange(65536)
    nrand = int((rolls < q).sum())              # rolls that go random
    k = brute_k_numpy(opts, planned)            # picks (of 65536) that land in `planned`
    return (65536 - nrand) * 65536 + nrand * k


def sec_odds():
    rng = random.Random(31)
    cases = [(29491, (1, 2, 3, 4), 2), (0, (1, 2, 3), 1), (65535, (1, 2, 3), 2), (32768, (1, 2, 3), 9),
             (32768, (4, 4, 5), 4), (32768, (4, 4, 5), 5), (1000, (7,), 7), (1000, (7,), 6),
             (40000, (1, 2, 3, 4, 5), 5), (40000, (1, 2, 3, 4, 5), 1), (40000, (1, 2, 3, 4, 5), 0)]
    for _ in range(300):
        n = rng.randint(1, 7)
        opts = tuple(rng.randrange(6) for _ in range(n))      # duplicates allowed
        planned = rng.randrange(8)                            # may be NOT in opts
        cases.append((rng.choice((rng.randrange(65536), rng.randrange(65536), 0, 65535)), opts, planned))
    seen_out = seen_dup = seen_nondiv = 0
    for q, opts, planned in cases:
        num, den = modes.arrow_odds(q, opts, planned)
        assert den == 65536 ** 2
        assert num == brute_num(q, opts, planned), f'odds mismatch q={q} opts={opts} planned={planned}'
        seen_out += planned not in opts
        seen_dup += len(set(opts)) < len(opts) and planned in opts
        seen_nondiv += 65536 % len(opts) != 0 and planned in opts
    assert seen_out > 10 and seen_dup > 10 and seen_nondiv > 20, (seen_out, seen_dup, seen_nondiv)
    # tie the brute force to the real placement semantics: ref.place with explicit roll/pick fields
    for q, opts, planned in cases[:12]:
        plan = [(G1, planned, q, opts)]
        k = 0
        for pick in range(65536):
            seed = (pick << 16) | 0                      # roll = 0 (random iff q > 0)
            room, rand = ref.place(plan, seed)[G1]
            k += room == planned
        if q > 0:
            assert k == brute_k_numpy(opts, planned), 'ref.place disagrees with pick%n semantics'
        for roll in (65535,):
            if q <= 65535:
                assert ref.place(plan, roll)[G1] == (planned, False)
    # the 66.25% example: q = 29491 (45%), 4 options, planned in them: (1-q/65536) + q/65536 * 1/4
    num, den = modes.arrow_odds(29491, (1, 2, 3, 4), 2)
    assert num == (65536 - 29491) * 65536 + 29491 * 16384, num
    assert abs(num / den - 0.6625) < 1e-4, num / den
    ok('D1 arrow_odds == enumeration (dups, planned not in opts, n not | 65536) + 66.25% example')


# ------------------------------------------------------------------ arrow truth
def check_arrows(e, mode, shown, seeds, cats, label=''):
    st, view = e['st'], e['view']
    pb = pbrief(e, mode, shown)
    assert pb['mode'] == mode and pb['shown'] == shown
    arrows = pb['arrows']
    gs = [a[0] for a in arrows]
    if mode == 'medium':
        want = [] if shown is None else [shown] + ([G1B] if (shown == G1 and view['lockdown']) else [])
        assert sorted(gs) == sorted(want), f'medium arrows {gs} want {want}'
    elif mode == 'easy':
        assert set(gs) <= {G1, G2, G3, G1B}
    for seed in seeds:
        r = modes.plan_mode(M, st, view, P, mode, shown, seed)
        final = {g: (room, q, opts) for g, room, q, opts in r['plan']}
        for g, planned, num, den in arrows:
            assert g in final, f'arrow for {g} not in final plan {label}'
            assert planned == final[g][0], \
                f'{mode} arrow g{g} room {planned} != final plan {final[g][0]} shown={shown} seed={seed:#x} {label}'
            q, opts = final[g][1], final[g][2]
            assert (num, den) == modes.arrow_odds(q, opts, planned), f'arrow odds != final-plan odds g{g}'
            assert num == brute_num(q, opts, planned), f'arrow odds != brute force g{g}'
    return arrows


def sec_arrow_truth():
    rs = random.Random(404)
    cat = dict(stun_nb=0, lock=0, blocked_hidden=0, blocked_shown=0, borrow=0, arrows=0, states=0)
    nat = dict(cat)
    t_easy = 0
    sample = rs.sample(POOL, 2500) + SYN[:800] + BLK
    for idx, e in enumerate(sample):
        st, view = e['st'], e['view']
        seeds = seeds_for(rs, 4)
        # easy: every arrow equals the final plan entry
        arr = check_arrows(e, 'easy', None, seeds[:2], None, 'easy')
        t_easy += len(arr)
        # medium: for EVERY eligible guard as shown (shown_guard picks one of them), plus shown=None
        for s in eligible(st) + [None]:
            arr = check_arrows(e, 'medium', s, seeds, None, f'medium s={s}')
            if s is None:
                continue
            assert any(a[0] == s for a in arr)
            pm = PhaseMap(M, st['opening'], P)
            tags = set()
            if any(st['stun'][g] for g in GUARDS if g != s):
                tags.add('stun_nb')
            if s == G1 and view['lockdown']:
                tags.add('lock')
                assert any(a[0] == G1B for a in arr)
            for seed in seeds[:2]:
                r = modes.plan_mode(M, st, view, P, 'medium', s, seed)
                p1room = next(x for x in r['p1'] if x[0] == s)[1]
                coord = modes.coordinate(pm, st, r['T_final'], view['confident'], fixed={s: p1room})
                if blocked_guards(pm, st, coord, {s: p1room}):
                    tags.add('blocked_hidden')
                if s in blocked_guards(pm, st, modes.coordinate(pm, st, view['T'], view['confident'], None), {}):
                    tags.add('blocked_shown')
                if any(g != s and src == s for g, _, _, src in coord):
                    tags.add('borrow')
            cat['arrows'] += 1
            for t in tags:
                cat[t] += 1
                if e['nat']:
                    nat[t] += 1
        cat['states'] += 1
    print('   arrow-truth categories (all):', cat)
    print('   arrow-truth categories (natural states only):', nat)
    for k in ('stun_nb', 'lock', 'borrow'):
        assert nat[k] > 10, f'natural coverage of {k}: {nat[k]}'
    # "all REACH rooms reserved": rare in bot careers; the synthetic states (guard rooms re-drawn by hand,
    # see synth()) provide it if the natural pool does not.
    assert cat['blocked_hidden'] > 20 and cat['blocked_shown'] > 5, cat
    assert t_easy > 1000
    ok('arrow truth (easy all arrows; medium shown/G1b incl. stunned-nb, lockdown, blocked REACH, borrow)')


# ------------------------------------------------------------------ easy: no roll
def sec_easy_plain():
    rs = random.Random(8)
    for e in rs.sample(ALL, 1500):
        st, view = e['st'], e['view']
        for seed in seeds_for(rs, 2):
            r = modes.plan_mode(M, st, view, P, 'easy', None, seed)
            assert r['rolls'] == {}, 'easy rolled'
            assert r['top_final'] == view['top'] and r['T_final'] == view['T'], 'easy changed top/T'
            assert r['rolled_view'] == view
            assert r['plan'] == hive3.guard_plan(M, st, view, P), 'easy plan != hive3.guard_plan'
    ok('easy: plan == hive3.guard_plan, no rolls')


# ------------------------------------------------------------------ (a) same pre-commit state, two seeds
def sec_a_two_seeds():
    rs = random.Random(1)
    n = diff = n_conf = 0
    for e in POOL + SYN[:500]:
        st, view = e['st'], e['view']
        shown = modes.shown_guard(st, 'medium', 0xa1, 2, 0xabc if st['turn'] else None)
        assert shown == modes.shown_guard(st, 'medium', 0xa1, 2, 0xabc if st['turn'] else None)
        s1, s2 = seeds_for(rs, 2)
        pb1 = pbrief(e, 'medium', shown); pb2 = pbrief(e, 'medium', shown)
        assert pb1 == pb2, 'public briefing not deterministic'
        r1 = modes.plan_mode(M, st, view, P, 'medium', shown, s1)
        r2 = modes.plan_mode(M, st, view, P, 'medium', shown, s2)
        n += 1
        f1, f2 = plan_rooms(r1['plan']), plan_rooms(r2['plan'])
        for g, planned, _, _ in pb1['arrows']:
            assert f1[g] == f2[g] == planned, 'shown arrow differs between seeds'
        hidden = [g for g in f1 if g not in (shown, G1B)]
        if any(f1[g] != f2[g] for g in hidden):
            diff += 1
    assert n >= 500, n
    assert diff > 0, 'hidden guards never differ between seeds: roll has no effect'
    print('   states', n, 'with hidden plan differing between 2 seeds:', diff)
    assert diff > 50, diff
    ok('a same state + 2 seeds: same shown + briefing + shown arrow; hidden plans differ on some')


# ------------------------------------------------------------------ H4 roll
def sec_roll():
    rs = random.Random(2)
    swapn = {1: [0, 0], 2: [0, 0], 3: [0, 0]}
    for e in ALL:
        st, view = e['st'], e['view']
        pm = PhaseMap(M, st['opening'], P)
        for mode, shown in (('hard', None), ('medium', None)) + tuple(('medium', s) for s in eligible(st)):
            seed = rs.getrandbits(256)
            r = modes.plan_mode(M, st, view, P, mode, shown, seed)
            hidden = set(GUARDS) - ({shown} if (mode == 'medium' and shown is not None) else set())
            want = {g for g in hidden if view['confident'][g]}
            assert set(r['rolls']) == want, f'rolled set {set(r["rolls"])} != {want} (mode {mode} shown {shown})'
            for g in GUARDS:
                if g in want:
                    rr = modes.hide_roll(seed, g)
                    assert r['rolls'][g] == rr
                    exp = view['second'][g] if rr >= P_TOP[view['conf'][g]] else view['top'][g]
                    assert r['top_final'][g] == exp, f'top_final g{g} roll={rr} conf={view["conf"][g]}'
                    assert r['T_final'][g] == pm.dest(st['room'], exp)
                    if view['second'][g] != view['top'][g] and mode == 'hard':
                        c = view['conf'][g]
                        swapn[c][0] += 1
                        swapn[c][1] += r['top_final'][g] != view['top'][g]
                else:
                    assert r['top_final'][g] == view['top'][g] and r['T_final'][g] == view['T'][g], \
                        f'non-rolled guard g{g} changed (shown={shown}, conf={view["confident"][g]})'
                assert (view['mask'] >> r['top_final'][g]) & 1
    for c, (n, sw) in swapn.items():
        p = 1 - P_TOP[c] / 65536
        sd = math.sqrt(n * p * (1 - p))
        print(f'   conf {c}: n={n} swap rate {sw / n:.4f} expected {p:.4f}')
        assert n > 1500, (c, n)
        assert abs(sw - n * p) <= 4 * sd, f'swap rate off for conf {c}: {sw}/{n} vs {p}'
    ok('H4 roll: top_final == second iff roll >= P_TOP[conf]; only hidden confident; empirical swap rate')


def sec_roll_boundary():
    orig = modes.hide_roll
    rs = random.Random(3)
    try:
        for polarity in ('below', 'at'):
            n = 0
            for e in rs.sample(POOL, 1500):
                st, view = e['st'], e['view']
                val = {g: (P_TOP[view['conf'][g]] - 1 if polarity == 'below' else P_TOP[view['conf'][g]])
                       for g in GUARDS}
                modes.hide_roll = lambda seed, g, val=val: val[g]
                r = modes.plan_mode(M, st, view, P, 'hard', None, rs.getrandbits(256))
                for g in GUARDS:
                    if view['confident'][g]:
                        n += 1
                        want = view['top'][g] if polarity == 'below' else view['second'][g]
                        assert r['top_final'][g] == want, f'boundary {polarity}: g{g} conf {view["conf"][g]}'
            assert n > 500
    finally:
        modes.hide_roll = orig
    ok('H4 boundary: roll = P_TOP-1 keeps top, roll = P_TOP takes second')


# ------------------------------------------------------------------ hard
def sec_hard():
    rs = random.Random(4)
    for e in rs.sample(ALL, 2000):
        st, view = e['st'], e['view']
        assert modes.shown_guard(st, 'hard', 1, 2, 3) is None
        pb = pbrief(e, 'hard', None)
        assert pb['arrows'] == [] and pb['shown'] is None
        assert pb['top'] == pb['second'] == pb['conf'] == pb['T'] == (0, 0, 0)
        assert pb['confident'] == (False,) * 3
        seed = rs.getrandbits(256)
        base = modes.plan_mode(M, st, view, P, 'hard', None, seed)
        for sh in (0, 1, 2):
            assert modes.plan_mode(M, st, view, P, 'hard', sh, seed)['plan'] == base['plan'], 'hard honoured shown'
        pm = PhaseMap(M, st['opening'], P)
        rv = base['rolled_view']
        assert rv['top'] == base['top_final'] and rv['T'] == base['T_final']
        one_pass = modes._entries(pm, st, view, P, hive2.coordinate(pm, st, rv))
        assert base['plan'] == one_pass, 'hard plan != one hive2.coordinate pass on rolled view'
        assert base['plan'] == hive3.guard_plan(M, st, rv, P) or view['lockdown'], 'hard plan != hive3.guard_plan(rolled)'
        # medium with every guard stunned-out / shown None is the same as hard
        mn = modes.plan_mode(M, st, view, P, 'medium', None, seed)
        assert mn['plan'] == base['plan'] and mn['rolls'] == base['rolls']
        # public briefing: easy shows everything, hard nothing
        assert pbrief(e, 'easy', None)['top'] == view['top']
    ok('hard: no shown, no arrows, plan == single hive2 pass on rolled view')


# ------------------------------------------------------------------ H5 stun / near use the final (rolled) values
def sec_h5():
    assert P['stun'], 'stun disabled in P'
    rs = random.Random(6)
    cnt = dict(stunA=0, noStunB=0, nearA=0, noNearB=0, stun_total=0, near_total=0)
    for e in ALL:
        if not e['nat']:
            continue
        st, view = e['st'], e['view']
        if not any(view['confident']) or st['status'] != ref.ACTIVE:
            continue
        legal = [m for m in range(4) if (view['mask'] >> m) & 1]
        for _ in range(6):
            mode = rs.choice(('medium', 'hard'))
            sh = modes.shown_guard(st, mode, 0xa1, 1, rs.getrandbits(256) if st['turn'] else None)
            move = rs.choice(legal)
            seed = rs.getrandbits(256)
            st2, nb2, cs2, ev = modes.resolve(M, st, e['nb'], e['cs'], move, seed, P, e['brain'], mode, sh)
            pos, d = ev['pos'], ev['dest']
            tf, Tf, tp, Tp = ev['top_final'], ev['T_final'], view['top'], view['T']
            conf = view['confident']
            # independent recomputation of the rule with the FINAL values
            for g in GUARDS:
                exp = bool(conf[g] and g in pos and not pos[g][1] and pos[g][0] == Tf[g]
                           and not ev['caught'] and d != Tf[g])
                assert ev['stunned'][g] == exp, f'stun g{g} not from T_final'
                cnt['stun_total'] += exp
                if conf[g] and g in pos and not pos[g][1] and not ev['caught']:
                    if Tf[g] != Tp[g] and pos[g][0] == Tf[g] and d != Tf[g]:
                        assert ev['stunned'][g], 'guard placed at T_final (rolled), prisoner elsewhere -> stun'
                        cnt['stunA'] += 1
                    if Tf[g] != Tp[g] and pos[g][0] == Tp[g] and d != Tp[g]:
                        # guard went to the PRE-roll T, but its real target was T_final -> no stun
                        # (can only happen if the plan was displaced from T_final by reservation)
                        assert not ev['stunned'][g], 'stun read the pre-roll T'
                        cnt['noStunB'] += 1
            near_exp = (not ev['caught']) and conf[G1] and move == tf[G1] and G1 in pos
            assert ev['near'] == near_exp, 'near not from top_final[G1]'
            cnt['near_total'] += near_exp
            if not ev['caught'] and conf[G1] and G1 in pos and tf[G1] != tp[G1]:
                if move == tf[G1]:
                    assert ev['near']; cnt['nearA'] += 1
                if move == tp[G1]:
                    assert not ev['near'], 'near read the pre-roll top'; cnt['noNearB'] += 1
    print('   H5 counts:', cnt)
    assert cnt['stunA'] > 30 and cnt['nearA'] > 30 and cnt['noNearB'] > 30, cnt
    ok('H5 stun/near use T_final/top_final (scenario counts above)')


def sec_h5_construct():
    """Hand-built H5 pair: force top_final != top via a patched hide_roll, then place the guard exactly
    at T_final (-> stun) vs pre-roll T (-> no stun).  Constructed, not found."""
    orig = modes.hide_roll
    rs = random.Random(12)
    found_stun = found_nostun = 0
    try:
        for e in POOL:
            st, view = e['st'], e['view']
            for g in GUARDS:
                if not view['confident'][g] or view['second'][g] == view['top'][g]:
                    continue
                pm = PhaseMap(M, st['opening'], P)
                Tf = pm.dest(st['room'], view['second'][g])
                if Tf == view['T'][g]:
                    continue
                # force the swap for g only (roll = 65535 >= any P_TOP); others keep top (roll = 0)
                modes.hide_roll = lambda seed, h, g=g: 65535 if h == g else 0
                mode = 'hard'
                legal = [m for m in range(4) if (view['mask'] >> m) & 1]
                for move in legal:
                    for _ in range(8):
                        seed = rs.getrandbits(256)
                        ev = modes.resolve(M, st, e['nb'], e['cs'], move, seed, P, e['brain'], mode, None)[3]
                        assert ev['top_final'][g] == view['second'][g]
                        if ev['caught'] or g not in ev['pos'] or ev['pos'][g][1]:
                            continue
                        d = ev['dest']
                        if ev['pos'][g][0] == Tf and d != Tf:
                            assert ev['stunned'][g], 'guard at T_final, prisoner elsewhere, no catch -> must stun'
                            found_stun += 1
                        elif ev['pos'][g][0] == view['T'][g] and d != view['T'][g]:
                            assert not ev['stunned'][g], 'guard at pre-roll T must not stun'
                            found_nostun += 1
    finally:
        modes.hide_roll = orig
    assert found_stun > 20, found_stun
    assert found_nostun > 0, 'no state found where the plan sits on the pre-roll T while T_final differs'
    ok('H5 constructed (patched roll): stun at T_final true; at pre-roll T false (%d / %d)' % (found_stun, found_nostun))


# ------------------------------------------------------------------ medium/hard oracle
def build_pool_mode(n_careers, mode, brain=hive6.M0):
    """Natural careers played in `mode` (shown guard from modes.shown_guard, seeds chained)."""
    pool = []
    for i in range(n_careers):
        rng = random.Random(7000 + i)
        p = D.new_params(D.TYPES[i % len(D.TYPES)], rng)
        nb = hive6.new_nb(); cs = brain.new_state()
        for run in range(3):
            grng = random.Random(i * 77 + run)
            st = hive6.new_run(M); mem = {'k': 0}; pmem = {}; prev = None
            while st['status'] == ref.ACTIVE:
                v = hive6.briefing(M, st, nb, cs, P, brain)
                sh = modes.shown_guard(st, mode, 0xa1, run, prev if st['turn'] else None)
                lk = (v, v['confident'], v['top'], hive3.guard_plan(M, st, v, P))
                mv = D.act(p, st, lk, nb, mem, pmem, rng)
                pool.append(dict(st=st, nb=nb, cs=cs, brain=brain, view=v, move=mv, nat=True, shown=sh, mode=mode))
                prev = grng.getrandbits(256)
                st, nb, cs, ev = modes.resolve(M, st, nb, cs, mv, prev, P, brain, mode, sh)
                if ev['caught']:
                    mem = {'k': 0}
                else:
                    mem['k'] += 1
    return pool


def oracle(st, view, mode, shown, seed, tags):
    """Independent re-derivation from the frozen spec + hive2 (no modes internals)."""
    pm = PhaseMap(M, st['opening'], P)
    conf = view['confident']; room = st['room']
    fixed = shown if (mode == 'medium' and shown is not None) else None
    top_f = list(view['top']); T_f = list(view['T']); rolled = set()
    for g in GUARDS:
        if g == fixed or not conf[g]:
            continue
        r = modes.hide_roll(seed, g)
        if r >= P_TOP[view['conf'][g]]:
            top_f[g] = view['second'][g]
        T_f[g] = pm.dest(room, top_f[g])
        if top_f[g] != view['top'][g]:
            rolled.add(g)
    rv = dict(view, top=tuple(top_f), T=tuple(T_f))
    ents = []                                          # (g, room, src)
    if fixed is None:
        ents = [(g, n, src) for g, n, _, src in hive2.coordinate(pm, st, rv)]
    else:
        p1 = hive2.coordinate(pm, st, view)
        s_room = next(n for g, n, _, _ in p1 if g == fixed)
        reserved = {s_room}; got = {fixed: (s_room, fixed)}
        for g in hive2.ORDER:
            if g == fixed or st['stun'][g]:
                continue
            pos = st['pos'][g]; reach = pm.REACH[pos]
            tgt = src = None
            if conf[g] and T_f[g] not in reserved and (g != G3 or T_f[g] in reach):
                tgt, src = T_f[g], g
            else:
                for s in hive2.SENDERS:
                    if s != g and conf[s] and T_f[s] in reach and T_f[s] not in reserved:
                        tgt, src = T_f[s], s      # shown s is never rolled, so T_f[s] == view['T'][s]
                        break
            if tgt is None:
                tgt = hive2.default_target(pm, st, g)
            nxt = hive2.choose(pm, pos, tgt, reserved)
            reserved.add(nxt); got[g] = (nxt, src)
        ents = [(g, got[g][0], got[g][1]) for g in hive2.ORDER if not st['stun'][g]]
    plan = []
    for g, n, src in ents:
        if g == G1:
            q = P['q_amb'] if conf[G1] else P['q_idle']
        else:
            q = P['q_guard']
        plan.append((g, n, q, pm.REACH[st['pos'][g]]))
        if g != fixed:
            if fixed is not None and src == fixed:
                tags['borrow_s'] += 1
            elif src is not None and src != g:
                tags['borrow_hidden'] += 1
            if g in rolled:
                tags['rolled_guard'] += 1
            if g == G3 and conf[G3] and T_f[G3] not in pm.REACH[st['pos'][G3]]:
                tags['g3_oor'] += 1
    if view['lockdown']:
        dests = tuple(sorted({pm.dest(room, m) for m in range(4) if (view['mask'] >> m) & 1}))
        plan.append((G1B, pm.dest(room, view['second'][G1]), P['q_amb2'], dests))
        tags['lockdown'] += 1
    if any(st['stun']):
        tags['stunned'] += 1
    return plan, tuple(top_f), tuple(T_f)


def sec_oracle():
    rs = random.Random(9090)
    nat = build_pool_mode(70, 'medium') + build_pool_mode(70, 'hard')
    tags = dict(states=0, cases=0, borrow_s=0, borrow_hidden=0, rolled_guard=0, stunned=0, lockdown=0, g3_oor=0)
    cases = [(e, e['mode'], e['shown']) for e in nat]
    for e in rs.sample(ALL, 1200):
        el = eligible(e['st'])
        cases.append((e, 'hard', None))
        cases.append((e, 'medium', None))
        for s in el:
            cases.append((e, 'medium', s))
    for e in rs.sample(BLK, 100):
        cases += [(e, 'medium', s) for s in eligible(e['st'])]
    for e, mode, shown in cases:
        st, view = e['st'], e['view']
        tags['states'] += 1
        for seed in seeds_for(rs, 3):
            plan, top_f, T_f = oracle(st, view, mode, shown, seed, tags)
            r = modes.plan_mode(M, st, view, P, mode, shown, seed)
            tags['cases'] += 1
            assert r['plan'] == plan, f'plan != oracle mode={mode} shown={shown} seed={seed:#x}\n{r["plan"]}\n{plan}'
            assert tuple(r['top_final']) == top_f and tuple(r['T_final']) == T_f, 'top_final/T_final != oracle'
    print('   oracle coverage:', tags)
    assert tags['states'] >= 2000, tags
    for k in ('borrow_s', 'borrow_hidden', 'rolled_guard', 'stunned', 'lockdown', 'g3_oor'):
        assert tags[k] > 0, f'oracle never exercised {k}: {tags}'
    ok('medium/hard oracle (independent re-derivation: plan, top_final, T_final)')


# ------------------------------------------------------------------ easy bit identity
def sec_easy_identity():
    modes._easy_identity(200, hive6.M0, M, P)
    ok('easy bit-identity vs hive6.resolve (200 careers)')


def main():
    secs = [sec_shown_uniform, sec_no_seed_before_reveal, sec_odds, sec_easy_plain, sec_a_two_seeds,
            sec_roll, sec_roll_boundary, sec_hard, sec_arrow_truth, sec_h5, sec_h5_construct,
            sec_oracle, sec_easy_identity]
    for s in secs:
        s()


if __name__ == '__main__':
    try:
        main()
    except AssertionError:
        traceback.print_exc()
        print('FAIL')
        sys.exit(1)
    print('PASS  (%.1fs)' % (time.time() - T0))
