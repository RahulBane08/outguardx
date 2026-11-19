"""Prints the constant tables BrainM3L.sol embeds (house map only). Deterministic, stdlib only.
Run: python3 -I gen_m3l_tables.py
PHASE_DIST: byte (room*2 + opening) = brain_m3l._phase_dist(HOUSE, DEFAULT)[room, opening]; 99 where Python has no key
(exit rooms with opening=1).  REACH is not generated: BrainM3L reads OutguardRules.REACH."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hive6, brain_m3l as B
from maps import HOUSE as M

PD = B._phase_dist(M, hive6.DEFAULT)
tab = bytes(PD.get((r, o), 99) for r in range(10) for o in (0, 1))
print('PHASE_DIST = hex"%s"' % tab.hex())
