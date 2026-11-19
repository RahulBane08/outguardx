"""Round-trip test of rules.json. Run: python3 -I test_rules_vectors.py [rules.json]
(1) decode every vector to hive6 structures, re-run hive6.resolve (M0, 'hive3'), assert every encoded field equal
    (illegal vectors must raise AssertionError); (2) every required tag appears >= 1; prints counts; last line PASS/FAIL.
Imports hive6 + encoders from the folder this file lives in (so a scratch copy tests its own, mutated, rules)."""
import json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_rules_vectors as X
import hive6
from hive6 import M0

path = sys.argv[1] if len(sys.argv) > 1 else X.OUT
doc = json.load(open(path))
fails = []
TAGS = ['illegal_move', 'chute', 'stairs_no_hide', 'gate_open', 'gate_cancel', 'gate_exit', 'end_catch', 'swap_catch',
        'catch_to_cell_g2_home', 'three_catches', 'timeout_24', 'escape', 'danger_up', 'stun', 'lockdown',
        'notebook_update', 'last4_across_catch', 'dice_random_roll', 'dice_forecast_roll', 'dice_boundary']

def cmp(v, name, names, want, got):
    for i, (w, g) in enumerate(zip(want, got)):
        if w != g:
            fails.append(f"vector {v['id']} ({v['source']}, map {v['map']}, tags {v['tags']}): {name}[{i}]={names[i]} json={w} recomputed={g}")
    if len(want) != len(got): fails.append(f"vector {v['id']}: {name} length")

counts = {}
for v in doc['vectors']:
    M = X.MAPS[v['map']]
    st = X.dec_state(v['state_before']); nb = X.dec_nb(v['notebooks']); cs = X.dec_cs(v['cs'])
    if X.enc_state(st) != v['state_before']: fails.append(f"vector {v['id']}: state_before not round-trippable")
    seed = int(v['seed'], 16)
    assert len(v['seed']) == 66
    for t in v['tags']: counts[t] = counts.get(t, 0) + 1
    try:
        a, nb1, cs1, ev = hive6.resolve(M, st, nb, cs, v['move'], seed, X.P, M0, 'hive3')
    except AssertionError:
        if not v['illegal']: fails.append(f"vector {v['id']}: json says legal, resolve reverted")
        continue
    if v['illegal']: fails.append(f"vector {v['id']}: json says illegal, resolve accepted"); continue
    cmp(v, 'state_after', X.STATE_FIELDS, v['state_after'], X.enc_state(a))
    cmp(v, 'notebooks_after', ['G1', 'G2', 'G3'], v['notebooks_after'], X.enc_nb(nb1))
    cmp(v, 'cs_after', [], v['cs_after'], X.enc_cs(cs1))
    cmp(v, 'events', X.EV_FIELDS, v['events'], X.enc_events(ev))
print(len(doc['vectors']), 'vectors')
for t in TAGS:
    print(f'  {t}: {counts.get(t, 0)}')
    if counts.get(t, 0) < 1: fails.append(f'tag {t} missing')
for f in fails[:15]: print('FAIL', f)
print(f'({len(fails)} failures)') if fails else None
print('FAIL' if fails else 'PASS')
sys.exit(1 if fails else 0)
