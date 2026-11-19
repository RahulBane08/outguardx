"""Export the guard brain as a TAP-02 netlist plus test vectors for a future fork test.

Run: python3 -I export_brain.py <this folder>      WRITES brain_vectors.json in that folder.

TAP-02 (same as spike/ml/mindchip.py): each gate = 0x00 + a (3 bytes big-endian) + b (3 bytes).
Signals: 0 = const 0, 1 = const 1, 2..137 = the 136 inputs, then one signal per gate in order.
Outputs = the LAST nOut signals, so each output is finished with two fresh NANDs (NOT NOT).
eval input packing (documented by Cerebr, used in anthill ChipVectors): input i = (byte[i>>3] >> (i&7)) & 1.
Output byte: bit k = output k (top0, top1, second0, second1, conf0, conf1).
"""
import json, os, random, sys
sys.path.insert(0, sys.argv[1] if len(sys.argv) > 1 else '.')
import ref
from brain_circuit import build, to_bits, NIN

NOUT = 6


def finished_net():
    net, outs = build()
    # fresh gates (bypassing the NOT cache): all first inversions, then all second ones,
    # so the 6 outputs are the last 6 signals, in order
    inv = [net.nand(o, o) for o in outs]
    final = [net.nand(x, x) for x in inv]
    assert final == list(range(2 + NIN + len(net.g) - NOUT, 2 + NIN + len(net.g)))
    return net, final


def tap02(net):
    return b''.join(b'\x00' + a.to_bytes(3, 'big') + b.to_bytes(3, 'big') for a, b in net.g)


def pack_inputs(counters, hist, mask):
    bits = to_bits(counters, hist, mask)
    out = bytearray((NIN + 7) // 8)
    for i, v in enumerate(bits):
        out[i >> 3] |= v << (i & 7)
    return bytes(out)


def expected_byte(counters, hist, mask):
    top, second, conf = ref.predict(counters, hist, mask)
    return top | second << 2 | conf << 4


def vectors(n_random=512):
    rng = random.Random(196)
    vs = []
    # every legal mask the game can produce, in every context, with game-like counters
    room_masks = sorted({ref.legal_mask(r) for r in ref.MAP})
    for mask in room_masks:
        for hist in range(16):
            vs.append((rng.getrandbits(128), hist, mask))
    # ties, single-legal and empty masks, saturated counters
    for hist in (0, 5, 15):
        for mask in (0, 1, 8, 15):
            for sel in (0x00, 0xFF, 0x55, 0xAA, 0x1B, 0xE4):
                c = rng.getrandbits(128) & ~(0xFF << (8 * hist)) | (sel << (8 * hist))
                vs.append((c, hist, mask))
    for _ in range(n_random):
        vs.append((rng.getrandbits(128), rng.randrange(16), rng.randrange(16)))
    return vs


if __name__ == '__main__':
    folder = sys.argv[1] if len(sys.argv) > 1 else '.'
    net, final = finished_net()
    vs = vectors()
    data = {
        'nIn': NIN, 'nOut': NOUT, 'gates': len(net.g),
        'netlist': '0x' + tap02(net).hex(),
        'inputs': ['0x' + pack_inputs(*v).hex() for v in vs],
        'outputs': [expected_byte(*v) for v in vs],
        'note': 'output byte bit k = output k: top0 top1 second0 second1 conf0 conf1; generated from ref.py',
    }
    path = os.path.join(folder, 'brain_vectors.json')
    with open(path, 'w') as f:
        json.dump(data, f)
    print(f"wrote {path}: gates={len(net.g)} netlist={len(net.g)*7} bytes vectors={len(vs)} "
          f"est gas/eval ~{len(net.g)*2400/1e6:.2f}M (2.4k/gate) / ~{(50000+2500*len(net.g))/1e6:.2f}M (Cerebr formula)")
