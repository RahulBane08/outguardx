"""Independent check of brain_vectors.json. Exits 1 on any failure.

Run: python3 -I verify_brain_netlist.py <this folder>
Uses ONLY the JSON bytes: decodes TAP-02, simulates the gates, reads the last nOut signals,
unpacks the input bytes LSB-first back into (counters, hist, mask) and compares with ref.predict.
It never imports the circuit builder, so a builder bug and a serializer bug can't cancel out.
"""
import json, os, sys
folder = sys.argv[1] if len(sys.argv) > 1 else '.'
sys.path.insert(0, folder)
import ref

d = json.load(open(os.path.join(folder, 'brain_vectors.json')))
fails = []


def stop(msg):
    print('FAIL:', msg)
    sys.exit(1)

# ---- metadata: reject before simulating anything
n_in, n_out = d.get('nIn'), d.get('nOut')
if (n_in, n_out) != (136, 6): stop(f'interface must be 136 in / 6 out, got {n_in} / {n_out}')
ins, outs = d.get('inputs'), d.get('outputs')
if not isinstance(ins, list) or not isinstance(outs, list): stop('inputs/outputs missing')
if len(ins) != len(outs): stop(f'{len(ins)} inputs vs {len(outs)} outputs')
if len(ins) < 500: stop(f'too few vectors: {len(ins)}')
for k, (x, y) in enumerate(zip(ins, outs)):
    if not (isinstance(x, str) and x.startswith('0x') and len(x) == 2 + 2 * 17):
        stop(f'vector {k}: input must be exactly 17 bytes')
    if not (isinstance(y, int) and 0 <= y < 64): stop(f'vector {k}: output byte {y!r} not in 0..63')
nl = bytes.fromhex(d['netlist'][2:])
if not nl or len(nl) % 7: stop('netlist empty or length not a multiple of 7')
gates = []
for k in range(0, len(nl), 7):
    if nl[k] != 0: stop(f'gate {k//7}: opcode {nl[k]} != 0 (NAND)')
    a, b = int.from_bytes(nl[k+1:k+4], 'big'), int.from_bytes(nl[k+4:k+7], 'big')
    me = 2 + n_in + k // 7
    if not (a < me and b < me): stop(f'gate {k//7} reads signal {max(a, b)} >= its own {me}')
    gates.append((a, b))
if len(gates) != d.get('gates'): stop(f"gate count {len(gates)} != declared {d.get('gates')}")

bad = 0; evaluated = 0
for hexin, want in zip(ins, outs):
    evaluated += 1
    raw = bytes.fromhex(hexin[2:])
    bits = [(raw[i >> 3] >> (i & 7)) & 1 for i in range(n_in)]
    sig = [0, 1] + bits
    for a, b in gates:
        sig.append(1 - (sig[a] & sig[b]))
    got = sum(sig[len(sig) - n_out + k] << k for k in range(n_out))
    counters = sum(bits[i] << i for i in range(128))
    hist = sum(bits[128 + k] << k for k in range(4))
    mask = sum(bits[132 + k] << k for k in range(4))
    top, second, conf = ref.predict(counters, hist, mask)
    model = top | second << 2 | conf << 4
    bad += (got != want) or (want != model)
if evaluated != len(ins): fails.append(f'evaluated {evaluated} of {len(ins)} vectors')
if bad: fails.append(f'{bad} of {evaluated} vectors mismatch')

print(f"netlist gates={len(gates)} inputs={n_in} outputs={n_out} evaluated={evaluated} mismatches={bad}")
if fails:
    for f in fails[:10]: print('FAIL:', f)
    sys.exit(1)
print('PASS: TAP-02 bytes == ref.predict on every vector')
