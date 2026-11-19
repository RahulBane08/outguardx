import json, os, sys, tempfile, unittest
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_rules3_vectors as E
from export_m3l_vectors import pack
import export_rules_vectors as X
import hive6, brain_m3l as B
from brain3 import Chips3, forfeit
from maps import HOUSE

M, P = HOUSE, hive6.DEFAULT
PATH = E.OUT                       # tests may be pointed at another file via RULES3_PATH
PATH = os.environ.get('RULES3_PATH', PATH)


def load():
    return json.load(open(PATH))['vectors']


class Rules3(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = load()

    def test_a_reexport_byte_identical(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, 'r.json')
            E.export(p)
            self.assertEqual(open(p, 'rb').read(), open(E.OUT, 'rb').read())

    def test_b_replay_all(self):
        brain = Chips3()
        for r in self.rows:
            st = X.dec_state(r['state_before']); nb = X.dec_nb(r['notebooks']); cs = E.dec_pers(r['personal'])
            if r['kind'] == 'forfeit':
                self.assertEqual(X.enc_state(forfeit(st)), r['state_after'], r['id'])
                self.assertEqual((r['notebooks_after'], r['personal_after']), (r['notebooks'], r['personal']), r['id'])
                for k in ('chip_in', 'chip_out', 'events'): self.assertNotIn(k, r)
                continue
            a, nb1, cs1, ev = hive6.resolve(M, st, nb, cs, r['move'], int(r['seed'], 16), P, brain, 'hive3')
            self.assertEqual(X.enc_state(a), r['state_after'], r['id'])
            self.assertEqual(X.enc_nb(nb1), r['notebooks_after'], r['id'])
            self.assertEqual(E.enc_pers(cs1), r['personal_after'], r['id'])
            self.assertEqual(X.enc_events(ev), r['events'], r['id'])
            self.assertEqual(brain.last_in, r['chip_in'], r['id'])
            self.assertEqual(brain.last_out, r['chip_out'], r['id'])

    def test_c_chaining(self):
        prev = None
        for r in self.rows:
            if r['source'] != 'career': continue
            if prev is not None and prev['career'] == r['career']:
                if prev['run'] == r['run']:
                    self.assertEqual(r['state_before'], prev['state_after'], r['id'])
                    self.assertEqual(r['turn'], prev['turn'] + 1 if prev['kind'] == 'resolve' else None, r['id'])
                else:
                    self.assertEqual(r['run'], prev['run'] + 1)
                    self.assertEqual(X.dec_state(r['state_before']), hive6.new_run(M), r['id'])
                    self.assertNotEqual(X.dec_state(prev['state_after'])['status'], 0)   # previous run ended
                self.assertEqual(r['notebooks'], prev['notebooks_after'], r['id'])
                self.assertEqual(r['personal'], prev['personal_after'], r['id'])
            else:
                self.assertEqual((r['run'], r['personal']), (0, E.enc_pers(Chips3().new_state())), r['id'])
            if r['kind'] == 'forfeit':
                self.assertEqual(X.dec_state(r['state_after'])['status'], 2)
            prev = r
        self.assertTrue(any(r['run'] > 0 for r in self.rows))

    def test_d_coverage(self):
        cnt = E.counts(self.rows)
        E.check_cover(cnt)
        for k, v in E.COVER.items(): self.assertGreaterEqual(cnt.get(k, 0), v, k)
        self.assertEqual([r['id'] for r in self.rows], list(range(len(self.rows))))

    def test_e_personal_matters(self):
        brain = Chips3(); changed = 0; cand = 0
        for row in self.rows:
            if row['kind'] != 'resolve' or 'guards_differ' not in row['tags']: continue
            if row['chip_out'][1] == row['chip_out'][2]: continue    # swapping G2/G3 memory is only informative if they differ
            st = X.dec_state(row['state_before']); nb = X.dec_nb(row['notebooks']); cs = E.dec_pers(row['personal'])
            if cs[1] == cs[2]: continue
            cand += 1
            hive6.briefing(M, st, nb, cs, P, brain)
            self.assertEqual(brain.last_out, row['chip_out'])
            hive6.briefing(M, st, nb, (cs[0], cs[2], cs[1]), P, brain)
            changed += brain.last_out != row['chip_out']
        self.assertGreater(cand, 0)
        self.assertGreater(changed, 0)      # per-guard memory matters: swapping guard 2 and 3 personal changes chip_out

    def test_f_projection_g2(self):
        m3 = B.M3LBrain(guards=(1,)); c3 = Chips3(); n = 0
        for r in self.rows:
            if r['source'] != 'career' or r['kind'] != 'resolve': continue
            st = X.dec_state(r['state_before']); nb = X.dec_nb(r['notebooks'])
            g2 = E.dec_pers(r['personal'])[1]
            va = hive6.briefing(M, st, nb, g2, P, m3)
            vb = hive6.briefing(M, st, nb, (g2, g2, g2), P, c3)
            for k in ('top', 'second', 'conf', 'confident', 'T'):
                self.assertEqual(va[k][1], vb[k][1], (r['id'], k))
            self.assertEqual(m3.last_out, c3.last_out[1]); self.assertEqual(c3.last_in[1], pack(m3.last_bits))
            a = hive6.resolve(M, st, nb, g2, r['move'], int(r['seed'], 16), P, m3, 'hive3')
            b = hive6.resolve(M, st, nb, (g2, g2, g2), r['move'], int(r['seed'], 16), P, c3, 'hive3')
            self.assertEqual(a[2], b[2][1]); n += 1
            if n == 20: break
        self.assertEqual(n, 20)


if __name__ == '__main__':
    unittest.main()
