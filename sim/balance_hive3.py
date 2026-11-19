"""Balance of hive v3 (hive3.py: swap catch + two-turn exit) -- ONE measurement, no tuning. BOTS, not humans.

Run: python3 -I balance_hive3.py [careers=5000]
Rows: hive v3 (both changes) and the control hive v2 + swap catch only (hive3.SWAP_ONLY), on house and
ladder. Same seed scheme/set as balance_hive2.py: career i, run r -> guard stream Random(SEED + 8*(3i+r)),
bot stream Random(SEED + 8*(3i+r) + 1). Notebooks are per career AND per map (each row starts fresh,
nothing is shared between maps); they decay between the 3 runs.
Bots see only public information: briefing (incl. `opening`), guard plan, guard positions, notebooks.
Bots are the balance_hive2 bots with every destination made phase-aware (hive3.dest3) and the public
risk extended to the swap rule:
  risk(d) = 1 - prod_g (1 - p_g),  p_g = P(g ends in d) + [d != room and pos_g == d] * P(g ends in room)
  habitual  shortest phase-aware route (stairs at opening=0 count 2 moves: the double A), ties lowest move
  safe      habitual; if risk(dest) >= 0.5 take the least-risk move (ties: phase distance, move)
  A/S feint balance_hive2 benchmark (phase-aware dest, risk)
  aware     balance_hive2 aware feinter, phase-aware: rx = risk(dest3(stairs, A)) = the stairs while
            opening=0, the gate while opening=1
Uncovered-exit share: escapes whose gate was NOT any guard's planned room (plan, incl. Guard 1b) on
the final turn.
"""
import os, sys, random
from multiprocessing import Pool
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ref, hive, hive3, maps
from ref import A, R, S, H, ACTIVE, ESCAPED, CAUGHT, TIMEOUT
from hive3 import G1B

SEED = 20261118
DEADLINE = 18


class Hive3:
    def __init__(self, M, P, label):
        self.M = M; self.P = P; self.name = f'{label} {M.name}'
        self.PD = phase_dist(M, P)
    new_nb = staticmethod(hive3.new_nb); decay = staticmethod(hive3.decay_all)
    def new_run(self): return hive3.new_run(self.M)
    def look(self, st, nb):
        v = hive3.briefing(self.M, st, nb, self.P); return v, v['confident'], v['top'], hive3.guard_plan(self.M, st, v, self.P)
    def resolve(self, st, nb, mv, seed): return hive3.resolve(self.M, st, nb, mv, seed, self.P)
    def expect(self, nb, hist, room, m): return sum(ref.ctr(nb[g], hive.CTX[g](hist, room), m) for g in range(3))
    def dest(self, st, m): return hive3.dest3(self.M, st['room'], m, st['opening'], self.P)
    def nxt(self, st, m):
        """(room, opening) after an uncaught move m."""
        x = self.dest(st, m); r = st['room']
        return x, int(self.P['opening'] and r in self.M.stairs and m == A and not st['opening'] and x == r)


def phase_dist(M, P):
    d = {(e, 0): 0 for e in M.exits}
    for r in M.moves:
        d[r, 0] = d[r, 1] = 99
    for _ in range(3 * M.N):
        for r in M.moves:
            for o in (0, 1):
                for m in range(4):
                    x = hive3.dest3(M, r, m, o, P)
                    if x is None: continue
                    no = int(P['opening'] and r in M.stairs and m == A and not o and x == r)
                    d[r, o] = min(d[r, o], 1 + d[x, no])
    return d


MODELS = {'v3 house': ('house', 'v3'), 'v3 ladder': ('ladder', 'v3'),
          'swap house': ('house', 'swap'), 'swap ladder': ('ladder', 'swap')}


def make(model):
    mp, kind = MODELS[model]
    return Hive3(maps.MAPS[mp], hive3.DEFAULT if kind == 'v3' else hive3.SWAP_ONLY,
                 'hive v3 (swap + 2-turn exit)' if kind == 'v3' else 'control hive v2 + swap only')


def risk(X, st, plan, d):
    room = st['room']; p_safe = 1.0
    for g, planned, q, opts in plan:
        qf = q / ref.ONE
        def p_end(x): return (1 - qf) * (planned == x) + qf * opts.count(x) / len(opts)
        p = p_end(d)
        if X.P['swap'] and g != G1B and d != room and st['pos'][g] == d:
            p += p_end(room)
        p_safe *= 1 - p
    return 1 - p_safe

# ---------------------------------------------------------------- bots


def legal(v): return [m for m in range(4) if (v['mask'] >> m) & 1]


def habit_move(X, st, v):
    return min(legal(v), key=lambda m: (X.PD[X.nxt(st, m)], m))


def dodge(X, st, v, plan, mv):
    if risk(X, st, plan, X.dest(st, mv)) >= 0.5:
        mv = min(legal(v), key=lambda m: (risk(X, st, plan, X.dest(st, m)), X.PD[X.nxt(st, m)], m))
    return mv


def b_random(X, st, lk, nb, mem, rng): return rng.choice(legal(lk[0]))
def b_habit(X, st, lk, nb, mem, rng): return habit_move(X, st, lk[0])
def b_safe(X, st, lk, nb, mem, rng): return dodge(X, st, lk[0], lk[3], habit_move(X, st, lk[0]))


def b_feint(X, st, lk, nb, mem, rng):
    v, conf, top, plan = lk
    if st['room'] in X.M.stairs and conf[0] and top[0] != A:
        return dodge(X, st, v, plan, A)
    want = A if mem['k'] % 2 == 0 else S
    if not (v['mask'] >> want) & 1: want = S if want == A else A
    return dodge(X, st, v, plan, want)


def loops(M, s):
    out = []
    for m1 in (R, S):
        x = M.dest(s, m1)
        for m2 in (A, R, S):
            if x is not None and x not in M.exits and M.dest(x, m2) == s:
                out.append((m1, m2))
    return out


def b_aware(X, st, lk, nb, mem, rng):
    v, conf, top, plan = lk
    M = X.M; room = st['room']
    pat = mem.get('pat')
    if pat is not None and room not in (pat[0], M.dest(pat[0], pat[1][0])):
        pat = mem['pat'] = None
    if pat is None and room in M.stairs:
        m1m2 = min(loops(M, room), key=lambda p: (X.expect(nb, (p[0] << 2) | p[1], room, A), p))
        pat = mem['pat'] = (room, m1m2)
    if pat is None:
        return dodge(X, st, v, plan, habit_move(X, st, v))
    s, (m1, m2) = pat
    nm = m1 if room == s else m2
    if room in M.stairs:
        rx = risk(X, st, plan, X.dest(st, A))
        covered = {r for _, r, _, _ in plan}
        fooled = any(conf[g] and top[g] == nm for g in range(len(conf))) and X.dest(st, nm) in covered
        if rx < 0.5 and (fooled or rx < 0.2 or st['turn'] >= DEADLINE):
            return A
    return dodge(X, st, v, plan, nm)


BOTS = {'random': b_random, 'habitual': b_habit, 'safe': b_safe, 'A/S feint': b_feint, 'aware': b_aware}
BANDS = {'random': ((5, 20),) * 3, 'habitual': ((30, 60), (5, 25), (0, 15)), 'safe': ((40, 70),) * 3,
         'aware': ((50, 80),) * 3}
MEDIAN_BAND = (8, 14)

# ---------------------------------------------------------------- measurement


def careers(args):
    model, bot_name, lo, hi = args
    X = make(model); bot = BOTS[bot_name]
    esc = [0, 0, 0]; end = [0] * 4; turns = [0] * 25; unc = 0
    for i in range(lo, hi):
        nb = X.new_nb()
        for run in range(3):
            if run: nb = X.decay(nb)
            base = SEED + 8 * (3 * i + run)
            grng = random.Random(base); brng = random.Random(base + 1)
            st = X.new_run(); mem = {'k': 0}
            while st['status'] == ACTIVE:
                lk = X.look(st, nb)
                mv = bot(X, st, lk, nb, mem, brng)
                st, nb, ev = X.resolve(st, nb, mv, grng.getrandbits(256))
                if ev['caught']:
                    mem = {'k': 0}
                else:
                    mem['k'] += 1
            esc[run] += st['status'] == ESCAPED; end[st['status']] += 1
            if st['status'] == ESCAPED:
                turns[st['turn']] += 1
                unc += ev['dest'] not in {r for _, r, _, _ in ev['plan']}
    return esc, end, turns, unc


def median(hist):
    n = sum(hist)
    if not n: return None
    c = 0
    for t, k in enumerate(hist):
        c += k
        if 2 * c >= n: return t


def row(model, bot, n, procs=8):
    step = n // procs
    with Pool(procs) as pool:
        parts = pool.map(careers, [(model, bot, k * step, (k + 1) * step) for k in range(procs)])
    N = step * procs
    esc = [100 * sum(p[0][r] for p in parts) / N for r in range(3)]
    end = [sum(p[1][s] for p in parts) / (3 * N) for s in range(4)]
    turns = [sum(p[2][t] for p in parts) for t in range(25)]
    nesc = sum(turns); unc = sum(p[3] for p in parts)
    return esc, end, median(turns), (100 * unc / nesc if nesc else None)


def inout(x, band): return 'IN' if band[0] <= x <= band[1] else 'OUT'


if __name__ == '__main__':
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 5000
    print(f"BOTS, single player. {n} careers x 3 runs per row, decay between runs, identical seeds in every row "
          f"(balance_hive2 scheme), notebooks per map.")
    res = {}
    for model in MODELS:
        print(f"\n{make(model).name}\nbot        | run1  | run2  | run3  | pooled | caught | timeout | median turns | uncovered exit")
        for bot in BOTS:
            esc, end, med, unc = res[model, bot] = row(model, bot, n)
            u = '-' if unc is None else f'{unc:5.1f}%'
            print(f"{bot:10s} | {esc[0]:4.1f}% | {esc[1]:4.1f}% | {esc[2]:4.1f}% | {sum(esc) / 3:5.1f}% | {100 * end[CAUGHT]:5.1f}% | "
                  f"{100 * end[TIMEOUT]:5.1f}%  | {med} | {u}", flush=True)
    for model in MODELS:
        print(f"\nCodex Q3 bands, {make(model).name}: run1 / run2 / run3 / median turns (8-14)")
        for bot, bands in BANDS.items():
            esc, _, med, _ = res[model, bot]
            cells = ' | '.join(f"{esc[r]:4.1f}% {inout(esc[r], bands[r]):3s}" for r in range(3))
            mcell = '-' if med is None else f"{med} {inout(med, MEDIAN_BAND)}"
            print(f"{bot:10s} | {cells} | {mcell}")
    print("\nPRE-REGISTERED VERDICT (hive v3 only): FAIL if (safe OR aware pooled > 80%) on BOTH maps, OR aware <= safe on BOTH maps.")
    pooled = {k: sum(v[0]) / 3 for k, v in res.items()}
    high = {mp: pooled[f'v3 {mp}', 'safe'] > 80 or pooled[f'v3 {mp}', 'aware'] > 80 for mp in ('house', 'ladder')}
    low = {mp: pooled[f'v3 {mp}', 'aware'] <= pooled[f'v3 {mp}', 'safe'] for mp in ('house', 'ladder')}
    fail = all(high.values()) or all(low.values())
    print(f"  >80% flag per map: {high}; aware<=safe per map: {low}")
    print(f"  VERDICT: {'FAIL' if fail else 'PASS'} (a PASS does not mean fun or proven training value; bots only)")
