"""Tests for sim/g2_target.py (G2 learned-target experiment, chunk G2a: rules shim + decoder; prereg runs/s23/g2-prereg.txt v2 A1-A3, v3 A10).
Run (from sim/, heavy: through safe-run):  uv run --no-project --with numpy --with pycryptodome python3 -I -m unittest test_g2 -v
The labeler tests (chunk G2b) live in test_g2_label.py.  No test reads corpus seeds 20261121 / 20261125 (asserted).

Pass list (one named test each):
  (1) test_1_act0_conf3_equals_g2off_300_careers_x_3_modes   forced (0,3) == G2off: state, nb, cs, every event key, escapes, NB trace
  (2) test_2_act_1_10_equals_choose_over_pos_k_reserved_grid  placed room == hive2.choose(pos, k-1, reserved), exhaustive (pos, k, reserved)
  (3) test_3_act_11_15_is_chase_never_raises
  (4) test_4_conf_below_thr_is_chase                         active iff conf >= thr (both thr values 2 and 1, conf == thr included)
  (5) test_5_stunned_g2_never_planned
  (6) test_6a/6b  A2: G1/G3 never borrow the new target; G2's M0 forecast stays borrowable
  (7) test_7a/7b  A3: hidden G2 follows iff r < P_TOP[conf], else its M0 plan with the same word; shown G2 fixed
  (8) test_8a..8d A10 stun: far target -> none; arrival -> stun; random placement -> none; fallback -> baseline exactly
"""
import os, sys, random, unittest, itertools
from fractions import Fraction
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import maps, data_r2 as D2, ref, hive, hive2, hive3, hive6, modes, bots_modes as B
import eval_r2 as R, eval_modes as EM, brain_p4 as BP
import g2_target as T
from hive3 import G1, G2, G3, GUARDS, PhaseMap
from modes import P_TOP

M, P = maps.HOUSE, hive3.DEFAULT
FADE = {'easy': 'none', 'medium': 'soft', 'hard': 'full'}           # fade v4
ORDERS, NRUNS = EM.ORDERS, EM.NRUNS
TYPES = ('aware', 'noisy_habit', 'mixture', 'habitual', 'rusher', 'safe', 'random', 'table', 'timer', 'as_feint')
NR = len(M.REACH)
_CH = []


def chips():
    if not _CH:
        _CH.append(R.chipset('C3', 2))
    return _CH[0]


def mkbrain():
    """FULL G1/G3 chips, G2 chip OFF (M0 notebook view kept) = the 'G2off' baseline."""
    return BP.ChipsP4(chips(), off={1})


def mode_list(i):
    o = ORDERS[i % 6]
    return [o[r % 3] for r in range(NRUNS)]


def play(cid, t, ml, provider, **kw):
    seed = D2.career_seed(cid)
    assert seed not in T.FORBIDDEN_CORPORA
    return T.play_career_g2(cid, t, kw.pop('brain', None) or mkbrain(), ml, kw.pop('kind', 'casual'), D2, seed=seed, nruns=NRUNS, nbmode='mode',
                            forget=dict(FADE), provider=provider, **kw)


_STATES = {}


def states(n, every, offset=0):
    """Live pre-move states from FULL-G1/G3 careers (G2 = action 0): dicts(st, nb, cs, brain, mode, shown, move, seed)."""
    key = (n, every, offset)
    if key in _STATES:
        return _STATES[key]
    out = []
    for j in range(n):
        t = TYPES[(j + offset) % len(TYPES)]
        cid = f'{t}#{(j + offset) * 3 + 1}'
        ctr = [0]; cur = {}

        def on_row(s):
            cur['snap'] = dict(st=s['st'], nb=s['nb'], cs=s['cs'], brain=s['brain'], mode=s['mode'], shown=s['shown']) if ctr[0] % every == 0 else None
            ctr[0] += 1

        def on_step(i):
            if cur.get('snap') is not None:
                sn = cur['snap']; sn['seed'] = i['seed']; sn['move'] = i['move']; out.append(sn)

        play(cid, t, mode_list(j), None, on_row=on_row, on_step=on_step)
    _STATES[key] = out
    return out


def grid_states(alert=0):
    """Exhaustive guard-position grid: 10^3 triples on a fresh run (M0 view, empty notebook)."""
    base = dict(hive6.new_run(M), alert=alert)
    return [dict(base, pos=(a, b, c)) for a in range(NR) for b in range(NR) for c in range(NR)]


def m0_view(st):
    return hive6.briefing(M, st, hive6.new_nb(), None, P, hive6.M0)


def legal(view):
    return [m for m in range(4) if (view['mask'] >> m) & 1]


def cmp_ev(a, b):
    """FULL event identity: same keys, same values (an inactive action adds no key)."""
    assert set(a) == set(b), (set(a) ^ set(b))
    for k in a:
        assert a[k] == b[k], k


def mklearned(act=0, conf=3):
    """The real learned-brain path: ChipsG2L (G1/G3 FULL chips, G2 slot = a stub chip emitting the packed word) read through T.learned."""
    word = act | (conf << 4)
    return T.ChipsG2L(chips(), lambda bits, w=word: w)


def trained(st, gs, times=1, move=0):
    """Fresh notebooks, guards gs trained `times` times on `move` from st's history/room."""
    nb = list(hive6.new_nb())
    for g in gs:
        for _ in range(times):
            nb[g] = ref.learn(nb[g], hive.CTX[g](st['hist'], st['room']), move)
    return tuple(nb)


def reserved_before_g2(ev, shown):
    """Rooms taken before G2 plans (independent of g2_target): G1's step, and a shown (fixed) G3's room.  None when G2 is itself the shown guard."""
    if shown == G2:
        return None
    r = {e[1] for e in ev['plan'] if e[0] == G1}
    if shown == G3:
        r |= {e[1] for e in ev['plan'] if e[0] == G3}
    return r


# ------------------------------------------------------------------ (1) identity
def run_identity(ids, kind, brain_f, provider):
    nsteps = 0; modes_seen = {'easy': 0, 'medium': 0, 'hard': 0}
    for j, (cid, t) in enumerate(ids):
        ml = mode_list(j)
        b2 = mkbrain()                                              # reference side: plain G2off brain (off={1}), NOT the learned brain

        def on_step(i, b=b2):
            nonlocal nsteps
            nsteps += 1
            modes_seen[i['mode']] += 1
            r = modes.resolve(M, i['st0'], i['nb0'], i['cs0'], i['move'], i['seed'], P, b, i['mode'], i['shown'])
            assert r[0] == i['st'] and r[1] == i['nb'] and r[2] == i['cs'], ('state/nb/cs', cid)
            cmp_ev(r[3], i['ev'])

        tr1, tr2 = [], []
        r1 = play(cid, t, ml, provider, brain=brain_f(), kind=kind, detail=True, trace=tr1, on_step=on_step)
        r2 = B.play_career_mode(cid, t, b2, ml, kind, D2, seed=D2.career_seed(cid), nruns=NRUNS, nbmode='mode', forget=dict(FADE), detail=True, trace=tr2)
        assert r1 == r2 and tr1 == tr2, (cid, kind)
    return nsteps, modes_seen


class G2a(unittest.TestCase):

    # (1) -------------------------------------------------------------
    def test_1_act0_conf3_equals_g2off_300_careers_x_3_modes(self):
        ids = [(f'{TYPES[j % len(TYPES)]}#{j * 5 + 2}', TYPES[j % len(TYPES)]) for j in range(300)]
        # through the REAL learned-brain path: ChipsG2L + packed word 0|3<<4 + T.learned vs a plain off={1} brain, FULL events compared
        n, seen = run_identity(ids, 'casual', lambda: mklearned(0, 3), T.learned)
        self.assertTrue(all(v > 1000 for v in seen.values()), seen)          # every mode really exercised
        for act, conf in ((11, 3), (13, 3), (15, 2), (3, 0)):                # packed invalid / below-threshold words are chase too
            run_identity(ids[:8], 'casual', lambda a=act, c=conf: mklearned(a, c), T.learned)
        sp = [(f'habitual#{40 + j}', t) for j, t in enumerate(('strong', 'mode_feinter', 'strong', 'mode_feinter'))]
        run_identity(sp, 'casual', lambda: mklearned(0, 3), T.learned)
        run_identity([(f'aware#{60 + j}', 'aware') for j in range(3)], 'scripter', lambda: mklearned(0, 3), T.learned)
        run_identity(ids[:33], 'casual', mkbrain, T.forced(0, 3))           # the plain-brain forced path and
        run_identity(ids[:33], 'casual', mkbrain, None)                      # no provider at all
        # discrimination: a real target action must change careers (else the identity above proves nothing)
        ndiff = 0
        for j, (cid, t) in enumerate(ids[:20]):
            a = play(cid, t, mode_list(j), T.learned, brain=mklearned(4, 3), detail=True)
            b = play(cid, t, mode_list(j), None, detail=True)
            ndiff += a != b
        self.assertGreaterEqual(ndiff, 5, 'a real target barely changes careers: identity would be vacuous')
        print(f'\n   (1) identity steps {n} modes {seen} target-changes {ndiff}/20')

    # (2) -------------------------------------------------------------
    def test_2_act_1_10_equals_choose_over_pos_k_reserved_grid(self):
        base = hive6.new_run(M); view = m0_view(base)
        pm = PhaseMap(M, 0, P)
        T0 = view['T']; c0 = (False, False, False)                         # M0 view silent: only the target decides G2
        n = nres = 0
        for p2 in range(NR):
            for k in range(1, 11):
                for r1 in [None] + list(range(NR)):                       # G1's room reserved before G2 plans
                    for r3 in [None] + list(range(NR)):                   # G3 fixed (medium shown guard) also reserved before G2
                        fixed = {}
                        if r1 is not None:
                            fixed[G1] = r1
                        if r3 is not None:
                            fixed[G3] = r3
                        st = dict(base, pos=(0, p2, 0))
                        reserved = set(fixed.values())
                        if r1 is None:                                    # G1 not fixed: it plans first (own default target) and reserves its step
                            reserved.add(hive2.choose(pm, 0, hive2.default_target(pm, st, G1), reserved))
                        out = T.coordinate7(pm, st, T0, c0, k - 1, fixed)
                        g2 = [e for e in out if e[0] == G2][0]
                        want = hive2.choose(pm, p2, k - 1, reserved)         # exactly choose(), also when room k-1 itself is reserved
                        nres += (k - 1) in reserved
                        self.assertEqual(g2[1], want, (p2, k, fixed))
                        n += 1
        self.assertEqual(n, NR * 10 * 11 * 11)
        # placed room through the real resolve7 (easy): non-random placement == choose(pos, k-1, reserved by G1's planned room)
        rnd = random.Random(2); npl = 0
        for st in grid_states():
            if rnd.random() > 0.15:
                continue
            view = m0_view(st)
            for k in range(1, 11):
                mv = rnd.choice(legal(view))
                ev = T.resolve7(M, st, hive6.new_nb(), None, mv, rnd.getrandbits(256), P, hive6.M0, 'easy', None, (k, 3))[3]
                room, rand = ev['pos'][G2]
                g1room = [e for e in ev['plan'] if e[0] == G1][0][1]
                want = hive2.choose(pm, st['pos'][G2], k - 1, {g1room})
                self.assertEqual([e[1] for e in ev['plan'] if e[0] == G2], [want])        # planned room, every case incl. reserved target
                if not rand:
                    self.assertEqual(room, want); npl += 1
                self.assertTrue(ev['g2']['follows'])
        self.assertGreater(nres, 100); self.assertGreater(npl, 500)
        print(f'\n   (2) grid cases {n}, target-reserved fallbacks {nres}, placed-room checks {npl}')

    def test_2b_target_chosen_room_is_reserved_for_later_guards(self):
        """A guard that still has a free option never plans into a room an earlier guard (incl. G2 stepping to its target) already took."""
        n = 0
        for st in grid_states():
            view = m0_view(st)
            for k in range(1, 11):
                o = T.plan_rolled(M, st, view, P, 'easy', None, {}, T.target_of(M, st, view, (k, 3)), 3)
                taken = []
                for e in o['plan']:
                    if e[0] in GUARDS:
                        free = [x for x in M.REACH[st['pos'][e[0]]] if x not in taken]
                        if free:
                            self.assertNotIn(e[1], taken, ('reservation broken', st['pos'], k, o['plan']))
                        taken.append(e[1])
                n += 1
        self.assertGreater(n, 9000)
        print(f'\n   (2b) reservation grid {n}')

    def test_2c_reviewer_reserved_target_placed_by_choose(self):
        """r82 #2: Easy, positions (1,0,0), empty notebooks, act (4,3): G1 reserves room 3; G2 (at 0) must step choose(0, 3, {3}) = 1, not stay on its M0 default."""
        st = dict(hive6.new_run(M), pos=(1, 0, 0)); nb = hive6.new_nb(); view = m0_view(st); pm = PhaseMap(M, 0, P)
        want = hive2.choose(pm, 0, 3, {3})
        self.assertEqual(want, 1)
        rnd = random.Random(1); nonrand = 0
        for _ in range(60):
            ev = T.resolve7(M, st, nb, None, legal(view)[0], rnd.getrandbits(256), P, hive6.M0, 'easy', None, (4, 3))[3]
            self.assertEqual([e[1] for e in ev['plan'] if e[0] == G1], [3])
            self.assertEqual([e[1] for e in ev['plan'] if e[0] == G2], [want])
            if not ev['pos'][G2][1]:
                self.assertEqual(ev['pos'][G2][0], want); nonrand += 1
        self.assertGreater(nonrand, 10)

    # (3) -------------------------------------------------------------
    def test_3_act_11_15_is_chase_never_raises(self):
        rnd = random.Random(3); n = 0
        for st in grid_states():
            if rnd.random() > 0.2:
                continue
            nb = hive6.new_nb(); view = hive6.briefing(M, st, nb, None, P, hive6.M0)
            for act in range(11, 16):
                for conf in range(4):
                    self.assertIsNone(T.target_of(M, st, view, (act, conf)))
                    for mode in modes.MODES:
                        mv = rnd.choice(legal(view)); sd = rnd.getrandbits(256)
                        shown = modes.shown_guard(st, mode, 7, 0, None)
                        a = T.resolve7(M, st, nb, None, mv, sd, P, hive6.M0, mode, shown, (act, conf))
                        b = modes.resolve(M, st, nb, None, mv, sd, P, hive6.M0, mode, shown)
                        self.assertTrue(a[0] == b[0] and a[1] == b[1] and a[2] == b[2])
                        cmp_ev(b[3], a[3])
                        n += 1
        self.assertGreater(n, 5000)
        print(f'\n   (3) invalid-action resolves {n}')

    # (4) -------------------------------------------------------------
    def test_4_conf_below_thr_is_chase(self):
        n_act = n_inact = n_eq = 0
        for alert in (0, 2):                                              # thr = 2 at alert 0, thr = 1 at alert >= 2 (brain_m3l.thr_for)
            for st in random.Random(4).sample(grid_states(alert), 120):
                view = m0_view(st)
                self.assertEqual(view['thr'], 2 if alert == 0 else 1)
                m0plan = hive3.guard_plan(M, st, view, P)
                for k in range(1, 11):
                    for conf in range(4):
                        g2t = T.target_of(M, st, view, (k, conf))
                        if conf >= view['thr']:
                            self.assertEqual(g2t, k - 1, (alert, k, conf)); n_act += 1; n_eq += conf == view['thr']
                        else:
                            self.assertIsNone(g2t, (alert, k, conf)); n_inact += 1
                            o = T.plan_rolled(M, st, view, P, 'easy', None, {}, g2t, conf)
                            self.assertEqual(o['plan'], m0plan)
        self.assertTrue(n_act > 500 and n_inact > 500 and n_eq > 200)
        print(f'\n   (4) active {n_act} (conf == thr: {n_eq}) inactive {n_inact}')

    # (5) -------------------------------------------------------------
    def test_5_stunned_g2_never_planned(self):
        n = 0
        for st0 in random.Random(5).sample(grid_states(), 100):
            st = dict(st0, stun=(False, True, False))
            nb = hive6.new_nb(); view = hive6.briefing(M, st, nb, None, P, hive6.M0)
            for k in range(16):
                g2t = T.target_of(M, st, view, (k, 3))
                self.assertIsNone(g2t)
                for mode in modes.MODES:
                    o = T.plan_rolled(M, st, view, P, mode, None, {g: 0 for g in GUARDS}, g2t, 3)
                    self.assertTrue(all(e[0] != G2 for e in o['plan']))
                    ev = T.resolve7(M, st, nb, None, legal(view)[0], 12345 + k, P, hive6.M0, mode, None, (k, 3))[3]
                    self.assertTrue(all(e[0] != G2 for e in ev['plan'])); self.assertNotIn(G2, ev['pos'])
                    n += 1
        # same on chip states: stunned G2 (forced) stays out
        for s in states(6, 5):
            st = dict(s['st'], stun=(False, True, False))
            view = hive6.briefing(M, st, s['nb'], s['cs'], P, s['brain'])
            self.assertIsNone(T.target_of(M, st, view, (5, 3)))
        print(f'\n   (5) stunned plans checked {n}')

    # (6) -------------------------------------------------------------
    def test_6a_g1_g3_never_borrow_the_new_target(self):
        """Grid, M0 G2 silent: any G1/G3 target must be its own forecast or the default patrol -- never the G2 target (a leak would borrow it)."""
        n = n_disc = 0
        for st in grid_states():
            view = m0_view(st); pm = PhaseMap(M, 0, P)
            Tm, cm = view['T'], view['confident']
            self.assertFalse(cm[G2])
            for k in range(1, 11):
                out = T.coordinate7(pm, st, Tm, cm, k - 1)
                for e in out:
                    if e[0] not in (G1, G3):
                        continue
                    g, nxt, tgt, src = e
                    n += 1
                    self.assertTrue(src is None or src == g, ('G2 target borrowed', st['pos'], k, e))
                    self.assertEqual(tgt, hive2.default_target(pm, st, g) if src is None else Tm[g])
                    n_disc += (k - 1) in pm.REACH[st['pos'][g]] and (k - 1) != tgt
        self.assertGreater(n_disc, 5000, 'not discriminating: need cases where the target is in reach but not the default')
        print(f'\n   (6a) G1/G3 entries {n}, discriminating {n_disc}')

    def test_6b_g2_m0_forecast_stays_borrowable(self):
        n = ndiff = 0
        for p1, p2, p3 in itertools.product(range(NR), repeat=3):
            st = dict(hive6.new_run(M), pos=(p1, p2, p3)); pm = PhaseMap(M, 0, P)
            for f in range(NR):                                          # G2's M0 forecast room
                Tm = (0, f, 0); cm = (False, True, False)
                for t in (0, 3, 9):                                       # the new target
                    if t == f:
                        continue
                    out = {e[0]: e for e in T.coordinate7(pm, st, Tm, cm, t)}
                    for g in (G1, G3):
                        if g not in out:
                            continue
                        _, nxt, tgt, src = out[g]
                        reserved = {out[h][1] for h in out if out[h][0] < g} if g == G3 else set()
                        free_forecast = f in pm.REACH[st['pos'][g]] and f not in reserved
                        if free_forecast:                                # no own forecast -> must borrow G2's M0 forecast f, not t
                            self.assertEqual((src, tgt), (G2, f), (st['pos'], f, t, g)); n += 1
                        else:
                            self.assertNotEqual(src, G2)
                        ndiff += src == G2 and tgt != t
        self.assertGreater(n, 1000); self.assertGreater(ndiff, 1000)
        print(f'\n   (6b) M0-forecast borrows {n}')

    def test_6c_reviewer_borrowers_see_rolled_m0_forecast_on_a_hit(self):
        """r82 #3: Hard, positions (0,0,0), alert 2, only G2's notebook trained once on move 0 (M0 conf 1): at word 32768 baseline G1 borrows the ROLLED
        M0 room; with act (1,3) (a hit) G1 must still borrow exactly that, not the pre-roll room."""
        st = dict(hive6.new_run(M), pos=(0, 0, 0), alert=2); nb = trained(st, [G2], 1, 0)
        view = hive6.briefing(M, st, nb, None, P, hive6.M0)
        self.assertTrue(view['confident'][G2] and view['conf'][G2] == 1)
        g2t = T.target_of(M, st, view, (1, 3)); self.assertEqual(g2t, 0)
        words = {G1: 0, G2: 32768, G3: 0}
        base = T.plan_rolled(M, st, view, P, 'hard', None, words, None)
        hit = T.plan_rolled(M, st, view, P, 'hard', None, words, g2t, 3)
        self.assertTrue(hit['follows'])
        g1 = lambda o: [e for e in o['plan'] if e[0] == G1]
        self.assertEqual(g1(hit), g1(base))
        self.assertEqual(hit['T_final'][G2], base['T_final'][G2])
        # sweep: for every hit word, G1 (plans before G2) is exactly the act-0 G1, whatever the roll
        n = 0
        for alert in (0, 2):
            for st in random.Random(6).sample(grid_states(alert), 60):
                for gs in ([G2], [G1, G2, G3]):
                    nb = trained(st, gs, 1, 0)
                    view = hive6.briefing(M, st, nb, None, P, hive6.M0)
                    for mode, shown in (('hard', None), ('medium', None)):
                        for k in (1, 5, 9):
                            g2t = T.target_of(M, st, view, (k, 3))
                            if g2t is None:
                                continue
                            for r in (0, 32767, 32768, 49151, 49152, 58981):
                                w = {G1: r, G2: r, G3: r}
                                b0 = T.plan_rolled(M, st, view, P, mode, shown, w, None); h = T.plan_rolled(M, st, view, P, mode, shown, w, g2t, 3)
                                if shown is not None:
                                    continue                                # a shown guard's fixed room comes from the (target-influenced) pre-roll pass, by design
                                self.assertEqual(g1(h), g1(b0), (alert, mode, shown, k, r)); n += 1
        self.assertGreater(n, 1000)

    # (7) -------------------------------------------------------------
    def test_7a_hidden_g2_follows_iff_roll_below_ptop(self):
        """Hit (r < P_TOP[conf]) follows; a miss is the WHOLE act-0 result with the same words (plan, p1, rolls, tops, T/conf for stun) -- compared in EVERY case."""
        n_hit = n_miss = 0
        pool = [(s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']) for s in states(14, 3)]
        for alert in (0, 2):                                                # alert 2: thr 1, so conf-1 targets / forecasts are live
            for st in random.Random(7).sample(grid_states(alert), 40):
                for gs in ([], [G2], [G1, G2, G3]):
                    nbx = trained(st, gs, 1, 0)
                    for mode, shown in (('hard', None), ('medium', None), ('medium', G1), ('medium', G3)):
                        pool.append((st, nbx, None, hive6.M0, mode, shown))
        rnd = random.Random(70)
        for st, nb, cs, brain, mode, shown in pool:
            if mode == 'easy' or G2 not in B.hidden_guards(mode, shown):
                continue
            view = hive6.briefing(M, st, nb, cs, P, brain)
            for k in (3, 5, 8):
                for c in (1, 2, 3):
                    g2t = T.target_of(M, st, view, (k, c))
                    if g2t is None:
                        continue
                    for r in (0, P_TOP[c] - 1, P_TOP[c], P_TOP[c] + 1, 65535):
                        words = {G1: rnd.choice((0, 65535)), G2: r, G3: rnd.choice((0, 65535))}
                        o = T.plan_rolled(M, st, view, P, mode, shown, words, g2t, c)
                        base = T.plan_rolled(M, st, view, P, mode, shown, words, None, c)
                        self.assertEqual(o['follows'], r < P_TOP[c], (mode, shown, c, r))
                        if r < P_TOP[c]:
                            n_hit += 1
                            if shown not in (None, G2):                    # a shown guard is the act-0 one in the hit branch too (new rule)
                                pick = lambda x: [e for e in x['plan'] if e[0] == shown]
                                self.assertEqual(pick(o), pick(base), ('shown guard must be act-0', mode, shown, c, r))
                        else:
                            self.assertEqual(o, dict(base, follows=False), ('miss must equal the act-0 result', mode, shown, c, r)); n_miss += 1
        self.assertTrue(n_hit >= 1000 and n_miss >= 1000, (n_hit, n_miss))
        # seed path: resolve7 reads hide_roll(seed, G2); a miss is modes.resolve exactly (state, nb, cs, events minus the g2 key)
        rnd = random.Random(5); nfol = nmiss = 0
        for s in states(14, 3):
            st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
            view = hive6.briefing(M, st, nb, cs, P, brain)
            g2t = T.target_of(M, st, view, (6, 3))
            if g2t is None or mode == 'easy' or G2 not in B.hidden_guards(mode, shown):
                continue
            for _ in range(8):
                sd = rnd.getrandbits(256)
                a = T.resolve7(M, st, nb, cs, s['move'], sd, P, brain, mode, shown, (6, 3))
                r = modes.hide_roll(sd, G2)
                self.assertEqual(a[3]['g2']['follows'], r < P_TOP[3])
                if r < P_TOP[3]:
                    nfol += 1
                else:
                    b = modes.resolve(M, st, nb, cs, s['move'], sd, P, brain, mode, shown)
                    self.assertTrue(a[0] == b[0] and a[1] == b[1] and a[2] == b[2])
                    self.assertEqual({k: v for k, v in a[3].items() if k != 'g2'}, b[3]); nmiss += 1
        self.assertTrue(nfol > 20 and nmiss > 10, (nfol, nmiss))
        print(f'\n   (7a) hit {n_hit} miss==act0 {n_miss}; seed path follow {nfol} miss {nmiss}')

    def test_7c_reviewer_medium_g3_shown_miss_is_act0_plan(self):
        """r82 #1: positions (0,0,0), empty notebooks, Medium with G3 shown, act (3,3), hide word 61100: a miss must leave G2 (and the fixed shown G3) as at act 0."""
        st = hive6.new_run(M); st = dict(st, pos=(0, 0, 0)); nb = hive6.new_nb()
        view = hive6.briefing(M, st, nb, None, P, hive6.M0)
        g2t = T.target_of(M, st, view, (3, 3)); self.assertEqual(g2t, 2)
        words = {G1: 0, G2: 61100, G3: 0}
        o = T.plan_rolled(M, st, view, P, 'medium', G3, words, g2t, 3)
        base = T.plan_rolled(M, st, view, P, 'medium', G3, words, None, 3)
        self.assertFalse(o['follows'])
        self.assertEqual([e[1] for e in base['plan'] if e[0] == G2], [0])
        self.assertEqual(o['plan'], base['plan'])
        # and through resolve7 on seeds whose G2 word is 61100-like (>= P_TOP[3]): placement equals modes.resolve's
        rnd = random.Random(3); n = 0
        while n < 20:
            sd = rnd.getrandbits(256)
            if modes.hide_roll(sd, G2) < P_TOP[3]:
                continue
            a = T.resolve7(M, st, nb, None, 0, sd, P, hive6.M0, 'medium', G3, (3, 3)); b = modes.resolve(M, st, nb, None, 0, sd, P, hive6.M0, 'medium', G3)
            self.assertEqual(a[3]['pos'], b[3]['pos']); n += 1

    def test_7b_shown_g2_target_is_fixed(self):
        n = 0
        for s in states(14, 3):
            st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
            if mode != 'medium' or shown != G2:
                continue
            view = hive6.briefing(M, st, nb, cs, P, brain)
            for k in (3, 5, 8):
                for c in (2, 3):
                    g2t = T.target_of(M, st, view, (k, c))
                    if g2t is None:
                        continue
                    w0 = {g: 0 for g in GUARDS}
                    base = T.plan_rolled(M, st, view, P, mode, shown, w0, g2t, c)
                    if not base['follows']:
                        continue
                    for r in (0, P_TOP[c] - 1, P_TOP[c], 65535):         # a shown guard reads no hide word at all
                        o = T.plan_rolled(M, st, view, P, mode, shown, {**w0, G2: r}, g2t, c)
                        self.assertTrue(o['follows'] and o['plan'] == base['plan'] and G2 not in o['rolls'])
                    n += 1
        self.assertGreaterEqual(n, 3)
        print(f'\n   (7b) shown-G2 cases {n}')

    def test_7b2_reviewer_shown_g2_is_not_replanned_by_a_hidden_teammate_roll(self):
        """r84 #2: positions (0,0,0), alert 2, G1's notebook trained once on move 0, Medium with G2 shown, act (2,3): G1 hidden, word 65535 (rolls to its
        second prediction).  G2 stays fixed at its pre-roll step (room 0); it must not re-plan around G1's rolled room."""
        st = dict(hive6.new_run(M), pos=(0, 0, 0), alert=2); nb = trained(st, [G1], 1, 0)
        view = hive6.briefing(M, st, nb, None, P, hive6.M0); pm = PhaseMap(M, 0, P)
        self.assertTrue(view['confident'][G1] and not view['confident'][G2])
        g2t = T.target_of(M, st, view, (2, 3)); self.assertEqual(g2t, 1)
        pre = {e[0]: e for e in T.coordinate7(pm, st, view['T'], view['confident'], g2t)}
        want = hive2.choose(pm, 0, 1, {pre[G1][1]})
        self.assertEqual(want, 0)
        rooms = set()
        for w1 in (0, 32767, 32768, 65535):
            o = T.plan_rolled(M, st, view, P, 'medium', G2, {G1: w1, G2: 0, G3: 0}, g2t, 3)
            rooms.add(tuple(e[1] for e in o['plan'] if e[0] == G2))
            self.assertEqual([e[1] for e in o['plan'] if e[0] == G2], [want], w1)
        # discrimination: G1's rolled room really differs from its pre-roll room at word 65535
        o = T.plan_rolled(M, st, view, P, 'medium', G2, {G1: 65535, G2: 0, G3: 0}, g2t, 3)
        self.assertNotEqual([e[1] for e in o['plan'] if e[0] == G1], [pre[G1][1]])

    def test_7d_reviewer_shown_arrow_scripter_and_resolution_agree_in_hit_and_miss(self):
        """r84 #1: Medium, G3 shown, positions (0,0,0), empty notebooks, act (3,3), move 0: the shown G3 arrow == its resolved planned room on a hit AND on a miss
        (both = the act-0 room); the scripter's odds for G3 equal the exact average over outcomes()."""
        st = dict(hive6.new_run(M), pos=(0, 0, 0)); nb = hive6.new_nb(); brain = hive6.M0
        view = hive6.briefing(M, st, nb, None, P, brain); g2 = (3, 3)
        act0 = modes.plan_mode(M, st, view, P, 'medium', G3, 12345)
        want = [e for e in act0['plan'] if e[0] == G3][0]
        casual = T.look7('casual', M, st, nb, None, P, brain, 'medium', G3, g2)[3]
        arrow = [e for e in casual if e[0] == G3][0]
        self.assertEqual(arrow, want)
        rnd = random.Random(84); seen = set()
        while len(seen) < 2:
            sd = rnd.getrandbits(256)
            hit = modes.hide_roll(sd, G2) < P_TOP[3]
            if hit in seen:
                continue
            seen.add(hit)
            ev = T.resolve7(M, st, nb, None, 0, sd, P, brain, 'medium', G3, g2)[3]
            self.assertEqual(ev['g2']['follows'], hit)
            self.assertEqual([e for e in ev['plan'] if e[0] == G3][0], arrow, ('hit' if hit else 'miss'))
        # scripter: shown G3's entry is deterministic in every outcome, and its odds equal the outcomes() average
        sc = T.look7('scripter', M, st, nb, None, P, brain, 'medium', G3, g2)[3]
        g3s = [e for e in sc if e[0] == G3][0]
        outs = T.outcomes(M, st, view, P, 'medium', G3, T.target_of(M, st, view, g2), 3)
        self.assertGreater(len(outs), 1)
        for x in range(NR):
            avg = sum(w * B.p_end([e for e in o['plan'] if e[0] == G3][0], x) for w, o in outs)
            self.assertEqual(B.p_end(g3s, x), avg, x)
        # sweep: any shown guard (G1/G3), any target, grid states: arrow == planned room in every outcome
        n = 0
        for st in random.Random(9).sample(grid_states(), 40):
            view = m0_view(st)
            for shown in (G1, G3):
                for k in (1, 4, 8):
                    g2t = T.target_of(M, st, view, (k, 3))
                    casual = T.look7('casual', M, st, hive6.new_nb(), None, P, hive6.M0, 'medium', shown, (k, 3))[3]
                    arrow = [e for e in casual if e[0] == shown][0]
                    for w, o in T.outcomes(M, st, view, P, 'medium', shown, g2t, 3):
                        self.assertEqual([e for e in o['plan'] if e[0] == shown][0], arrow); n += 1
        self.assertGreater(n, 200)

    def test_7e_reviewer_hidden_g2_scripter_weights_and_pinned_displayed_odds(self):
        """r85: empty notebooks, Medium, G3 shown, positions (0,0,1), act (3,3): G2 plans room 2 on a hit, 0 on a miss.  outcomes() weights = P_TOP[3] / rest;
        the scripter's displayed G2 odds use those weights (existing marginal approximation, pinned: 20.4331% for room 0 vs 20.5007% exact)."""
        st = dict(hive6.new_run(M), pos=(0, 0, 1)); nb = hive6.new_nb(); br = hive6.M0
        view = hive6.briefing(M, st, nb, None, P, br); g2 = (3, 3); g2t = T.target_of(M, st, view, g2)
        outs = T.outcomes(M, st, view, P, 'medium', G3, g2t, 3)
        g2room = lambda o: [e[1] for e in o['plan'] if e[0] == G2]
        self.assertEqual(len(outs), 2)
        (wh, oh), (wm, om) = outs
        self.assertTrue(oh['follows'] and not om['follows'])
        self.assertEqual((g2room(oh), g2room(om)), ([2], [0]))
        self.assertEqual((wh, wm), (Fraction(P_TOP[3], 65536), Fraction(65536 - P_TOP[3], 65536)))
        sc = T.look7('scripter', M, st, nb, None, P, br, 'medium', G3, g2)[3]
        e = [x for x in sc if x[0] == G2][0]
        exact = sum(w * B.p_end([x for x in o['plan'] if x[0] == G2][0], 0) for w, o in outs)
        self.assertEqual(float(exact), 0.20500722248107195)                                  # 20.5007%
        self.assertEqual(B.p_end(e, 0), Fraction(54849595, 268435456))                       # displayed 20.4331% (existing approximation)
        self.assertEqual(round(float(B.p_end(e, 0)) * 100, 4), 20.4331)
        # room 2 odds sit between the all-hit and mixed values: the miss weight really moved mass (first-outcome-gets-100% would give a different value)
        self.assertGreater(B.p_end(e, 2), Fraction(0)); self.assertNotEqual(B.p_end(e, 0), B.p_end(oh['plan'][1], 0))

    # (8) -------------------------------------------------------------
    _stun_cache = []

    @classmethod
    def stun_samples(cls):
        """(ev, view, g2t, p2, shown) for random moves/seeds after every target action on grid states + chip states (medium/hard included)."""
        if cls._stun_cache:
            return cls._stun_cache
        rnd = random.Random(31)
        pool = [(st, hive6.new_nb(), None, hive6.M0, 'easy', None) for st in rnd.sample(grid_states(), 250)] + \
               [(s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']) for s in states(12, 3)]
        for st, nb, cs, brain, mode, shown in pool:
            view = hive6.briefing(M, st, nb, cs, P, brain)
            for k in range(1, 11):
                g2t = T.target_of(M, st, view, (k, 3))
                if g2t is None:
                    continue
                for _ in range(10):
                    ev = T.resolve7(M, st, nb, cs, rnd.choice(legal(view)), rnd.getrandbits(256), P, brain, mode, shown, (k, 3))[3]
                    if G2 in ev['pos']:
                        cls._stun_cache.append((ev, view, g2t, st['pos'][G2], shown))
        return cls._stun_cache

    def test_8a_far_target_transit_no_stun(self):
        n = 0
        for ev, view, g2t, p2, shown in self.stun_samples():
            if ev['g2']['follows'] and g2t not in M.REACH[p2]:
                room, rand = ev['pos'][G2]
                self.assertNotEqual(room, g2t, 'one step cannot reach a target outside REACH')
                self.assertFalse(ev['stunned'][G2], ('transit turn stunned', g2t, p2)); n += 1
        self.assertGreater(n, 1000)
        print(f'\n   (8a) transit turns {n}')

    def test_8b_target_reached_without_catch_stuns(self):
        n = 0
        for ev, view, g2t, p2, shown in self.stun_samples():
            room, rand = ev['pos'][G2]
            if ev['g2']['follows'] and room == g2t and not rand and not ev['caught'] and ev['dest'] != g2t:
                res = reserved_before_g2(ev, shown)
                if res is not None and g2t in res:
                    continue                                              # diverted (stay edge): see 8e
                self.assertTrue(ev['stunned'][G2], ('arrival must stun', g2t)); n += 1
        self.assertGreater(n, 100)
        print(f'\n   (8b) arrival stuns {n}')

    def test_8c_random_placement_no_stun(self):
        n = 0
        for ev, view, g2t, p2, shown in self.stun_samples():
            room, rand = ev['pos'][G2]
            if ev['g2']['follows'] and rand and room == g2t:
                self.assertFalse(ev['stunned'][G2], 'random placement stunned'); n += 1
        self.assertGreater(n, 20)
        print(f'\n   (8c) random-on-target {n}')

    def test_8d_fallback_is_baseline_stun_exactly(self):
        n = 0
        for ev, view, g2t, p2, shown in self.stun_samples():
            if ev['g2']['follows']:
                continue                                                 # (a miss is the only fallback now: the target is never dropped for being reserved)
            base = bool(P['stun'] and view['confident'][G2] and G2 in ev['pos'] and not ev['pos'][G2][1] and ev['pos'][G2][0] == ev['T_final'][G2]
                        and not ev['caught'] and ev['dest'] != ev['T_final'][G2])
            self.assertEqual(ev['stunned'][G2], base, ev['mode']); n += 1
        self.assertGreater(n, 200)
        print(f'\n   (8d) fallback turns {n}')

    def test_8e_reserved_target_turn_is_diverted_never_stunned(self):
        n = 0
        for ev, view, g2t, p2, shown in self.stun_samples():
            res = reserved_before_g2(ev, shown)
            if ev['g2']['follows'] and res is not None and g2t in res:
                self.assertFalse(ev['stunned'][G2], ('reservation-diverted turn stunned', g2t)); n += 1
        self.assertGreater(n, 100)
        # r82 #2b: positions (4,0,1), notebooks trained 10x on move 0, act (3,3), prisoner move 3, seed = first Random(97).getrandbits(256)
        st = dict(hive6.new_run(M), pos=(4, 0, 1)); nb = trained(st, GUARDS, 10, 0)
        ev = T.resolve7(M, st, nb, None, 3, random.Random(97).getrandbits(256), P, hive6.M0, 'easy', None, (3, 3))[3]
        pm = PhaseMap(M, 0, P)
        self.assertEqual([e[1] for e in ev['plan'] if e[0] == G1], [2])                      # G1 reserved the target room
        self.assertEqual([e[1] for e in ev['plan'] if e[0] == G2], [hive2.choose(pm, 0, 2, {2})])
        self.assertFalse(ev['stunned'][G2], 'diverted turn must not stun')
        print(f'\n   (8e) diverted samples {n}')

    def test_8f_team_catch_veto_no_g2_stun(self):
        """r82 #5: Easy, empty notebooks, positions (0,0,0), act (1,3), move 0, seed from the review: G1 catches while G2 arrives non-randomly on its target."""
        st = dict(hive6.new_run(M), pos=(0, 0, 0)); nb = hive6.new_nb()
        sd = 0xad38835eddd6ff552fa73207237751aa4462ebfc5f915ef09cfbac6e7687a66e
        ev = T.resolve7(M, st, nb, None, 0, sd, P, hive6.M0, 'easy', None, (1, 3))[3]
        self.assertTrue(ev['caught'] and G1 in ev['catchers'])
        self.assertEqual(ev['pos'][G2], (0, False))
        self.assertEqual(ev['g2']['target'], 0)
        self.assertFalse(ev['stunned'][G2], 'a team catch vetoes the stun')
        n = 0
        for ev, view, g2t, p2, shown in self.stun_samples():
            room, rand = ev['pos'][G2]
            if ev['g2']['follows'] and room == g2t and not rand and ev['caught']:
                self.assertFalse(ev['stunned'][G2]); n += 1
        self.assertGreater(n, 0)

    def test_8g_stay_on_reserved_target_is_diverted_not_arrival(self):
        """Edge: G2 at a 2-option gate (room 8/9), both options reserved (G1 step + shown G3 fixed), target = its own room: it stays ON the target by
        choose()'s 'stay' branch.  That is a diverted turn, not an arrival: no stun."""
        n = 0; rnd = random.Random(8)
        nb = hive6.new_nb(); pm = PhaseMap(M, 0, P)
        for p2, tgt in ((8, 8), (9, 9)):
            for p1, p3 in itertools.product(range(NR), repeat=2):
                st = dict(hive6.new_run(M), pos=(p1, p2, p3)); view = hive6.briefing(M, st, nb, None, P, hive6.M0)
                for sd in (rnd.getrandbits(256) for _ in range(3)):
                    ev = T.resolve7(M, st, nb, None, legal(view)[0], sd, P, hive6.M0, 'medium', G3, (tgt + 1, 3))[3]
                    res = reserved_before_g2(ev, G3)
                    room, rand = ev['pos'][G2]
                    if tgt in res and room == tgt and not rand:
                        self.assertFalse(ev['stunned'][G2], (p1, p2, p3)); n += 1
        self.assertGreater(n, 0, 'edge case not reached: test would be vacuous')

    def test_10_learned_brain_adapter_and_packed_decoder(self):
        for out in range(64):
            act, conf = T.decode_packed(out)
            self.assertEqual((act, conf), (out & 15, out >> 4))
            self.assertEqual(act | (conf << 4), out)
        self.assertEqual(T.decode_packed(0b110101), (5, 3)); self.assertEqual(T.decode_packed(0b011011), (11, 1))
        b = mklearned(7, 2)
        self.assertIn(G2, b.off)                                   # G2 slot is OFF for the M0 view (A1)
        st = hive6.new_run(M); nb = hive6.new_nb()
        self.assertEqual(b.g2_action(M, st, nb, b.new_state(), P), (7, 2))
        for out in (0, 63):
            self.assertEqual(T.ChipsG2L(chips(), lambda bits, o=out: o).g2_action(M, st, nb, b.new_state(), P), (out & 15, out >> 4))
        # the 219 chip inputs reach g2_eval EXACTLY as brain_p4.live_bits(g=1): feature-sensitive stub + exact vector, on nontrivial live states
        seen = []

        def stub(bits):
            seen.append(list(bits))
            return sum((i + 1) * x for i, x in enumerate(bits)) % 64            # output depends on every input bit

        lb = T.ChipsG2L(chips(), stub); full = BP.ChipsP4(chips())
        vecs = set(); outs = set()
        for sn in states(4, 6):
            seen.clear()
            got = lb.g2_action(M, sn['st'], sn['nb'], sn['cs'], P)
            want_bits = full.live_bits(M, sn['st'], sn['nb'], sn['cs'], hive3.briefing(M, sn['st'], sn['nb'], P), P, G2)
            self.assertEqual(len(want_bits), 219)
            self.assertEqual(seen, [list(want_bits)])
            self.assertEqual(got, T.decode_packed(stub(want_bits)))
            vecs.add(tuple(want_bits)); outs.add(got)
        self.assertTrue(len(vecs) > 20 and len(outs) > 5 and any(any(v) for v in vecs), (len(vecs), len(outs)))

    # extra: the shim without a target is the existing planner
    def test_9_no_target_plan_and_catch_prob_equal_existing(self):
        rnd = random.Random(11); n = 0
        for s in states(10, 4):
            st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
            view = hive6.briefing(M, st, nb, cs, P, brain)
            for _ in range(3):
                seed = rnd.getrandbits(256)
                a = modes.plan_mode(M, st, view, P, mode, shown, seed)
                b = T.plan_rolled(M, st, view, P, mode, shown, {g: modes.hide_roll(seed, g) for g in GUARDS}, None)
                self.assertTrue(a['plan'] == b['plan'] and a['top_final'] == b['top_final'] and a['T_final'] == b['T_final'] and a['p1'] == b['p1'])
                n += 1
            for mv in legal(view)[:2]:
                self.assertEqual(T.catch_prob7(M, st, view, P, mode, shown, mv, None), B.catch_prob(M, st, view, P, mode, shown, mv))
        self.assertGreater(n, 100)


if __name__ == '__main__':
    unittest.main()
