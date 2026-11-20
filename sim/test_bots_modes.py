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

# easy: catch_prob == exact place-only (balance_hive3.risk)
import balance_hive3 as bh3
ne = 0
for st, nb, cs, prev, run in cand[:60]:
    v = hive6.briefing(M, st, nb, None, P, hive6.M0)
    plan = hive3.guard_plan(M, st, v, P)
    for m in D.legal(v):
        d = hive3.dest3(M, st['room'], m, st['opening'], P)
        assert abs(float(B.catch_prob(M, st, v, P, 'easy', None, m)) - bh3.risk(D.X, st, plan, d)) < 3e-4   # risk uses count/len, ours the exact pick%len counts
        ne += 1
print('ok 2d easy catch_prob == place-only risk on', ne, 'moves')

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

dt = time.time() - T0
print(f'PASS ({dt:.1f}s)')
assert dt < 60, dt
