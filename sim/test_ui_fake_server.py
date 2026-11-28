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


if __name__ == '__main__':
    unittest.main()
