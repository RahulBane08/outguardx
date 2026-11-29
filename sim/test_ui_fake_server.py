import json, os, random, sys, threading, unittest, urllib.request, urllib.error
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ui_fake_server as S, modes, hive3, maps

M = maps.HOUSE
_N = 0


class Client:
    def __init__(self, port):
        self.base = f'http://127.0.0.1:{port}'

    def call(self, method, path, body=None):
        req = urllib.request.Request(self.base + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None,
                                     headers={'Content-Type': 'application/json'})
        try:
            with urllib.request.urlopen(req) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            try:
                return e.code, json.loads(e.read())
            finally:
                e.close()


def h_of(player, run_id, turn, move, salt):
    return '0x' + modes.kec(int(player, 16), run_id, turn, move, int(salt, 16)).hex()


class Base(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = S.make_server(0)
        cls.t = threading.Thread(target=cls.srv.serve_forever, daemon=True)
        cls.t.start()
        cls.c = Client(cls.srv.server_address[1])

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown(); cls.srv.server_close()

    def addr(self):
        global _N
        _N += 1
        return '0x%040x' % (0xabc000 + _N)

    def turn(self, player, b, letter, salt=None, thinks=(0, 1, 2), h=None):
        salt = salt or '0x' + '%064x' % random.getrandbits(256)
        mv = S.LETTERS[letter]
        h = h or h_of(player, b['runId'], b['turn'], mv, salt)
        st, r = self.c.call('POST', '/commit', {'player': player, 'h': h}); self.assertEqual(st, 200, r)
        for g in thinks:
            st, r = self.c.call('POST', '/think', {'player': player, 'g': g}); self.assertEqual(st, 200, r)
        return self.c.call('POST', '/reveal', {'player': player, 'move': letter, 'salt': salt})


class T(Base):
    def test_health_map(self):
        self.assertEqual(self.c.call('GET', '/health'), (200, {'ok': True, 'reason': 0}))
        st, m = self.c.call('GET', '/map')
        self.assertEqual(m, {'rooms': list(M.room_names), 'exits': list(M.exits), 'start': M.start})

    def test_full_run_each_mode(self):
        for mode in ('easy', 'medium', 'hard'):
            p = self.addr()
            st, r = self.c.call('POST', '/start', {'player': p, 'mode': mode, 'setId': 0})
            self.assertEqual(st, 200, r)
            b = r['briefing']
            self.assertEqual(b['mode'], mode)
            if mode == 'hard': self.assertEqual(b['arrows'], [])
            if mode == 'medium': self.assertIsNotNone(b['shown'])
            rng = random.Random(mode)
            for _ in range(30):
                self.assertEqual(b['guardNames'], ['G1', 'G2', 'G3'])
                self.assertEqual(b['alertMax'], 2)
                self.assertFalse(b['lockdown'])
                moves = [x['move'] for x in b['legal']]
                st, r = self.turn(p, b, rng.choice(moves))
                self.assertEqual(st, 200, r)
                self.assertIn(r['run']['status'], ('active', 'escaped', 'caught', 'timeout'))
                self.assertEqual(r['event']['status'], r['run']['status'])
                b = r['briefing']
                if b is None: break
            else:
                self.fail('run did not terminate')
            self.assertIn(r['run']['status'], ('escaped', 'caught', 'timeout'))
            self.assertLessEqual(r['run']['turn'], 24)

    def test_legal_matches_dest3(self):
        p = self.addr()
        st, r = self.c.call('POST', '/start', {'player': p, 'mode': 'easy', 'setId': 0})
        b = r['briefing']
        want = [(mv, hive3.dest3(M, M.start, S.LETTERS[mv], 0, S.P)) for mv in 'ASRH']
        want = [(m, d) for m, d in want if d is not None]
        self.assertEqual([(x['move'], x['dest']) for x in b['legal']], want)
        self.assertTrue(all(x['destName'] == M.room_names[x['dest']] for x in b['legal']))
        self.assertEqual((b['turn'], b['turns'], b['lives'], b['livesMax'], b['status']), (0, 24, 3, 3, 'active'))

    def test_bad_salt(self):
        p = self.addr()
        _, r = self.c.call('POST', '/start', {'player': p, 'mode': 'easy', 'setId': 0})
        b = r['briefing']
        good = '0x' + '11' * 32
        st, r = self.c.call('POST', '/commit', {'player': p, 'h': h_of(p, b['runId'], 0, 0, good)})
        for g in range(3): self.c.call('POST', '/think', {'player': p, 'g': g})
        st, r = self.c.call('POST', '/reveal', {'player': p, 'move': 'A', 'salt': '0x' + '22' * 32})
        self.assertEqual((st, r['error']), (400, 'bad_reveal'))
        st, r = self.c.call('POST', '/reveal', {'player': p, 'move': 'A', 'salt': good})   # still revealable
        self.assertEqual(st, 200, r)

    def test_wrong_move_bad_reveal(self):
        p = self.addr()
        _, r = self.c.call('POST', '/start', {'player': p, 'mode': 'easy', 'setId': 0})
        b = r['briefing']; salt = '0x' + '33' * 32
        st, r = self.turn(p, b, 'S', salt=salt, h=h_of(p, b['runId'], 0, S.LETTERS['A'], salt))
        self.assertEqual((st, r['error']), (400, 'bad_reveal'))

    def test_reveal_before_thinks(self):
        p = self.addr()
        _, r = self.c.call('POST', '/start', {'player': p, 'mode': 'easy', 'setId': 0})
        b = r['briefing']; salt = '0x' + '44' * 32
        st, r = self.turn(p, b, 'A', salt=salt, thinks=(0, 1))
        self.assertEqual((st, r['error']), (400, 'not_ready'))
        st, r = self.c.call('POST', '/reveal', {'player': self.addr(), 'move': 'A', 'salt': salt})
        self.assertEqual(st, 400)

    def test_think_fail_and_idempotent(self):
        p = self.addr()
        self.c.call('POST', '/start', {'player': p, 'mode': 'easy', 'setId': 0})
        self.c.call('POST', '/commit', {'player': p, 'h': '0x' + '00' * 32})
        st, r = self.c.call('POST', '/think?fail=1', {'player': p, 'g': 0})
        self.assertEqual((st, r['error']), (400, 'chip_busy'))
        for _ in range(2):
            self.assertEqual(self.c.call('POST', '/think', {'player': p, 'g': 0}), (200, {'g': 0, 'ready': True}))

    def test_commit_block_increments(self):
        p = self.addr()
        self.c.call('POST', '/start', {'player': p, 'mode': 'easy', 'setId': 0})
        a = self.c.call('POST', '/commit', {'player': p, 'h': '0x' + '00' * 32})[1]['commitBlock']
        b = self.c.call('POST', '/commit', {'player': p, 'h': '0x' + '00' * 32})[1]['commitBlock']
        self.assertEqual(b, a + 1)

    def test_career_counts(self):
        p = self.addr()
        self.assertEqual(self.c.call('GET', f'/career?player={p}')[1],
                         {'runs': 0, 'escapes': 0, 'best': None, 'habit': None})
        for i in range(2):
            _, r = self.c.call('POST', '/start', {'player': p, 'mode': 'easy', 'setId': 0})
            b = r['briefing']
            while b:
                st, r = self.turn(p, b, 'H' if any(x['move'] == 'H' for x in b['legal']) else b['legal'][0]['move'])
                b = r['briefing']
            _, c = self.c.call('GET', f'/career?player={p}')
            self.assertEqual(c['runs'], i + 1)
        self.assertEqual(c['habit'], 'H')
        self.assertLessEqual(c['escapes'], c['runs'])


    def test_s34_streaks_follow_run_ends(self):
        """escape +1 (best = max), caught / timeout -> 0, per mode; the board lists the player at its best."""
        p = self.addr()
        self.assertEqual(self.c.call('GET', f'/streaks?player={p}')[1]['easy'], {'cur': 0, 'best': 0})
        rng = random.Random(34)
        want = {'cur': 0, 'best': 0}
        for i in range(6):
            _, r = self.c.call('POST', '/start', {'player': p, 'mode': 'easy', 'setId': 0})
            b = r['briefing']
            while b:
                st, r = self.turn(p, b, rng.choice([x['move'] for x in b['legal']]))
                b = r['briefing']
            want['cur'] = want['cur'] + 1 if r['run']['status'] == 'escaped' else 0
            want['best'] = max(want['best'], want['cur'])
            st, sv = self.c.call('GET', f'/streaks?player={p}')
            self.assertEqual(sv['easy'], want, (i, r['run']['status']))
            self.assertEqual(sv['hard'], {'cur': 0, 'best': 0}, 'other modes untouched')
            self.assertEqual(sv['lastMode'], 'easy')
        _, lb = self.c.call('GET', '/leaderboard?mode=easy')
        mine = [e for e in lb['entries'] if e['player'] == p]
        self.assertEqual(len(mine) <= 1, True)
        if want['best'] > 0: self.assertEqual(mine[0]['score'], want['best'])
        self.assertEqual(self.c.call('GET', '/leaderboard?mode=nope')[0], 400)

    def test_s34_board_rules(self):
        g = S.Game()
        A = ['0x%040x' % (0xf000 + i) for i in range(12)]
        for i in range(10): g.board_offer('easy', A[i], 10 - i)          # 10 .. 1
        g.board_offer('easy', A[10], 1)                                   # tie at the cutoff: rejected
        self.assertEqual([e[0] for e in g.boards['easy']], A[:10])
        g.board_offer('easy', A[10], 11)                                  # rank 1, the 1 drops
        self.assertEqual(g.boards['easy'][0], (A[10], 11)); self.assertNotIn(A[9], [e[0] for e in g.boards['easy']])
        g.board_offer('easy', A[8], 5)                                    # rank 10 (A[8] had 2) -> behind the incumbent 5
        sc = [e for e in g.boards['easy']]
        self.assertEqual([x[1] for x in sc], [11, 10, 9, 8, 7, 6, 5, 5, 4, 3])
        self.assertEqual(sc[7][0], A[8]); self.assertEqual(len({x[0] for x in sc}), 10, 'listed once')
        self.assertEqual(g.boards['hard'], [], 'per mode')
        g.board_offer('easy', A[2], 9)                                    # A[2] (8, rank 4) -> 9: behind the 9, listed once
        self.assertEqual([x[1] for x in g.boards['easy']], [11, 10, 9, 9, 7, 6, 5, 5, 4, 3])
        self.assertEqual([x[0] for x in g.boards['easy']].count(A[2]), 1)
        self.assertEqual(g.boards['easy'][3][0], A[2])

    def test_s34_streak_end_rules(self):
        g = S.Game(); p = '0x' + 'ab' * 20; pl = g.player(p)
        for k in range(3): g.streak_end(pl, p, 'hard', True)
        self.assertEqual((pl.cur['hard'], pl.sbest['hard']), (3, 3))
        self.assertEqual(g.boards['hard'], [(p, 3)])
        g.streak_end(pl, p, 'easy', False)
        self.assertEqual(pl.cur['hard'], 3, 'an Easy loss leaves Hard')
        g.streak_end(pl, p, 'hard', False)
        self.assertEqual((pl.cur['hard'], pl.sbest['hard']), (0, 3), 'loss -> 0, best kept')
        g.streak_end(pl, p, 'hard', True)
        self.assertEqual((pl.cur['hard'], pl.sbest['hard']), (1, 3))
        self.assertEqual(g.boards['hard'], [(p, 3)], 'not a new best: board unchanged')
        r = '0x' + 'cd' * 20; g.board_offer('hard', r, 3)
        g.streak_end(pl, p, 'hard', True); g.streak_end(pl, p, 'hard', True)   # back to 3 = best: NOT a new best
        self.assertEqual(g.boards['hard'], [(p, 3), (r, 3)], 'equal to the best: p keeps its place ahead of r')
        pl.cur['easy'] = pl.sbest['easy'] = 254
        g.streak_end(pl, p, 'easy', True); g.streak_end(pl, p, 'easy', True)
        self.assertEqual((pl.cur['easy'], pl.sbest['easy']), (255, 255), 'saturates')


if __name__ == '__main__':
    unittest.main()
