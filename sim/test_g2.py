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
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import maps, data_r2 as D2, ref, hive2, hive3, hive6, modes, bots_modes as B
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
    assert set(b) - set(a) == {'g2'}, (set(a) ^ set(b))             # the shim adds exactly one event key
    for k in a:
        assert a[k] == b[k], k


# ------------------------------------------------------------------ (1) identity
def run_identity(ids, kind, provider_f):
    nsteps = 0; modes_seen = {'easy': 0, 'medium': 0, 'hard': 0}
    for j, (cid, t) in enumerate(ids):
        ml = mode_list(j)
        b2 = mkbrain()

        def on_step(i, b=b2):
            nonlocal nsteps
            nsteps += 1
            modes_seen[i['mode']] += 1
            r = modes.resolve(M, i['st0'], i['nb0'], i['cs0'], i['move'], i['seed'], P, b, i['mode'], i['shown'])
            assert r[0] == i['st'] and r[1] == i['nb'] and r[2] == i['cs'], ('state/nb/cs', cid)
            cmp_ev(r[3], i['ev'])

        tr1, tr2 = [], []
        r1 = play(cid, t, ml, provider_f(), kind=kind, detail=True, trace=tr1, on_step=on_step)
        r2 = B.play_career_mode(cid, t, b2, ml, kind, D2, seed=D2.career_seed(cid), nruns=NRUNS, nbmode='mode', forget=dict(FADE), detail=True, trace=tr2)
        assert r1 == r2 and tr1 == tr2, (cid, kind)
    return nsteps, modes_seen


class G2a(unittest.TestCase):

    # (1) -------------------------------------------------------------
    def test_1_act0_conf3_equals_g2off_300_careers_x_3_modes(self):
        ids = [(f'{TYPES[j % len(TYPES)]}#{j * 5 + 2}', TYPES[j % len(TYPES)]) for j in range(300)]
        n, seen = run_identity(ids, 'casual', lambda: T.forced(0, 3))
        self.assertTrue(all(v > 1000 for v in seen.values()), seen)          # every mode really exercised
        sp = [(f'habitual#{40 + j}', t) for j, t in enumerate(('strong', 'mode_feinter', 'strong', 'mode_feinter'))]
        run_identity(sp, 'casual', lambda: T.forced(0, 3))
        run_identity([(f'aware#{60 + j}', 'aware') for j in range(3)], 'scripter', lambda: T.forced(0, 3))
        run_identity(ids[:33], 'casual', lambda: None)                      # no provider at all
        # discrimination: a real target action must change careers (else the identity above proves nothing)
        ndiff = 0
        for j, (cid, t) in enumerate(ids[:20]):
            a = play(cid, t, mode_list(j), T.forced(4, 3), detail=True)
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
                        if (k - 1) in reserved:                           # target taken: M0 branch (default target = prisoner room)
                            want = hive2.choose(pm, p2, hive2.default_target(pm, st, G2), reserved)
                            nres += 1
                        else:
                            want = hive2.choose(pm, p2, k - 1, reserved)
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
                if rand:
                    continue
                g1room = [e for e in ev['plan'] if e[0] == G1][0][1]
                if (k - 1) == g1room:
                    continue
                self.assertEqual(room, hive2.choose(pm, st['pos'][G2], k - 1, {g1room}))
                self.assertTrue(ev['g2']['follows'])
                npl += 1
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

    # (7) -------------------------------------------------------------
    def test_7a_hidden_g2_follows_iff_roll_below_ptop(self):
        n_checked = miss_eq = hit_eq = 0
        for s in states(14, 3):
            st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
            if mode == 'easy' or G2 not in B.hidden_guards(mode, shown):
                continue
            view = hive6.briefing(M, st, nb, cs, P, brain)
            for k in (3, 5, 8):
                for c in (2, 3):
                    g2t = T.target_of(M, st, view, (k, c))
                    if g2t is None:
                        continue
                    w0 = {g: 0 for g in GUARDS}
                    follow = T.plan_rolled(M, st, view, P, mode, shown, w0, g2t, c)
                    if not follow['follows']:                            # target already reserved by G1 (A10 fallback)
                        continue
                    for r, want in ((0, True), (P_TOP[c] - 1, True), (P_TOP[c], False), (P_TOP[c] + 1, False), (65535, False)):
                        o = T.plan_rolled(M, st, view, P, mode, shown, {**w0, G2: r}, g2t, c)
                        self.assertEqual(o['follows'], want, (mode, r, c))
                        if want:
                            self.assertEqual(o['plan'], follow['plan']); hit_eq += 1
                        else:
                            # miss: G2 plays its M0 plan (its own M0 roll with the SAME word r) -- compare with the no-target plan under the same words
                            m0 = T.plan_rolled(M, st, view, P, mode, shown, {**w0, G2: r}, None, 3)
                            if o['p1'] == m0['p1']:                      # (the shown guard, if any, is fixed at its pre-roll room)
                                self.assertEqual(o['plan'], m0['plan'], ('miss must be the M0 plan', mode, r)); miss_eq += 1
                    n_checked += 1
        self.assertTrue(n_checked >= 20 and miss_eq >= 40 and hit_eq >= 40, (n_checked, miss_eq, hit_eq))
        # the seed path of resolve7 reads the same word as hide_roll(seed, G2)
        rnd = random.Random(5); nm = nfol = nmiss = nres = 0
        for s in states(14, 3):
            st, nb, cs, brain, mode, shown = s['st'], s['nb'], s['cs'], s['brain'], s['mode'], s['shown']
            view = hive6.briefing(M, st, nb, cs, P, brain)
            g2t = T.target_of(M, st, view, (6, 3))
            if g2t is None or mode == 'easy' or G2 not in B.hidden_guards(mode, shown):
                continue
            for _ in range(8):
                sd = rnd.getrandbits(256)
                ev = T.resolve7(M, st, nb, cs, s['move'], sd, P, brain, mode, shown, (6, 3))[3]
                r = modes.hide_roll(sd, G2)
                if ev['g2']['follows']:
                    self.assertLess(r, P_TOP[3]); nfol += 1
                elif r >= P_TOP[3]:
                    nmiss += 1                                           # word at/above P_TOP[3]: never follows
                else:
                    # word below P_TOP[3] but G2 fell back: the target room must have been taken by an earlier guard's (rolled) step
                    self.assertIn(g2t, {e[1] for e in ev['plan'] if e[0] != G2}); nres += 1
                nm += 1
        self.assertTrue(nfol > 20 and nmiss > 5 and nres >= 1, (nfol, nmiss, nres))
        print(f'\n   (7a) boundary cases {n_checked} (hit {hit_eq}, miss==M0 {miss_eq}); seed path follow {nfol} miss {nmiss} reserved-fallback {nres}')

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

    # (8) -------------------------------------------------------------
    _stun_cache = []

    @classmethod
    def stun_samples(cls):
        """(ev, view, g2t, p2) for random moves/seeds after every target action on grid states + chip states (medium/hard included)."""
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
                        cls._stun_cache.append((ev, view, g2t, st['pos'][G2]))
        return cls._stun_cache

    def test_8a_far_target_transit_no_stun(self):
        n = 0
        for ev, view, g2t, p2 in self.stun_samples():
            if ev['g2']['follows'] and g2t not in M.REACH[p2]:
                room, rand = ev['pos'][G2]
                self.assertNotEqual(room, g2t, 'one step cannot reach a target outside REACH')
                self.assertFalse(ev['stunned'][G2], ('transit turn stunned', g2t, p2)); n += 1
        self.assertGreater(n, 1000)
        print(f'\n   (8a) transit turns {n}')

    def test_8b_target_reached_without_catch_stuns(self):
        n = 0
        for ev, view, g2t, p2 in self.stun_samples():
            room, rand = ev['pos'][G2]
            if ev['g2']['follows'] and room == g2t and not rand and not ev['caught'] and ev['dest'] != g2t:
                self.assertTrue(ev['stunned'][G2], ('arrival must stun', g2t)); n += 1
        self.assertGreater(n, 100)
        print(f'\n   (8b) arrival stuns {n}')

    def test_8c_random_placement_no_stun(self):
        n = 0
        for ev, view, g2t, p2 in self.stun_samples():
            room, rand = ev['pos'][G2]
            if ev['g2']['follows'] and rand and room == g2t:
                self.assertFalse(ev['stunned'][G2], 'random placement stunned'); n += 1
        self.assertGreater(n, 20)
        print(f'\n   (8c) random-on-target {n}')

    def test_8d_fallback_is_baseline_stun_exactly(self):
        n = nres = nmiss = 0
        for ev, view, g2t, p2 in self.stun_samples():
            if ev['g2']['follows']:
                continue
            # baseline predicate (modes.py:169-172) on the M0 view + this turn's rolled T, literally
            base = bool(P['stun'] and view['confident'][G2] and G2 in ev['pos'] and not ev['pos'][G2][1] and ev['pos'][G2][0] == ev['T_final'][G2]
                        and not ev['caught'] and ev['dest'] != ev['T_final'][G2])
            self.assertEqual(ev['stunned'][G2], base, ev['mode']); n += 1
            e1 = [e for e in ev['plan'] if e[0] == G1]
            nres += bool(e1 and e1[0][1] == g2t)
            nmiss += not (e1 and e1[0][1] == g2t)
        self.assertTrue(n > 200 and nres > 50 and nmiss > 20, (n, nres, nmiss))
        print(f'\n   (8d) fallback turns {n} (target reserved {nres}, hide-word miss {nmiss})')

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
