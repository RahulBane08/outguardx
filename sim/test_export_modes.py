import json, os, random, sys, tempfile, unittest
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_modes_vectors as E
import bots_modes as BM
import hive6
from hive3 import GUARDS

POLS = BM.FADE_VALUES
MODES = E.MODES


def ref_fade(c, nbits, policy, missed):
    """Independent per-counter reference (no bit tricks)."""
    out = 0
    for i in range(nbits // 2):
        v = (c >> (2 * i)) & 3
        if policy == 'full':
            v = max(0, v - min(missed, 3))
        elif policy == 'soft' and missed >= 1 and v == 3:
            v = 2
        out |= v << (2 * i)
    return out


class LazyFadePure(unittest.TestCase):
    def test_a_exhaustive_small(self):
        for nbits in (2, 4, 6, 8):
            for c in range(1 << nbits):
                for pol in POLS:
                    for missed in range(7):
                        self.assertEqual(E.lazy_fade_n(c, nbits, pol, missed), ref_fade(c, nbits, pol, missed), (nbits, c, pol, missed))

    def test_b_inputs_discriminate(self):
        """The exhaustive set tells right from each mutant (so the test above can go RED for them)."""
        cs = range(256)
        f = lambda c, k: ref_fade(c, 8, 'full', k)
        self.assertTrue(any(f(c, 3) != f(c, 2) for c in cs))                      # cap 3 vs 2
        self.assertTrue(all(f(c, 4) == f(c, 3) for c in cs))                      # cap really is 3 (4 decays == 3)
        self.assertTrue(any(ref_fade(c, 8, 'soft', 0) != ref_fade(c, 8, 'soft', 1) for c in cs))   # soft at missed 0 vs 1
        self.assertTrue(any(ref_fade(c, 8, 'soft', 1) != ref_fade(c, 8, 'full', 1) for c in cs))
        self.assertTrue(all(ref_fade(c, 8, 'soft', 1) == ref_fade(c, 8, 'soft', 5) for c in cs))   # SOFT idempotent

    def test_c_tuple_widths(self):
        rng = random.Random(5)
        pats = [tuple(sum(v << (2 * i) for i in range(n // 2)) for n in E.NB_BITS) for v in (0, 1, 2, 3)]
        pats += [tuple(rng.getrandbits(n) for n in E.NB_BITS) for _ in range(20)]
        for nb in pats:
            for pol in POLS:
                for missed in range(7):
                    got = E.lazy_fade(nb, pol, missed)
                    self.assertEqual(got, tuple(ref_fade(nb[g], E.NB_BITS[g], pol, missed) for g in GUARDS))
                    for g in GUARDS:
                        self.assertLess(got[g], 1 << E.NB_BITS[g])             # padding / width intact


def random_spec(i, rng):
    n = rng.randint(3, 8)
    ml = [rng.choice(MODES) for _ in range(n)]
    ab = [rng.choice([None, None, 0, 0, rng.randint(1, 8)]) for _ in range(n)]
    return dict(id=5000 + i, modes=ml, abandon=ab, policy={m: rng.choice(POLS) for m in MODES}, kind=i % 2,
                seed=777000 + i, v3=False)


class LazyEqEager(unittest.TestCase):
    def test_a_random_careers(self):
        """run_career asserts lazy == eager at every run start and turn; 60 random careers with forfeits and multi-epoch gaps."""
        rng = random.Random(2026)
        tot = {}
        for i in range(60):
            c = E.run_career(random_spec(i, rng))
            for k, v in c['tags'].items():
                tot[k] = tot.get(k, 0) + v
        self.assertGreaterEqual(tot.get('abandon0', 0), 20)
        self.assertGreaterEqual(tot.get('forfeit_mid', 0), 5)
        self.assertGreaterEqual(tot.get('missed_3', 0), 5)
        self.assertGreaterEqual(tot.get('cap_discriminates', 0) + tot.get('missed_4', 0), 1)
        self.assertGreaterEqual(tot.get('soft_missed0_discriminates', 0), 5)

    def test_b_gap_careers_all_policies(self):
        """Constructed gap careers (missed 2..5, dense first run) under all 27 policies: assertions inside run_career."""
        for m in MODES:
            runs = E.gap_runs(m)
            for j, pol in enumerate(E.ALL_POLICIES):
                E.run_career(dict(id=7000 + j, modes=[r[0] for r in runs], abandon=[r[1] for r in runs], policy=pol, kind=j % 2,
                                  seed=991000 + j, v3=False))

    def test_c_vs_play_career_mode(self):
        """Real bots_modes.play_career_mode (no forfeit: every run writes >=1 turn) feeds the lazy clock."""
        rng = random.Random(31)
        for i in range(6):
            pol = {m: rng.choice(POLS) for m in MODES}
            ml = [rng.choice(MODES) for _ in range(6)]
            tr = []
            BM.play_career_mode('habitual#%d' % i, 'habitual', hive6.M0, ml, 'casual', seed=4242 + i, nruns=6, nbmode='mode',
                                forget=pol, trace=tr)
            book = E.LazyBook(); starts = {r: nb for r, m, k, nb in tr if k == 'start'}; ends = {r: nb for r, m, k, nb in tr if k == 'end'}
            for run, rm in enumerate(ml):
                book.bump(rm)
                eff = E.lazy_fade(book.stored[rm], pol[rm], book.missed(rm))
                self.assertEqual(eff, starts[run][rm], (i, run, rm, pol[rm]))
                book.write(rm, ends[run][rm])


class Exported(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.t1 = tempfile.TemporaryDirectory(); cls.t2 = tempfile.TemporaryDirectory()
        E.export(cls.t1.name)
        E.export(cls.t2.name)
        cls.load = lambda self, n: json.load(open(os.path.join(self.t1.name, n)))

    @classmethod
    def tearDownClass(cls):
        cls.t1.cleanup(); cls.t2.cleanup()

    def test_a_byte_identical_twice(self):
        for n in ('modes_rules.json', 'modes_career.json', 'modes_fade.json'):
            self.assertEqual(open(os.path.join(self.t1.name, n), 'rb').read(), open(os.path.join(self.t2.name, n), 'rb').read(), n)
            if os.path.exists(os.path.join(E.OUTDIR, n)):
                self.assertEqual(open(os.path.join(self.t1.name, n), 'rb').read(), open(os.path.join(E.OUTDIR, n), 'rb').read(), n)

    def test_b_fade_rows_vs_reference(self):
        rows = self.load('modes_fade.json')['vectors']
        self.assertEqual(len(rows), 12 * 3 * 7)
        for nb, pol, missed, out in rows:
            nb = [int(x, 16) for x in nb]
            self.assertEqual([int(x, 16) for x in out], [ref_fade(nb[g], E.NB_BITS[g], POLS[pol], missed) for g in GUARDS])

    def test_c_career_rows_independent_replay(self):
        """Recompute epoch / lastEpoch / missed / start set purely from the exported row fields."""
        d = self.load('modes_career.json')
        nruns = 0
        for c in d['careers']:
            pol = {m: POLS[c['policy'][i]] for i, m in enumerate(MODES)}
            epoch = {m: 0 for m in MODES}; last = {m: 0 for m in MODES}; stored = {m: [0, 0, 0] for m in MODES}
            for r in c['runs']:
                run, mi, ab, turns, status, moves, missed, last_b, ep, start, end, last_a = r
                m = MODES[mi]
                epoch[m] += 1
                self.assertEqual((ep, last_b, missed), (epoch[m], last[m], epoch[m] - last[m]))
                self.assertEqual(len(moves), turns)
                self.assertEqual(turns == 0, ab == 0)
                exp = [ref_fade(stored[m][g], E.NB_BITS[g], pol[m], missed) for g in GUARDS]
                self.assertEqual([int(x, 16) for x in start], exp, (c['id'], run))
                if turns:
                    last[m] = epoch[m]; stored[m] = [int(x, 16) for x in end]
                else:
                    self.assertEqual([int(x, 16) for x in end], stored[m])       # stored set stays UNFADED
                self.assertEqual(last_a, last[m])
                nruns += 1
        self.assertGreater(nruns, 2000)

    def test_d_rules_rows_sane(self):
        rows = self.load('modes_rules.json')['vectors']
        self.assertGreater(len(rows), 200)
        for r in rows:
            self.assertEqual(len(r['state_before']), 21); self.assertEqual(len(r['events']), 55)
            if r['mode'] == 0:
                self.assertEqual(r['rolls'], [E.NO_ROLL] * 3)


if __name__ == '__main__':
    unittest.main()
