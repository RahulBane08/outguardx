"""Prints the constant tables BrainP4 reads from OutguardRules (house map) and checks them against the Python map.
Run: python3 -I gen_p4_tables.py [path/to/OutguardRules.sol]
BrainP4 / role_bits needs REACH (bitmask per room), DIST[target*10 + x] (guard-graph BFS distance, 99 = missing),
g1_cycle and g3_patrol. They already live in OutguardRules.sol; this script regenerates them from sim/maps.py and exits
non-zero if the Solidity constants differ (so a hand-typed table can never drift)."""
import os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from maps import HOUSE as M

N = 10
reach = 0
for r in range(N):
    for d in M.REACH[r]:
        reach |= 1 << (16 * r + d)
dist = bytes(M.DIST[x].get(t, 99) for t in range(N) for x in range(N))      # [target*10 + x]
g1 = bytes(M.g1_cycle)
g3 = bytes(M.g3_patrol)
print('REACH   = 0x%x' % reach)
print('DIST    = hex"%s"' % dist.hex())
print('G1_CYCLE = hex"%s"' % g1.hex())
print('G3_PATROL = hex"%s"' % g3.hex())
default = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'contracts', 'src', 'OutguardRules.sol')
src = open(sys.argv[1] if len(sys.argv) > 1 else default).read().replace('\n', ' ')
def grab(name):
    m = re.search(name + r'\s*=\s*(0x[0-9a-fA-F_]+|hex"[0-9a-f]*")', src)
    assert m, name
    v = m.group(1)
    return int(v.replace('_', ''), 16) if v.startswith('0x') else bytes.fromhex(v[4:-1])
ok = (grab('REACH') == reach, grab('DIST') == dist, grab('G1_CYCLE') == g1, grab('G3_PATROL') == g3)
print('matches OutguardRules.sol (REACH, DIST, G1_CYCLE, G3_PATROL):', ok)
sys.exit(0 if all(ok) else 1)
