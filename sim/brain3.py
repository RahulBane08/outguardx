"""Chips3: hive6 brain where ALL 3 guards run the M3-L chip, each with its OWN personal notebooks.

cs = (cs_G1, cs_G2, cs_G3); each cs_g is a brain_m3l personal triple (last3 / room x hist / room).
Every guard learns every resolved move from the pre-move state. Reuses brain_m3l, no copies.
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import brain_m3l as B
from export_m3l_vectors import pack
from ref import CAUGHT


def forfeit(st):
    """Forfeit: only sets status CAUGHT; nothing is learned."""
    return dict(st, status=CAUGHT)


class Chips3:
    def __init__(self, chip=None):
        self.m = B.M3LBrain(guards=(0, 1, 2), chip=chip)
        self.chip = self.m.chip
        self.last_in = [None] * 3
        self.last_out = [None] * 3

    def new_state(self):
        return ((0, 0, 0),) * 3

    def view(self, M, st, nb, cs, base, P):
        top, sec, conf, cf = (list(base[k]) for k in ('top', 'second', 'conf', 'confident'))
        for g in range(3):
            bits = B.features(M, st, nb, cs[g], base, P)
            out = B.eval_chip(self.chip, bits)
            self.last_in[g], self.last_out[g] = pack(bits), out
            top[g], sec[g], conf[g], cf[g] = self.m.decide(out, st['alert'], st['stun'][g], P)
        v = dict(base)
        v['top'], v['second'], v['conf'], v['confident'] = tuple(top), tuple(sec), tuple(conf), tuple(cf)
        return v

    def learn(self, M, st_before, cs, move):
        return tuple(self.m.learn(M, st_before, cs[g], move) for g in range(3))
