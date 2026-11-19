"""Guard brain circuit (pure NAND, no latches) that must equal ref.predict bit for bit.

Inputs (136 bits, index = bit): 0..127 counters, 128..131 hist (LSB first), 132..135 legal mask.
Outputs (6 bits, in order): top0, top1, second0, second1, conf0, conf1.
"""
from gates import Net, muxtree

NIN = 136


def _ge3(net, a, b):
    """a >= b for 3-bit values given MSB first."""
    a2, a1, a0 = a; b2, b1, b0 = b
    gt = lambda x, y: net.AND(x, net.NOT(y))
    eq = lambda x, y: net.NOT(net.XOR(x, y))
    low = net.OR(gt(a1, b1), net.AND(eq(a1, b1), net.OR(a0, net.NOT(b0))))
    return net.OR(gt(a2, b2), net.AND(eq(a2, b2), low))


def _or_all(net, xs):
    r = xs[0]
    for x in xs[1:]:
        r = net.OR(r, x)
    return r


def _and_all(net, xs):
    r = xs[0]
    for x in xs[1:]:
        r = net.AND(r, x)
    return r


def build():
    net = Net(NIN)
    h = [net.inp(128 + k) for k in range(4)]
    legal = [net.inp(132 + m) for m in range(4)]
    # selected counters for the current context: c[m] = (low, high)
    c = [tuple(muxtree(net, h, [net.inp(8 * p + 2 * m + b) for p in range(16)]) for b in (0, 1))
         for m in range(4)]
    key = [(legal[m], c[m][1], c[m][0]) for m in range(4)]
    # beats[i][j]: i ranks above j (higher key, or equal key and lower index)
    beats = [[None] * 4 for _ in range(4)]
    for i in range(4):
        for j in range(i + 1, 4):
            beats[i][j] = _ge3(net, key[i], key[j])
            beats[j][i] = net.NOT(beats[i][j])
    top = [_and_all(net, [beats[m][j] for j in range(4) if j != m]) for m in range(4)]
    second = []
    for m in range(4):
        x, y, z = [beats[j][m] for j in range(4) if j != m]   # exactly one beats m
        second.append(net.AND(net.XOR(net.XOR(x, y), z), net.NOT(_and_all(net, [x, y, z]))))

    def index(onehot):
        return net.OR(onehot[1], onehot[3]), net.OR(onehot[2], onehot[3])

    def value(onehot, b):
        return _or_all(net, [net.AND(onehot[m], c[m][b]) for m in range(4)])

    t0, t1 = value(top, 0), value(top, 1)
    s0, s1 = value(second, 0), value(second, 1)
    d0 = net.XOR(t0, s0)                      # (t - s) mod 4
    borrow = net.AND(net.NOT(t0), s0)
    d1 = net.XOR(net.XOR(t1, s1), borrow)
    outs = [*index(top), *index(second), d0, d1]
    return net, outs


def eval_bits(net, outs, bits):
    s = net.sim(bits)
    v = [s[o] for o in outs]
    return v[0] | v[1] << 1, v[2] | v[3] << 1, v[4] | v[5] << 1


def to_bits(counters, hist, mask):
    return [(counters >> k) & 1 for k in range(128)] + \
           [(hist >> k) & 1 for k in range(4)] + [(mask >> k) & 1 for k in range(4)]


def gate_count(net, outs):
    return len(net.g) + 2 * len(outs)   # +2 per output for TAP-02 output finishing (NOT NOT)
