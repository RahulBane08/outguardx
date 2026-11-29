"""OutguardX UI fake server (P6-UI, spec A).  Runs the real reference rules live, stdlib http only.

  uv run --no-project --with pycryptodome python ui_fake_server.py [port]      (default 8790, 127.0.0.1)

Per-player memory (nb, cs, career) lives in process across runs: "guards remember".
Imports sim/modes.py, hive3, hive6, ref, maps; modifies none of them.
"""
import json, os, re, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ref, hive3, hive6, modes, maps
from ref import ACTIVE, ESCAPED, CAUGHT, TIMEOUT

M = maps.HOUSE
P = modes.THREE_GUARD
BRAIN = hive6.M0
LETTERS = {'A': ref.A, 'S': ref.S, 'R': ref.R, 'H': ref.H}
LETTER_OF = {v: k for k, v in LETTERS.items()}
STATUS = {ACTIVE: 'active', ESCAPED: 'escaped', CAUGHT: 'caught', TIMEOUT: 'timeout'}
GUARD_NAMES = ['G1', 'G2', 'G3', 'G1b']
ADDR = re.compile(r'^0x[0-9a-f]{1,40}$')
B32 = re.compile(r'^0x[0-9a-f]{64}$')


class ApiError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code, self.message = code, message


def ser(x):
    """JSON-safe: tuples/sets -> lists, int-keyed dicts -> str keys, bytes -> hex."""
    if isinstance(x, dict):
        return {str(k): ser(v) for k, v in x.items()}
    if isinstance(x, (list, tuple, set, frozenset)):
        return [ser(v) for v in (sorted(x) if isinstance(x, (set, frozenset)) else x)]
    if isinstance(x, bytes):
        return '0x' + x.hex()
    if isinstance(x, bool) or x is None or isinstance(x, (str, float)):
        return x
    if isinstance(x, int):
        return x
    return str(x)


class Player:
    def __init__(self):
        self.nb = hive6.new_nb()
        self.cs = BRAIN.new_state()
        self.runs = 0
        self.escapes = 0
        self.best = None
        self.moves = {m: 0 for m in 'ASRH'}
        self.cur = {m: 0 for m in ('easy', 'medium', 'hard')}    # S34 winning streaks (Kernel Career curE/M/H), 255 = 255+
        self.sbest = {m: 0 for m in ('easy', 'medium', 'hard')}  # S34 best streak per mode (bestE/M/H)
        self.last_mode = 'easy'
        self.run = None          # current run dict or None
        self.commit = None       # {"h": hex, "block": n}
        self.thinks = set()


class Game:
    def __init__(self):
        self.lock = threading.Lock()
        self.players = {}
        self.run_counter = 0
        self.block = 100
        self.boards = {m: [] for m in ('easy', 'medium', 'hard')}  # S34: [(addr, score)], rank 1 first, <= 10

    def streak_end(self, pl, addr, mode, escaped):
        """S34 (Kernel _streakUp + the lazy reset): an escape adds 1 (255 = 255+) and a strict new best goes to the board;
        a caught / timed-out run (the demo has no rescue) ends the streak of its mode. Other modes are untouched."""
        if not escaped:
            pl.cur[mode] = 0
            return
        pl.cur[mode] = min(255, pl.cur[mode] + 1)
        if pl.cur[mode] > pl.sbest[mode]:
            pl.sbest[mode] = pl.cur[mode]
            self.board_offer(mode, addr, pl.cur[mode])

    def board_offer(self, mode, addr, score):
        """The Kernel's _board: a strict new personal best enters behind every entry >= score; the old entry leaves; a full
        board rejects a score that does not beat its last entry."""
        b = [e for e in self.boards[mode] if e[0] != addr]
        i = 0
        while i < len(b) and b[i][1] >= score:
            i += 1
        if i >= 10:
            return
        b.insert(i, (addr, score))
        self.boards[mode] = b[:10]

    def player(self, addr):
        if not isinstance(addr, str) or not ADDR.match(addr.lower()):
            raise ApiError('bad_player', 'Player must be a hex address like 0xabc123.')
        return self.players.setdefault(addr.lower(), Player())

    # ----------------------------------------------------------- views
    def legal(self, st):
        out = []
        for mv in 'ASRH':
            d = hive3.dest3(M, st['room'], LETTERS[mv], st['opening'], P)
            if d is not None:
                out.append({'move': mv, 'dest': d, 'destName': M.room_names[d]})
        return out

    def briefing(self, pl, run, addr_int):
        st = run['st']
        if st['status'] != ACTIVE:
            return None
        b = ser(modes.public_briefing(M, st, pl.nb, pl.cs, P, BRAIN, run['mode'], run['shown']))
        b.update(turn=st['turn'], stun=sum(1 << g for g, stunned in enumerate(st['stun']) if stunned), turns=P['turns'], status=STATUS[st['status']],
                 lives=P['catches'] - st['catches'], livesMax=P['catches'], catches=st['catches'],
                 runId=run['id'], legal=self.legal(st), shown=run['shown'],
                 roomName=M.room_names[st['room']], guardNames=GUARD_NAMES[:3])
        return b

    def runinfo(self, run):
        st = run['st']
        return {'runId': run['id'], 'turn': st['turn'], 'status': STATUS[st['status']], 'room': st['room'],
                'catches': st['catches'], 'alert': st['alert'], 'lives': P['catches'] - st['catches']}

    # ----------------------------------------------------------- endpoints
    def career(self, addr):
        pl = self.player(addr)
        habit = None
        if pl.runs and any(pl.moves.values()):
            habit = max('ASRH', key=lambda m: (pl.moves[m], -'ASRH'.index(m)))
        return {'runs': pl.runs, 'escapes': pl.escapes, 'best': pl.best, 'habit': habit}

    def streaks(self, addr):
        pl = self.player(addr)
        out = {m: {'cur': pl.cur[m], 'best': pl.sbest[m]} for m in ('easy', 'medium', 'hard')}
        out['lastMode'] = pl.last_mode
        return out

    def leaderboard(self, mode):
        if mode not in self.boards:
            raise ApiError('bad_mode', 'Mode must be easy, medium or hard.')
        return {'mode': mode, 'entries': [{'rank': i + 1, 'player': a, 'score': sc} for i, (a, sc) in enumerate(self.boards[mode])]}

    def map(self):
        return {'rooms': list(M.room_names), 'exits': list(M.exits), 'start': M.start}

    def current(self, addr):
        pl = self.player(addr)
        if not pl.run:
            return {'briefing': None, 'run': None}
        return {'briefing': self.briefing(pl, pl.run, int(addr, 16)), 'run': self.runinfo(pl.run)}

    def start(self, body):
        addr = str(body.get('player', '')).lower()
        pl = self.player(addr)
        mode = body.get('mode')
        if mode not in modes.MODES:
            raise ApiError('bad_mode', 'Mode must be easy, medium or hard.')
        self.run_counter += 1
        st = hive6.new_run(M)
        run = {'id': self.run_counter, 'mode': mode, 'st': st, 'prev_seed': None,
               'setId': body.get('setId'), 'moves': []}
        run['shown'] = modes.shown_guard(st, mode, int(addr, 16), run['id'], None)
        pl.run, pl.commit, pl.thinks = run, None, set()
        pl.last_mode = mode
        return {'runId': run['id'], 'briefing': self.briefing(pl, run, int(addr, 16))}

    def _active(self, pl):
        if not pl.run or pl.run['st']['status'] != ACTIVE:
            raise ApiError('no_run', 'There is no run in progress. Start one first.')
        return pl.run

    def do_commit(self, body):
        addr = str(body.get('player', '')).lower()
        pl = self.player(addr)
        self._active(pl)
        h = str(body.get('h', '')).lower()
        if not B32.match(h):
            raise ApiError('bad_commit', 'The sealed move must be a 32-byte hex hash.')
        self.block += 1
        pl.commit = {'h': h, 'block': self.block}
        pl.thinks = set()
        return {'commitBlock': self.block}

    def think(self, body, fail=False):
        pl = self.player(str(body.get('player', '')).lower())
        self._active(pl)
        g = body.get('g')
        if g not in (0, 1, 2) or isinstance(g, bool):
            raise ApiError('bad_chip', 'Chip index must be 0, 1 or 2.')
        if not pl.commit:
            raise ApiError('no_commit', 'Seal a move before the guards can think.')
        if fail:
            raise ApiError('chip_busy', 'The guard chip is busy. Try again.')
        pl.thinks.add(g)
        return {'g': g, 'ready': True}

    def reveal(self, body):
        addr = str(body.get('player', '')).lower()
        pl = self.player(addr)
        run = self._active(pl)
        if not pl.commit:
            raise ApiError('no_commit', 'Seal a move before revealing it.')
        if pl.thinks != {0, 1, 2}:
            raise ApiError('not_ready', 'The guards have not all finished thinking.')
        letter, salt = body.get('move'), str(body.get('salt', '')).lower()
        if letter not in LETTERS or not B32.match(salt):
            raise ApiError('bad_reveal', 'That move or salt is not valid.')
        st = run['st']
        move, salt_i, pi = LETTERS[letter], int(salt, 16), int(addr, 16)
        h = '0x' + modes.kec(pi, run['id'], st['turn'], move, salt_i).hex()
        if h != pl.commit['h']:
            raise ApiError('bad_reveal', 'The revealed move does not match the sealed one.')
        if hive3.dest3(M, st['room'], move, st['opening'], P) is None:
            raise ApiError('illegal_move', 'That move is not possible from here.')
        seed = int.from_bytes(modes.kec(salt_i, run['id'], st['turn']), 'big')
        frm = st['room']
        nst, pl.nb, pl.cs, ev = modes.resolve(M, st, pl.nb, pl.cs, move, seed, P, BRAIN, run['mode'], run['shown'])
        run['st'], run['prev_seed'] = nst, seed
        pl.commit, pl.thinks = None, set()
        pl.moves[letter] += 1
        run['shown'] = modes.shown_guard(nst, run['mode'], pi, run['id'], seed)
        if nst['status'] != ACTIVE:
            pl.runs += 1
            if nst['status'] == ESCAPED:
                pl.escapes += 1
                pl.best = nst['turn'] if pl.best is None else min(pl.best, nst['turn'])
            self.streak_end(pl, addr, run['mode'], nst['status'] == ESCAPED)
        e = {'dest': ev['dest'], 'caught': ev['caught'], 'near': ev['near'], 'stunned': ser(ev['stunned']),
             'catchers': ser(ev['catchers']), 'swap': ser(ev['swap']), 'opening': ev['opening'],
             'lockdown_started': ev['lockdown_started'], 'mode': ev['mode'], 'shown': ev['shown'],
             'rolls': ser(ev['rolls']), 'top_final': ser(ev['top_final']), 'T_final': ser(ev['T_final']),
             'pos': {str(g): r for g, (r, _) in ev['pos'].items()},
             'from': frm, 'move': letter, 'status': STATUS[nst['status']],
             'catches': nst['catches'], 'alert': nst['alert'], 'turn': st['turn']}
        return {'event': e, 'briefing': self.briefing(pl, run, pi), 'run': self.runinfo(run)}


GAME = Game()


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Access-Control-Allow-Origin', '*')
        self.send_header('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
        self.send_header('Access-Control-Allow-Headers', 'Content-Type')
        self.end_headers()
        self.wfile.write(data)

    def do_OPTIONS(self):
        self._send(204, {})

    def _route(self, method):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        body = {}
        if method == 'POST':
            n = int(self.headers.get('Content-Length') or 0)
            raw = self.rfile.read(n) if n else b'{}'
            try:
                body = json.loads(raw or b'{}')
                assert isinstance(body, dict)
            except Exception:
                return self._send(400, {'error': 'bad_json', 'message': 'The request body is not valid JSON.'})
        try:
            with GAME.lock:
                out = self._dispatch(method, u.path, q, body)
            self._send(200, out)
        except ApiError as e:
            self._send(400, {'error': e.code, 'message': e.message})

    def _dispatch(self, method, path, q, body):
        g = GAME
        if (method, path) == ('GET', '/health'):
            return {'ok': True, 'reason': 0}
        if (method, path) == ('GET', '/career'):
            return g.career(q.get('player', [''])[0])
        if (method, path) == ('GET', '/streaks'):
            return g.streaks(q.get('player', [''])[0])
        if (method, path) == ('GET', '/leaderboard'):
            return g.leaderboard(q.get('mode', [''])[0])
        if (method, path) == ('GET', '/map'):
            return g.map()
        if (method, path) == ('GET', '/run'):
            return g.current(q.get('player', [''])[0].lower())
        if (method, path) == ('POST', '/start'):
            return g.start(body)
        if (method, path) == ('POST', '/commit'):
            return g.do_commit(body)
        if (method, path) == ('POST', '/think'):
            return g.think(body, fail=q.get('fail', [''])[0] == '1')
        if (method, path) == ('POST', '/reveal'):
            return g.reveal(body)
        raise ApiError('not_found', 'No such endpoint.')

    def do_GET(self):
        self._route('GET')

    def do_POST(self):
        self._route('POST')


def make_server(port=8790):
    return ThreadingHTTPServer(('127.0.0.1', port), Handler)


if __name__ == '__main__':
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8790
    srv = make_server(port)
    print(f'ui_fake_server on http://127.0.0.1:{srv.server_address[1]}', flush=True)
    srv.serve_forever()
