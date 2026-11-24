"""Tests for bots_modes.py.  Run: uv run --no-project --with numpy --with pycryptodome python3 -I sim/test_bots_modes.py
Plain asserts; prints ok per section, then PASS.  Unit tests only (no experiments)."""
import os, sys, random, time, math
from fractions import Fraction
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import ref, hive, hive3, hive6, maps, modes
import data as D
import eval_p4 as E
import brain_p4 as BP
import bots_modes as B

M, P = maps.HOUSE, hive3.DEFAULT
T0 = time.time()


def collect_states(n_runs, seed, perm):
    """Snapshots (st, nb, cs, prev_seed, run) from habitual-ish careers under hive6 (M0), so guards become confident."""
    rng = random.Random(seed)
    nb = hive6.new_nb(); out = []
    for run in range(n_runs):
        st = hive6.new_run(M); prev = None
        while st['status'] == ref.ACTIVE:
            v = hive6.briefing(M, st, nb, None, P, hive6.M0)
            out.append((st, nb, None, prev, run))
            mv = D.route(st, v, D.X.PD, perm) if rng.random() < 0.8 else rng.choice(D.legal(v))
            sd = rng.getrandbits(256)
            st, nb, _, ev = hive6.resolve(M, st, nb, None, mv, sd, P, hive6.M0); prev = sd
    return out


# ------------------------------------------------------------------ 1. easy identity with eval_p4.play_career
ids = []
for t in D.TYPES[:-1] + ('mixture',):
    for i in range(5):
        ids.append((f'{t}#{i}', t))
ids = ids[:50]
for k, (cid, t) in enumerate(ids):
    a = E.play_career(cid, t, hive6.M0)
    b = B.play_career_mode(cid, t, hive6.M0, 'easy', 'easy', D)
    assert a == b[:2] and b[2] == 0, (cid, a, b)
for cid, t in ids[::10]:                                    # also casual/scripter kinds in easy mode == easy
    a = E.play_career(cid, t, hive6.M0)
    for kind in ('casual', 'scripter'):
        assert B.play_career_mode(cid, t, hive6.M0, 'easy', kind, D)[:2] == a
print('ok 1 easy/easy == eval_p4.play_career (50 careers, M0)')

# ------------------------------------------------------------------ 2. catch_prob exact vs Monte Carlo
states = []
for s in range(8):
    states += collect_states(8, 100 + s, random.Random(s).sample(range(4), 4))
cand = [x for x in states if sum(hive6.briefing(M, x[0], x[1], None, P, hive6.M0)['confident']) >= 1]
assert len(cand) > 60, len(cand)
random.Random(5).shuffle(cand)
N = 20000
rng = random.Random(77)
n_med = n_hard = n_nontriv = 0
worst = 0.0
for st, nb, cs, prev, run in cand:
    if n_med >= 12 and n_hard >= 12:
        break
    mode = 'medium' if n_med < 12 else 'hard'
    shown = modes.shown_guard(st, mode, 0xa1, run, prev)
    if mode == 'medium' and shown is None:
        continue
    v = hive6.briefing(M, st, nb, None, P, hive6.M0)
    legal = D.legal(v)
    probs = {m: B.catch_prob(M, st, v, P, mode, shown, m) for m in legal}
    mv = min(legal, key=lambda m: abs(float(probs[m]) - 0.5))
    p = float(probs[mv])
    caught = 0
    for _ in range(N):
        ev = modes.resolve(M, st, nb, None, mv, rng.getrandbits(256), P, hive6.M0, mode, shown)[3]
        caught += ev['caught']
    sd = math.sqrt(p * (1 - p) / N)
    if sd == 0:
        assert caught / N == p, (mode, p, caught)
    else:
        n_nontriv += 1
        worst = max(worst, abs(caught / N - p) / sd)
        assert abs(caught / N - p) <= 4 * sd, (mode, mv, p, caught / N, sd)
    if mode == 'medium': n_med += 1
    else: n_hard += 1
assert n_med >= 12 and n_hard >= 12 and n_nontriv >= 20, (n_med, n_hard, n_nontriv)
print(f'ok 2a catch_prob vs MC: {n_med} medium + {n_hard} hard states, {N} seeds each, worst {worst:.2f} sd')

# the rolls must matter somewhere (guards the test itself: roll-ignoring catch_prob must differ)
diff = 0
for st, nb, cs, prev, run in cand[:80]:
    v = hive6.briefing(M, st, nb, None, P, hive6.M0)
    for m in D.legal(v):
        pe = B.catch_prob(M, st, v, P, 'hard', None, m)
        # recompute with every roll forced to top
        d = hive3.dest3(M, st['room'], m, st['opening'], P)
        plan = B.plan_for_rolls(M, st, v, P, 'hard', None, frozenset())['plan']
        safe = Fraction(1)
        for e in plan:
            safe *= 1 - B._p_guard_catches(M, st, P, e, d)
        if abs(float(pe - (1 - safe))) > 0.01:
            diff += 1
assert diff >= 5, diff
print('ok 2b rolls change catch_prob on', diff, 'state/move pairs')

# plan_for_rolls == modes.plan_mode for seed-derived rolls
chk = 0
for st, nb, cs, prev, run in cand[:40]:
    v = hive6.briefing(M, st, nb, None, P, hive6.M0)
    for mode in ('medium', 'hard'):
        shown = modes.shown_guard(st, mode, 0xa1, run, prev)
        for _ in range(5):
            sd = rng.getrandbits(256)
            pm = modes.plan_mode(M, st, v, P, mode, shown, sd)
            sec = frozenset(g for g, r in pm['rolls'].items() if r >= modes.P_TOP[v['conf'][g]])
            q = B.plan_for_rolls(M, st, v, P, mode, shown, sec)
            assert q['plan'] == pm['plan'] and q['top_final'] == pm['top_final'], (mode, sec)
            chk += 1
print('ok 2c plan_for_rolls == modes.plan_mode on', chk, 'seeded cases')

# Easy matches the legacy place-only risk outside safe Cell Hold.
import balance_hive3 as bh3
ne = 0
protected_holds = 0
for st, nb, cs, prev, run in cand[:60]:
    v = hive6.briefing(M, st, nb, None, P, hive6.M0)
    plan = hive3.guard_plan(M, st, v, P)
    for m in D.legal(v):
        d = hive3.dest3(M, st['room'], m, st['opening'], P)
        actual = B.catch_prob(M, st, v, P, 'easy', None, m)
        legacy = bh3.risk(D.X, st, plan, d)
        if st['room'] == 0 and m == ref.H:
            assert actual == 0
            protected_holds += legacy > 0
        else:
            assert abs(float(actual) - legacy) < 3e-4  # historical risk approximates placement as count/len
        ne += 1
assert protected_holds > 0, 'checked Cell Holds must include nonzero legacy capture risk'
print('ok 2d easy risk parity and safe Cell Hold on', ne, 'moves')

# ------------------------------------------------------------------ 3. look: casual no leak, scripter marginals
leak = 0
for st, nb, cs, prev, run in cand[:40]:
    for mode in ('medium', 'hard'):
        shown = modes.shown_guard(st, mode, 0xa1, run, prev)
        lk = B.look('casual', M, st, nb, None, P, hive6.M0, mode, shown)
        v = lk[0]
        for g in range(3):
            if shown != g:
                assert not v['confident'][g] and not lk[1][g] and v['T'][g] == 0 and v['top'][g] == 0 \
                    and v['conf'][g] == 0, (mode, g)
        # hidden guards in the plan are 'anywhere in reach'
        for g, planned, q, opts in lk[3]:
            if g < 3 and g != shown:
                assert q == 65536 and planned == st['pos'][g] and opts == M.REACH[st['pos'][g]]
        leak += 1
# stronger leak check: perturb every hidden guard's notebook; view/plan the casual bot sees must not change
for st, nb, cs, prev, run in cand[:40]:
    v0 = hive6.briefing(M, st, nb, None, P, hive6.M0)
    shown = modes.shown_guard(st, 'medium', 0xa1, run, prev)
    for g in range(3):
        if g == shown or not v0['confident'][g]:
            continue
        # force guard g to a different confident prediction by teaching it another move many times
        ctx = hive.CTX[g](st['hist'], st['room'])
        other = v0['second'][g]
        nb2 = list(nb)
        for _ in range(4):
            nb2[g] = ref.learn(nb2[g], ctx, other)
        nb2 = tuple(nb2)
        v1 = hive6.briefing(M, st, nb2, None, P, hive6.M0)
        if v1['top'][g] == v0['top'][g] and v1['confident'][g] == v0['confident'][g]:
            continue
        a = B.look('casual', M, st, nb, None, P, hive6.M0, 'medium', shown)
        b = B.look('casual', M, st, nb2, None, P, hive6.M0, 'medium', shown)
        # shown guard's own entry may legitimately change through coordination; hidden guards' view fields may not
        for k in ('top', 'second', 'conf', 'T', 'confident'):
            assert a[0][k][g] == b[0][k][g], (k, g)
        ea = [e for e in a[3] if e[0] == g]; eb = [e for e in b[3] if e[0] == g]
        assert ea == eb, (g, ea, eb)
        leak += 1
assert leak > 40
# shown guard is visible with its real arrow
for st, nb, cs, prev, run in cand[:20]:
    shown = modes.shown_guard(st, 'medium', 0xa1, run, prev)
    if shown is None:
        continue
    v0 = hive6.briefing(M, st, nb, None, P, hive6.M0)
    lk = B.look('casual', M, st, nb, None, P, hive6.M0, 'medium', shown)
    assert lk[0]['top'][shown] == v0['top'][shown] and lk[0]['confident'][shown] == v0['confident'][shown]
    pub = modes.public_briefing(M, st, nb, None, P, hive6.M0, 'medium', shown)
    assert [(g, r) for g, r, n_, d_ in pub['arrows']] == [(e[0], e[1]) for e in lk[3] if e[2] != 65536 or e[0] == shown]
print('ok 3a casual look hides hidden guards (no top/T/confident leak, plan = anywhere in reach)')

nm = 0; maxerr = 0.0
for st, nb, cs, prev, run in cand[:50]:
    v = hive6.briefing(M, st, nb, None, P, hive6.M0)
    for mode in ('medium', 'hard'):
        shown = modes.shown_guard(st, mode, 0xa1, run, prev)
        marg = B.guard_marginals(M, st, v, P, mode, shown)
        for g, m in marg.items():
            assert sum(m.values()) == 1, (g, sum(m.values()))
        lk = B.look('scripter', M, st, nb, None, P, hive6.M0, mode, shown)
        assert lk[0] == v
        for e in lk[3]:
            g, planned, q, opts = e
            assert 0 <= q <= 65536
            # decoded distribution of the encoded entry vs exact marginal
            for x in set(marg[g]) | {planned} | set(opts):
                dec = float(B.p_end(e, x)); ex = float(marg[g].get(x, 0))
                maxerr = max(maxerr, abs(dec - ex))
                assert abs(dec - ex) < 0.02, (mode, g, x, dec, ex)
            nm += 1
print(f'ok 3b scripter marginals sum to 1, encoded entries match them ({nm} entries, max err {maxerr:.4f})')
# for easy mode the scripter look is exactly the easy lk
st, nb, cs, prev, run = cand[0]
assert B.look('scripter', M, st, nb, None, P, hive6.M0, 'easy', None)[3] == hive3.guard_plan(
    M, st, hive6.briefing(M, st, nb, None, P, hive6.M0), P)

# ------------------------------------------------------------------ 4. strong_scripter minimal catch_prob
ns = 0
for st, nb, cs, prev, run in cand[:60]:
    for mode in ('easy', 'medium', 'hard'):
        shown = modes.shown_guard(st, mode, 0xa1, run, prev)
        v = hive6.briefing(M, st, nb, None, P, hive6.M0)
        mv = B.strong_scripter(M, st, nb, None, P, hive6.M0, mode, shown)
        assert mv in D.legal(v)
        probs = {m: B.catch_prob(M, st, v, P, mode, shown, m) for m in D.legal(v)}
        assert probs[mv] == min(probs.values()), (mode, mv, probs)
        best = [m for m in probs if probs[m] == min(probs.values())]
        pd = lambda m: D.X.PD[D.X.nxt(st, m)]
        assert mv == min(best, key=lambda m: (pd(m), m))
        ns += 1
print('ok 4 strong_scripter = argmin catch_prob, ties by phase distance then move id (', ns, 'states)')

# ------------------------------------------------------------------ 5. wants_forfeit / forfeit leaves nb unchanged
# constructed pair: a guard's counter for (ctx, move) one below thr  -> True; at/above thr (saturated) or far below -> False
st = hive6.new_run(M); nb0 = hive6.new_nb()
room = st['room']; move = D.legal(hive6.briefing(M, st, nb0, None, P, hive6.M0))[0]
thr = P['thr']
def nb_with(c):
    nb = list(nb0)
    for g in range(3):
        ctx = hive.CTX[g](st['hist'], room)
        for _ in range(c):
            nb[g] = ref.learn(nb[g], ctx, move)
    return tuple(nb)
for c, want in ((thr - 1, True), (thr, False), (3, False)):
    nbx = nb_with(c)
    assert all(ref.ctr(nbx[g], hive.CTX[g](st['hist'], room), move) == min(c, 3) for g in range(3))
    got = B.wants_forfeit(M, st, nbx, None, move, 12345, P, hive6.M0, 'hard', None)
    assert got == want, (c, got, want)
print('ok 5a wants_forfeit True one step below thr, False at/above thr and far below')
# whole career: forfeits happen, nb/cs untouched at the forfeit (check via a probe brain wrapper), escapes bounded
nf = 0
for cid, t in ids[:20]:
    esc, runs, forf = B.play_career_mode(cid, t, hive6.M0, 'hard', 'casual', D, forfeit=True)
    assert 0 <= esc <= runs and 0 <= forf <= runs
    nf += forf
assert nf > 0, 'forfeiter never forfeits'
# nb unchanged on forfeit: re-run a career manually, and compare nb at forfeit to nb before the move
seen = 0
orig = B.wants_forfeit
log = []
def spy(M_, st_, nb_, cs_, move_, seed_, P_, brain_, mode_, shown_):
    r = orig(M_, st_, nb_, cs_, move_, seed_, P_, brain_, mode_, shown_)
    log.append((r, nb_)); return r
B.wants_forfeit = spy
try:
    esc, runs, forf = B.play_career_mode(ids[1][0], ids[1][1], hive6.M0, 'hard', 'casual', D, forfeit=True)
finally:
    B.wants_forfeit = orig
# after a forfeit the NEXT decision's notebooks must equal those given to the forfeiting call
for i, (r, nb_) in enumerate(log[:-1]):
    if r:
        assert log[i + 1][1] == nb_, 'notebooks changed across a forfeit'
        seen += 1
assert seen >= 1, seen
print('ok 5b forfeit ends the run CAUGHT and leaves nb unchanged (', seen, 'forfeit transitions checked, forfeits', forf, ')')

# ------------------------------------------------------------------ 6. mode_feinter
nf1 = nf2 = 0
for st, nb, cs, prev, run in cand[:80]:
    v = hive6.briefing(M, st, nb, None, P, hive6.M0)
    lk = B.easy_look(M, st, nb, None, P, hive6.M0)
    perm = [2, 0, 3, 1]; p = dict(perm=perm)
    hab = D.route(st, v, D.X.PD, perm)
    assert B.mode_feinter_act(p, st, lk, 'easy', None) == hab
    sh = modes.shown_guard(st, 'medium', 0xa1, run, prev)
    if sh is not None:
        assert B.mode_feinter_act(p, st, lk, 'medium', sh) == hab; nf1 += 1
    for mode, shown in (('hard', None), ('medium', None)):
        mv = B.mode_feinter_act(p, st, lk, mode, shown)
        traps = {v['T'][g] for g in range(3) if v['confident'][g]}
        dests = {m: D.X.dest(st, m) for m in D.legal(v)}
        safe = [m for m in dests if dests[m] not in traps]
        if safe:
            assert dests[mv] not in traps and mv == min(safe, key=perm.index)
            if traps & set(dests.values()):
                nf2 += 1
        else:
            assert mv == min(dests, key=perm.index)
assert nf1 >= 5 and nf2 >= 3, (nf1, nf2)
print('ok 6 mode_feinter: habit with arrows;', nf2, 'cases avoiding a confident T without')

# ------------------------------------------------------------------ 7. smoke: all kinds run in medium/hard
for mode in ('medium', 'hard'):
    for kind in ('casual', 'scripter'):
        for cid, t in (('aware#1', 'aware'), ('safe#2', 'safe')):
            r = B.play_career_mode(cid, t, hive6.M0, mode, kind, D, nruns=2)
            assert r[1] == 2
    for ct in ('strong', 'mode_feinter'):
        r = B.play_career_mode(f'{ct}#1', ct, hive6.M0, mode, 'easy', D, nruns=2, seed=4242)
        assert r[1] == 2
print('ok 7 smoke: casual/scripter/strong/mode_feinter in medium+hard')

# ================================================================== step 5 sections (T1-T5).  Each is a function; failures are
# collected so a mutation shows exactly which test went RED.
import balance_hive3 as bh3
from ref import A as MA, S as MS
FAILS = []


def run_t(name, fn):
    try:
        fn(); print('ok', name, flush=True)
    except AssertionError as e:
        import traceback
        FAILS.append(name); print(f'RED {name}: AssertionError: {e}  @ line {traceback.extract_tb(e.__traceback__)[-1].lineno}', flush=True)


def t1_soft_n():
    def ref_soft(c, n):            # per-counter reference: 3 -> 2, others unchanged
        out = 0
        for i in range(n):
            v = (c >> (2 * i)) & 3
            out |= (2 if v == 3 else v) << (2 * i)
        return out

    def ref_dec(c, n):             # decay_n per counter: saturating -1
        out = 0
        for i in range(n):
            v = (c >> (2 * i)) & 3
            out |= max(v - 1, 0) << (2 * i)
        return out
    for c in range(256):
        assert B.soft_n(c, 8) == ref_soft(c, 4), (c, B.soft_n(c, 8), ref_soft(c, 4))
        assert hive.decay_n(c, 8) == ref_dec(c, 4), c
    assert B.soft_n(0b11, 2) == 0b10 and B.soft_n(0b10, 2) == 0b10 and B.soft_n(0b01, 2) == 0b01
    assert B.soft_n(0b10, 2) != hive.decay_n(0b10, 2), 'soft must differ from decay (2 stays 2 under soft)'
    nb = (0b11100100, 3 << 200 | 3, 3 << 30)
    assert B.soft_all(nb) == tuple(ref_soft(nb[g], hive.NB_BITS[g] // 2) for g in range(3))


def t2_pnb():
    class Stub:                    # identity brain whose personal notebook holds ONE counter: ctx 4095, move 3 = 3
        seen = []
        @staticmethod
        def new_state():
            return ((3 << (8 * 4095 + 2 * 3), 0, 0), ())
        @staticmethod
        def view(M_, st, nb, cs, view, P_):
            return view
        @classmethod
        def learn(cls, M_, st_before, cs, move):
            cls.seen.append(ref.ctr(cs[0][0], 4095, 3)); return cs
    Stub.seen = []
    B.play_career_mode('safe#1', 'safe', Stub, 'easy', 'easy', D, nruns=2, pforget='fast')
    first, last = Stub.seen[0], Stub.seen[-1]
    assert first == 3, first                       # run 0: untouched
    assert last == 2, ('personal-notebook counter 3 at ctx 4095 must decay to 2 before run 1', last)
    # width: every _pctx component fits PNB_BITS
    mx = [0, 0, 0]
    for code in range(4 ** 6):
        l6 = tuple((code >> (2 * (5 - j))) & 3 for j in range(6))
        for room in range(M.N):
            for h in (0, 15):
                c = BP.ChipsP4._pctx(room, h, l6)
                mx = [max(a, b) for a, b in zip(mx, c)]
    assert mx[0] == 4095, mx
    assert all(8 * (m + 1) <= B.PNB_BITS for m in mx), (mx, B.PNB_BITS)


def _scripted(forget, cid, ctype, nruns, ml, trace=None, kind='casual', **kw):
    return B.play_career_mode(cid, ctype, hive6.M0, ml, kind, D, nruns=nruns, nbmode='mode', forget=forget,
                              detail=True, trace=trace, **kw)


def t3_fade_timing():
    ml = ['easy', 'hard', 'medium', 'hard', 'medium', 'easy', 'hard']
    F = {'easy': lambda nb: nb, 'medium': B.soft_all, 'hard': hive.decay_all}
    assert B.FADE_V3 == {'easy': 'none', 'medium': 'soft', 'hard': 'full'}, B.FADE_V3
    disc = dict(soft_ne_full=0, med_changes=0, hard_changes=0)
    for cid, ct in (('habitual#3', 'habitual'), ('safe#2', 'safe'), ('as_feint#4', 'as_feint'), ('table#1', 'table')):
        tr = []
        _scripted(B.FADE_V3, cid, ct, 7, ml, trace=tr)
        ev = [x for x in tr if x[2] != 'params']
        start = {x[0]: x[3] for x in ev if x[2] == 'start'}; end = {x[0]: x[3] for x in ev if x[2] == 'end'}
        last_end = {}
        fresh = {m: hive6.new_nb() for m in B.FADE_KEYS}
        for k, m in enumerate(ml):
            if m not in last_end:
                assert start[k][m] == fresh[m], (cid, k, m, 'first run of a mode must start fresh')
            else:
                prev = last_end[m]
                assert start[k][m] == F[m](prev), (cid, k, m, start[k][m], F[m](prev))
                disc['soft_ne_full'] += B.soft_all(prev) != hive.decay_all(prev)
                disc['med_changes'] += m == 'medium' and B.soft_all(prev) != prev
                disc['hard_changes'] += m == 'hard' and hive.decay_all(prev) != prev
            for o in B.FADE_KEYS:                      # other sets untouched by the fade AND by the run
                if o != m:
                    prior = end[k - 1][o] if k else fresh[o]
                    assert start[k][o] == prior, (cid, k, m, o, 'fade touched another set')
                    assert end[k][o] == start[k][o], (cid, k, m, o, 'run touched another set')
            last_end[m] = end[k][m]
    assert all(v >= 3 for v in disc.values()), disc    # inputs can tell soft/full/none apart


def t4_dict_equivalence():
    diffs = 0
    for k, (cid, ct) in enumerate([('safe#1', 'safe'), ('habitual#2', 'habitual'), ('as_feint#3', 'as_feint'),
                                   ('table#4', 'table'), ('aware#5', 'aware'), ('timer#6', 'timer'),
                                   ('safe#7', 'safe'), ('as_feint#8', 'as_feint')]):
        ml = [B.FADE_KEYS[(r + k) % 3] if r % 2 == 0 else B.FADE_KEYS[(2 * r + k) % 3] for r in range(10)]
        full = _scripted({m: 'full' for m in B.FADE_KEYS}, cid, ct, 10, ml)
        fo = _scripted('fastown', cid, ct, 10, ml)
        assert full == fo, (cid, full, fo)
        none = _scripted({m: 'none' for m in B.FADE_KEYS}, cid, ct, 10, ml)
        on = _scripted('on', cid, ct, 10, ml)
        assert none == on, (cid, none, on)
        diffs += (fo != on)
    assert diffs >= 2, ('fastown and on must be distinguishable on these careers', diffs)
    for bad in ({'easy': 'none', 'medium': 'soft'}, {'easy': 'none', 'medium': 'soft', 'hard': 'x'}):
        try:
            _scripted(bad, 'safe#1', 'safe', 3, 'easy')
        except AssertionError:
            continue
        raise AssertionError(('invalid forget dict accepted', bad))


def _stairs_lk(st, nb, top0):
    v = hive6.briefing(M, st, nb, None, P, hive6.M0)
    plan = hive3.guard_plan(M, st, v, P)
    return (v, (True, False, False), (top0, 0, 0), plan)


def t5_feint_ctrl():
    # (a) same params, same rng consumption
    for seed in range(100, 110):
        ta, tc = [], []
        ra = B.play_career_mode('as_feint#1', 'as_feint', hive6.M0, 'easy', 'easy', D, seed=seed, nruns=1, trace=ta)
        rc = B.play_career_mode('as_feint#1', 'feint_ctrl', hive6.M0, 'easy', 'easy', D, seed=seed, nruns=1, trace=tc)
        pa = [x[3] for x in ta if x[2] == 'params'][0]; pc = [x[3] for x in tc if x[2] == 'params'][0]
        assert pa['type'] == 'as_feint' and pc['type'] == 'feint_ctrl', (pa['type'], pc['type'])
        assert {k: v for k, v in pa.items() if k != 'type'} == {k: v for k, v in pc.items() if k != 'type'}, seed
        assert B.play_career_mode('as_feint#1', 'as_feint', hive6.M0, 'easy', 'easy', D, seed=seed)[1] == \
            B.play_career_mode('as_feint#1', 'feint_ctrl', hive6.M0, 'easy', 'easy', D, seed=seed)[1], seed
    # states
    sts = []
    for s_ in range(16):
        sts += collect_states(10, 300 + s_, random.Random(s_).sample(range(4), 4))
    stairs = [x for x in sts if x[0]['room'] in M.stairs]
    assert len(stairs) >= 15, len(stairs)
    # (b) betray branch: identical move (eps = 0 so it is reached); top0 != A
    nb_ = 0
    for st, nb, cs, prev, run in stairs[:60]:
        lk = _stairs_lk(st, nb, MS)
        p = dict(type='as_feint', eps=0.0); pc = dict(type='feint_ctrl', eps=0.0)
        ra = random.Random(5); rc = random.Random(5)
        a = D.act(p, st, lk, nb, {'k': 1}, {}, ra)
        c = B.feint_ctrl_act(pc, st, lk, nb, {'k': 1}, {}, rc, random.Random(99))
        assert a == c, (a, c)
        want = bh3.dodge(D.X, st, lk[0], lk[3], MA)
        assert c == want, (c, want)
        nb_ += 1
    # (c) career rng untouched: lockstep, eps > 0
    n = 0
    for i, (st, nb, cs, prev, run) in enumerate(sts[:400]):
        v = hive6.briefing(M, st, nb, None, P, hive6.M0)
        lk = (v, v['confident'], v['top'], hive3.guard_plan(M, st, v, P))
        pa = dict(type='as_feint', eps=0.3); pc = dict(type='feint_ctrl', eps=0.3)
        ra = random.Random(i); rc = random.Random(i)
        crng = random.Random(i + 7)
        D.act(pa, st, lk, nb, {'k': i % 3}, {}, ra)
        B.feint_ctrl_act(pc, st, lk, nb, {'k': i % 3}, {}, rc, crng)
        assert ra.getstate() == rc.getstate(), ('career rng state diverged at call', i)
        rk = random.Random(i); cnts = {}               # E2: the counting path changes neither move nor rng state
        mk = B.feint_ctrl_act(pc, st, lk, nb, {'k': i % 3}, {}, rk, random.Random(i + 7), cnts, 'hard')
        assert rk.getstate() == ra.getstate() and sum(cnts.values()) == 1, ('counts altered rng state at call', i)
        rp = random.Random(i); B.peek_branch(pa, st, lk, rp)
        assert rp.getstate() == random.Random(i).getstate(), ('peek_branch consumed rng at call', i)
        n += 1
    assert n >= 300
    # the betray branch must be distinguishable from the conditioning branch: over many crng seeds the cond branch
    # would not always return the betray move
    moved = set()
    for st, nb, cs, prev, run in stairs[:60]:
        lk = _stairs_lk(st, nb, MS); lk0 = (lk[0], (False, False, False), lk[2], lk[3])
        for sd in range(6):
            moved.add(B.feint_ctrl_act(dict(type='feint_ctrl', eps=0.0), st, lk0, nb, {'k': 1}, {}, random.Random(1),
                                       random.Random(sd)) != bh3.dodge(D.X, st, lk[0], lk[3], MA))
    assert True in moved, 'betray branch indistinguishable from conditioning here'
    # (d) conditioning branch ~ uniform over legal moves (plan=() and no confident guard: dodge is the identity)
    st0 = sts[40][0]; nb0 = sts[40][1]
    v = hive6.briefing(M, st0, nb0, None, P, hive6.M0)
    lk = (v, (False, False, False), v['top'], ())
    L = D.legal(v); assert len(L) >= 3, L
    pc = dict(type='feint_ctrl', eps=0.0); crng = random.Random(2024); rc = random.Random(1)
    cnt = {m: 0 for m in L}; alt_diff = 0; N = 2400
    for i in range(N):
        mv = B.feint_ctrl_act(pc, st0, lk, nb0, {'k': i}, {}, rc, crng)
        cnt[mv] += 1
        want = MA if i % 2 == 0 else MS
        if not (v['mask'] >> want) & 1:
            want = MS if want == MA else MA
        alt_diff += mv != want
    chi = sum((c - N / len(L)) ** 2 / (N / len(L)) for c in cnt.values())
    assert chi < 20, ('not uniform', cnt, chi)
    assert alt_diff > N // 4, alt_diff
    # E2 counts: no effect on moves or rng; counts record branches
    cn = {}
    r1 = B.play_career_mode('as_feint#9', 'feint_ctrl', hive6.M0, 'hard', 'casual', D, seed=777, nruns=3, detail=True)
    r2 = B.play_career_mode('as_feint#9', 'feint_ctrl', hive6.M0, 'hard', 'casual', D, seed=777, nruns=3, detail=True, counts=cn)
    assert r1 == r2
    ca = {}
    r3 = B.play_career_mode('as_feint#9', 'as_feint', hive6.M0, 'hard', 'casual', D, seed=777, nruns=3, detail=True)
    r4 = B.play_career_mode('as_feint#9', 'as_feint', hive6.M0, 'hard', 'casual', D, seed=777, nruns=3, detail=True, counts=ca)
    assert r3 == r4
    assert sum(cn.values()) > 0 and sum(ca.values()) > 0 and {k[1] for k in cn} <= {'eps', 'betray', 'cond'}


for _n, _f in (('T1 soft_n exhaustive 256 values vs per-counter reference', t1_soft_n),
               ('T2 PNB 32768 bits: counter 3 at ctx 4095 decays to 2; widths fit', t2_pnb),
               ('T3 fade timing exact state per run (scripted career)', t3_fade_timing),
               ('T4 dict forget all-full == fastown, all-none == on', t4_dict_equivalence),
               ('T5 feint_ctrl params / betray / rng untouched / uniform / counts', t5_feint_ctrl)):
    run_t(_n, _f)
assert not FAILS, FAILS

dt = time.time() - T0
print(f'PASS ({dt:.1f}s)')
assert dt < 120, dt
