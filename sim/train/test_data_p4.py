"""Tests for data_p4 (small corpus). Run: uv run --no-project --with numpy python3 -I test_data_p4.py"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import data, data_p4 as d4
from data_p4 import M, P

PT = 12
HELD = set(d4.TEST_FAM) | set(d4.VAL_FAM)


def test_determinism():
    t1, _ = d4.build_tables(PT)
    t2, _ = d4.build_tables(PT)
    for k in d4.DEPTHS:
        assert d4.table_hash(t1[k]) == d4.table_hash(t2[k]), f'depth {k}: two builds hash differently'
    print('a ok')


def test_leakage():
    tables, sp = d4.build_tables(PT)
    seen = {}
    for s, cs in sp.items():
        for c in cs:
            assert c['id'] not in seen, f"career {c['id']} in two splits: {seen[c['id']]} and {s}"
            seen[c['id']] = s
    assert len(seen) == PT * len(data.TYPES), 'careers lost or duplicated'
    def subs(c): return d4.subtypes(c['id']) if c['type'] == 'mixture' else ()
    assert any(c['type'] == 'mixture' and set(subs(c)) & HELD for c in sp['test'] + sp['val']), 'no held mixture to test'
    for c in sp['train']:
        assert c['type'] not in HELD, f"train has held-out family career {c['id']}"
        assert not set(subs(c)) & HELD, f"train mixture {c['id']} has held-out sub {subs(c)}"
    for c in sp['val']:
        assert c['type'] not in d4.TEST_FAM, f"val has test-held-out career {c['id']}"
        assert not set(subs(c)) & set(d4.TEST_FAM), f"val mixture {c['id']} has test-held-out sub {subs(c)}"
    assert {c['id'] for c in sp['val'] if c['type'] == 'timer'} == {f'timer#{i}' for i in range(PT)}, 'timer not all in val'
    for f in d4.TEST_FAM:
        assert {c['id'] for c in sp['test'] if c['type'] == f} == {f'{f}#{i}' for i in range(PT)}, f'{f} not all in test'
    for k in d4.DEPTHS:                                       # row-level split label agrees with career split
        t = tables[k]
        for s in ('train', 'val', 'test'):
            ids = set(t['cid'][t['split'] == s].tolist())
            assert ids == {c['id'] for c in sp[s]}, f'row split mismatch {s}'
    print('b ok')


def test_depth_features():
    careers = data.sim_corpus(2)[::2]                          # one career of every type, mixed order
    for c in careers:
        base = data.featurize(c); p = d4.featurize_p4(c)
        assert np.array_equal(p['PF'][3], base['PF']), f"k=3 PF differs from data.featurize ({c['id']})"
        assert np.array_equal(p['y'], base['y'])
        for k in d4.DEPTHS:
            Fk, F0 = p['F'][k], base['F']
            assert Fk.shape[1] == F0.shape[1] + 4 * (k - 4), 'width'
            assert np.array_equal(Fk[:, :8], F0[:, :8]), 'prefix changed'
            assert np.array_equal(Fk[:, 8 + 4 * k:], F0[:, 24:]), 'suffix changed'
            m = min(k, 4)
            assert np.array_equal(Fk[:, 8:8 + 4 * m], F0[:, 8:8 + 4 * m]), 'shared last-move columns changed'
        assert np.array_equal(p['F'][4], base['F']), 'k=4 F must equal data F'
    print('c ok')


def test_role_bits():
    # room 1 (Hall) A->3 R->0 S->2 H->1; G1 at 3 (REACH 1,3,5,6; DIST 0:2 2:2 1:1); waypoint g1_cycle[2]=5
    got = d4.role_bits(M, P, 0, 1, 1, 0b1111, (3, 4, 5), 2, 0)
    want = [1, 1, 1,   0, 0, 1,   0, 0, 1,   0, 1, 1] + [0] * 5 + [1] + [0] * 4
    assert got == want, f'G1 bits {got} != {want}'
    # West Stairs (6), opening 0: A stays put (d=6), R->3, S->5, H illegal -> zeros; G3 at 5, wp g3_patrol[1]=6
    got = d4.role_bits(M, P, 2, 6, 0, 0b0111, (3, 4, 5), 0, 1)
    want = [0, 1, 1,   0, 1, 1,   1, 1, 1,   0, 0, 0] + [0] * 6 + [1] + [0] * 3
    assert got == want, f'G3 bits {got} != {want}'
    got = d4.role_bits(M, P, 1, 1, 1, 0b1111, (3, 4, 5), 2, 0)   # G2 at 4: no waypoint block
    assert len(got) == 12, 'G2 must have 12 bits'
    print('d ok')


if __name__ == '__main__':
    test_determinism(); test_leakage(); test_depth_features(); test_role_bits()
    print('ALL PASS')
