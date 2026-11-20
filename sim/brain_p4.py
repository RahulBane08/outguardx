"""ChipsP4: hive6 brain where each guard runs its OWN trained P4 chip (G1 ambusher, G2 chaser, G3 patrol),
or the one joint chip in all 3 slots.  Live inputs == train/data_p4 offline rows, column for column:
  per-role chip  : F_6 + PF_6 + R_g            (names F+PF+R[g] from data_p4.feature_names(6))
  joint chip     : F_6 + PF_6 + 22-bit role block (R_g zero padded) + 3-bit role one-hot (train_p4.joint_input)
F_6 = data.featurize F with the last-move block widened from 4 to 6 moves; PF_6 = personal notebooks whose
context 0 is the last 6 moves (H padded).  Reuses brain_m3l (features/eval_chip/decide) and data_p4 (role_bits,
last_onehots).  cs = (personal notebook triple, last6 of THIS run); last6 is reset when st['turn'] == 0.
off = guards that keep the M0 base view (no chip, no cost).  memory=False: notebooks stay 0 and never learn.
"""
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import ref
from ref import H
import brain_m3l as B
import data_p4 as DP

RES = os.path.join(HERE, 'train', 'results_p4')
NF6 = 150                      # F with last4 = 150 columns (B.features: F then 36 PF)


def load_chips(names=('G1', 'G2', 'G3')):
    return [B.load_chip(os.path.join(RES, f'chip_{n}.json')) for n in names]


def load_joint():
    c = B.load_chip(os.path.join(RES, 'chip_joint.json'))
    return [c, c, c]


class ChipsP4:
    def __init__(self, chips, off=(), memory=True, hist=True):
        assert len(chips) == 3
        # hist=False (HISToff, out-of-distribution): last-6 one-hots blanked to 0 AND notebooks off (PF stays 0)
        self.chips = list(chips); self.off = set(off); self.hist = hist; self.memory = memory and hist
        fn = DP.feature_names(6)
        self.joint = ['joint_role=G1' in c['feature_names'] for c in chips]
        for g, c in enumerate(chips):
            want = (fn['F'] + fn['PF'] + [f'JR{i}' for i in range(22)] + [f'joint_role=G{i + 1}' for i in range(3)]
                    if self.joint[g] else fn['F'] + fn['PF'] + fn['R'][g])
            assert list(c['feature_names']) == want, f'chip {g} feature_names != data_p4 layout'
            assert c['n_in'] == len(want)
        self.dec = B.M3LBrain(chip=chips[0])
        self.last_bits = [None] * 3; self.last_out = [None] * 3
        self._key = None; self._val = None

    def new_state(self):
        return ((0, 0, 0), ())

    @staticmethod
    def _l6(st, cs):
        return cs[1] if st['turn'] > 0 else ()

    @staticmethod
    def _pctx(room, hist, l6):
        lk = ((H,) * 6 + tuple(l6))[-6:]
        c0 = 0
        for mv in lk:
            c0 = (c0 << 2) | mv
        return (c0, room * 16 + hist, room)

    def live_bits(self, M, st, nb, cs, base, P, g):
        """Input vector of guard g's chip, from live state."""
        l6 = self._l6(st, cs)
        b0 = B.features(M, st, nb, (0, 0, 0), base, P)[:NF6]
        F6 = b0[:8] + ([int(x) for x in DP.last_onehots(l6, 6)] if self.hist else [0] * 24) + b0[24:]
        ctx = self._pctx(st['room'], st['hist'], l6)
        PF = [int(x) for j in range(3) for m in range(4) for x in B.therm(ref.ctr(cs[0][j], ctx[j], m))]
        R = DP.role_bits(M, P, g, st['room'], st['opening'], base['mask'], st['pos'], st['w1'], st['w3'])
        if self.joint[g]:
            R = R + [0] * (22 - len(R)) + [int(g == i) for i in range(3)]
        if not self.hist:
            PF = [0] * len(PF)
        return F6 + PF + R

    def view(self, M, st, nb, cs, base, P):
        k = self._key
        if not (k and k[0] is st and k[1] is nb and k[2] is cs and k[3] is P):
            dec = {}
            for g in range(3):
                if g in self.off:
                    continue
                bits = self.live_bits(M, st, nb, cs, base, P, g)
                out = B.eval_chip(self.chips[g], bits)
                self.last_bits[g], self.last_out[g] = bits, out
                dec[g] = self.dec.decide(out, st['alert'], st['stun'][g], P)
            self._key = (st, nb, cs, P); self._val = dec
        dec = self._val
        top, sec, conf, cf = (list(base[x]) for x in ('top', 'second', 'conf', 'confident'))
        for g, d in dec.items():
            top[g], sec[g], conf[g], cf[g] = d
        v = dict(base)
        v['top'], v['second'], v['conf'], v['confident'] = tuple(top), tuple(sec), tuple(conf), tuple(cf)
        return v

    def learn(self, M, st_before, cs, move):
        l6 = self._l6(st_before, cs)
        pnb = cs[0]
        if self.memory:
            ctx = self._pctx(st_before['room'], st_before['hist'], l6)
            pnb = tuple(ref.learn(pnb[j], ctx[j], move) for j in range(3))
        return (pnb, (tuple(l6) + (move,))[-6:])
