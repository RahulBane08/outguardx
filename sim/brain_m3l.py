"""M3LBrain: hive6 brain plugin driven by the frozen M3-L 'guard' chip (train/results/chip_M3-L_guard.json).

Per decision it builds the exact input vector train/data.py featurize() builds (F + PF, same order as the
JSON feature_names) from live hive6 state, evaluates the frozen NAND netlist (pure python), and for each
chip guard sets top = out & 3, conf = out >> 4, confident = conf >= thr and not stun[g]
(thr = max(1, P['thr'] - 1 if alert >= 2), i.e. 2, or 1 when alert >= 2: hive2's rule).  'second' = (out >> 2) & 3, the chip's own
second choice (guard head bit layout: top0 top1 second0 second1 conf0 conf1, LSB first; train.compile_net).  T is recomputed by hive6.briefing.  Personal counters (3 ref-style notebooks: last 3 moves,
room x hist, room) live in cs, update on every resolved move, persist across runs, never decay.

Self-contained: imports only the game modules, not train/.  No retraining; the chip is loaded from JSON.
"""
import os, json
import sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ref, hive, hive3
from ref import A, R, S, H
from hive3 import G1, G2, G3

CHIP_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'train', 'results', 'chip_M3-L_guard.json')
NROOM = 10
_PD = {}


def load_chip(path=CHIP_PATH):
    """-> dict(n_in, gates[(a,b)], outputs[signal ids], conf_t, feature_names). Signals: 0=0, 1=1, 2.. inputs, then gates."""
    b = json.load(open(path))
    raw = bytes.fromhex(b['netlist'][2:])
    assert len(raw) == 7 * b['gates'] and b['head'] == 'guard' and b['nOut'] == 6
    gates = []
    for i in range(b['gates']):
        rec = raw[7 * i:7 * i + 7]
        assert rec[0] == 0
        gates.append((int.from_bytes(rec[1:4], 'big'), int.from_bytes(rec[4:7], 'big')))
    last = 1 + b['nIn'] + len(gates)           # id of the final gate
    outputs = list(range(last - b['nOut'] + 1, last + 1))   # outputs = the last nOut gates (train.compile_net)
    return dict(n_in=b['nIn'], gates=gates, outputs=outputs, conf_t=tuple(b['conf_t']),
                feature_names=b['feature_names'])


def eval_chip(chip, bits):
    """One input vector (iterable of 0/1) -> packed int, outputs LSB first (== train.simulate)."""
    s = [0, 1] + [int(x) & 1 for x in bits]
    assert len(s) == 2 + chip['n_in']
    ap = s.append
    for a, b in chip['gates']:
        ap(1 ^ (s[a] & s[b]))
    return sum(s[f] << i for i, f in enumerate(chip['outputs']))


def _phase_dist(M, P):
    key = (id(M), id(P))
    if key not in _PD:
        d = {(e, 0): 0 for e in M.exits}
        for r in M.moves:
            d[r, 0] = d[r, 1] = 99
        for _ in range(3 * M.N):
            for r in M.moves:
                for o in (0, 1):
                    for m in range(4):
                        x = hive3.dest3(M, r, m, o, P)
                        if x is None:
                            continue
                        no = int(P['opening'] and r in M.stairs and m == A and not o and x == r)
                        d[r, o] = min(d[r, o], 1 + d[x, no])
        _PD[key] = d
    return _PD[key]


def therm(c):
    return (c >= 1, c >= 2, c >= 3)


def pctx_of(room, hist, last4):
    l3 = ((H,) * 3 + tuple(last4))[-3:]
    return ((l3[0] << 4) | (l3[1] << 2) | l3[2], room * 16 + hist, room)


def features(M, st, nb, cs, base, P):
    """F + PF exactly as data.featurize, from live state.  base = hive3.briefing view (M0 guards).
    last_slots exists only so the mutation test can drop one last-move slot."""
    room, o, mask, hist = st['room'], st['opening'], base['mask'], st['hist']
    last = tuple(st['last4']); pos = st['pos']; stun = st['stun']
    cv = [[ref.ctr(nb[g], hive.CTX[g](hist, room), m) for m in range(4)] for g in range(3)]
    f = [room == r for r in range(8)]
    for k in (1, 2, 3, 4):
        mv = last[-k] if len(last) >= k else None
        f += [mv == m for m in range(4)]
    f += [o] + [st['turn'] >= t for t in (1, 2, 4, 6, 8, 12, 16, 20)]
    f += [st['catches'] >= 1, st['catches'] >= 2, st['alert'] >= 1, st['alert'] >= 2, st['alert'] >= 3]
    f += [pos[g] == r for g in range(3) for r in range(NROOM)] + list(stun)
    f += [(mask >> m) & 1 for m in range(4)]
    PD = _phase_dist(M, P)
    pd0 = PD[room, o]
    for m in range(4):
        d = hive3.dest3(M, room, m, o, P)
        if d is None and (mask >> m) & 1:
            d = room
        if d is None:
            f += [0] * 6
            continue
        nreach = sum(d in M.REACH[pos[g]] for g in range(3))
        nx = (d, int(room in M.stairs and m == A and not o and d == room))
        f += [any(pos[g] == d for g in range(3)), nreach >= 1, nreach >= 2,
              any(base['confident'][g] and base['T'][g] == d for g in range(3)),
              PD.get(nx, 99) < pd0, d in M.exits]
    f += [x for g in range(3) for m in range(4) for x in therm(cv[g][m])]
    f += [base['top'][g] == m for g in range(3) for m in range(4)] + list(base['confident'])
    ctx = pctx_of(room, hist, last)
    f += [x for k in range(3) for m in range(4) for x in therm(ref.ctr(cs[k], ctx[k], m))]
    return [int(x) for x in f]


def thr_for(P, alert):
    return max(1, P['thr'] - (1 if alert >= 2 else 0))


class M3LBrain:
    def __init__(self, guards=(G2,), chip=None):
        self.guards = tuple(guards)
        self.chip = chip or load_chip()
        self.last_bits = None; self.last_out = None

    def new_state(self):
        return (0, 0, 0)                       # personal notebooks: last3 / room x hist / room

    def decide(self, out, alert, stun, P):
        """chip output int -> (top, second, conf, confident)."""
        top, second, conf = out & 3, (out >> 2) & 3, (out >> 4) & 3
        return top, second, conf, conf >= thr_for(P, alert) and not stun

    def view(self, M, st, nb, cs, view, P):
        bits = features(M, st, nb, cs, view, P)
        out = eval_chip(self.chip, bits)
        self.last_bits, self.last_out = bits, out
        v = dict(view)
        top, sec, conf, cf = (list(view[k]) for k in ('top', 'second', 'conf', 'confident'))
        for g in self.guards:
            top[g], sec[g], conf[g], cf[g] = self.decide(out, st['alert'], st['stun'][g], P)
        v['top'], v['second'], v['conf'], v['confident'] = tuple(top), tuple(sec), tuple(conf), tuple(cf)
        return v

    def learn(self, M, st_before, cs, move):
        ctx = pctx_of(st_before['room'], st_before['hist'], st_before['last4'])
        return tuple(ref.learn(cs[k], ctx[k], move) for k in range(3))
