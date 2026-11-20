"""P4 round 2: two NEW test-only bot types, contrarian and humanlike. One new_params/act entry point
(`new_params`, `act`) is used by BOTH data generation (data.sim_career pol=) and closed-loop eval
(eval_p4.play_career pol=). Every other type is delegated to data.py untouched. LOCAL ONLY.
"""
import os, sys, random
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import data as D                                              # noqa: E402
from data import X, M, legal, route                           # noqa: E402

NEW_TYPES = ('contrarian', 'humanlike')
TYPES_R2 = D.TYPES + NEW_TYPES                                # appended: D.TYPES.index unchanged
BASE9 = D.TYPES[:-1]                                          # mixtures never sample the new bots
assert len(BASE9) == 9 and D.BASE == BASE9 and not set(NEW_TYPES) & set(BASE9)


# ---------------------------------------------------------------- humanlike: backoff n-gram on human logs
_NG = {}


def human_decisions():
    """(last-moves-this-run, room, move) for every decision in the two HUMAN logs (same files as real_corpus)."""
    cs = D.load_log(os.path.join(D.SIM, 'playtest3_log.jsonl'), 'human_hive3')
    cs += D.load_log(os.path.join(D.SIM, 'playtest_log.jsonl'), 'human_old')
    return [(r['last'], r['room'], r['label']) for c in cs for r in c['recs']]


def ngram():
    if not _NG:
        for last, room, mv in human_decisions():
            keys = [('l', k, tuple(last[-k:])) for k in (3, 2, 1) if len(last) >= k] + [('r', room), ('all',)]
            for key in keys:
                _NG.setdefault(key, [0, 0, 0, 0])[mv] += 1
    return _NG


def human_move(room, last, L, rng):
    ng = ngram()
    keys = [('l', k, tuple(last[-k:])) for k in (3, 2, 1) if len(last) >= k] + [('r', room), ('all',)]
    for key in keys:                                          # back off while the context count is 0
        c = ng.get(key)
        if c and sum(c) > 0:
            break
    else:
        c = [0, 0, 0, 0]
    return rng.choices(L, [c[m] + 0.5 for m in L])[0]


# ---------------------------------------------------------------- entry points
def new_params(ptype, rng):
    if ptype not in NEW_TYPES:
        return D.new_params(ptype, rng)
    p = D.new_params('habitual', rng)                         # perm, exit, ... drawn exactly like habitual
    p['type'] = ptype
    if ptype == 'contrarian':
        p['eps'] = rng.uniform(0.05, 0.30)
    return p


def contrarian_move(p, st, lk):
    v = lk[0]
    guard_rooms = set(st['pos'])
    traps = {v['T'][g] for g in range(len(v['T'])) if v['confident'][g]}
    tops, seconds = set(v['top']), set(v['second'])
    rank = lambda m: 2 if m in tops else 1 if m in seconds else 0
    return min(legal(v), key=lambda m: (X.dest(st, m) in guard_rooms, X.dest(st, m) in traps,
                                        rank(m), p['perm'].index(m)))


def act(p, st, lk, nb, mem, pmem, rng):
    t = p['type']
    if t not in NEW_TYPES:
        return D.act(p, st, lk, nb, mem, pmem, rng)
    v = lk[0]
    if t == 'contrarian':
        if rng.random() < p['eps']:
            return route(st, v, X.PD, p['perm'])
        return contrarian_move(p, st, lk)
    mv = human_move(st['room'], pmem.setdefault('mv', []), legal(v), rng)
    pmem['mv'].append(mv)                                     # pmem is reset every run, as moves_run is
    return mv
