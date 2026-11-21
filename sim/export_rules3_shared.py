"""Export rules3_shared vectors: the 60 CONSTRUCTED rules3 rows rebuilt with ONE shared personal notebook (P2 J3, Codex round 6).

The contracts keep one personal triple per player for all three guards (E1). The original rules3 constructed rows gave every guard
a different triple (3 career snapshots) and so cannot be replayed through the Brains. Here every guard of a row holds the SAME
triple (one career snapshot's), and every expected result (state_after, notebooks_after, personal_after, chip_in/out, events) is
recomputed by hive6.resolve with the same Chips3 brain. Same row format as rules3.json (see its encoding note); only the 60
constructed rows, ids 0..59, career -1 / run -1.

Run:  python3 -I export_rules3_shared.py [out.json]     (stdlib only; deterministic; reuses export_rules3_vectors helpers)
Default out: ../contracts/test/vectors/rules3_shared.json
"""
import json, os, random, sys, hashlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_rules_vectors as X
import export_rules3_vectors as E
import hive6
from ref import ACTIVE
from brain3 import Chips3
from export_m3l_vectors import player

OUT = os.path.join(HERE, '..', 'contracts', 'test', 'vectors', 'rules3_shared.json')
N = 60


def career_snaps():
    """the career phase of export_rules3_vectors.build(), same rng stream: the (state, notebooks, personal) snapshots"""
    brain = Chips3()
    rng = random.Random(20261120)
    snaps = []
    kinds = ['habit', 'loose', 'random', 'dodger', 'gater', 'dodger']
    probe = Chips3()
    for c in range(E.NCAREERS):
        kind = kinds[c % len(kinds)]
        pl = player(rng, kind if kind in ('habit', 'loose') else 'random')
        nb = hive6.new_nb(); cs = brain.new_state()
        nruns = rng.randint(2, 4)
        forfeit_run = rng.randrange(nruns) if c % 3 == 0 else -1
        for run in range(nruns):
            s = hive6.new_run(E.M)
            ff_turn = rng.randint(3, 10) if run == forfeit_run else -1
            while s['status'] == ACTIVE:
                if s['turn'] == ff_turn:
                    s = E.forfeit(s)
                    break
                lg = X.legal(E.M, s)
                mv = pl(lg, s['turn'], s['last4'])
                if kind == 'dodger':
                    sc = {m: sum(hive6.resolve(E.M, s, nb, cs, m, rng.getrandbits(256), E.P, probe, 'hive3')[3]['caught'] for _ in range(6)) for m in lg}
                    best = min(sc.values())
                    pick = [m for m in lg if sc[m] == best]
                    mv = 0 if (s['room'] in E.M.stairs and 0 in pick) else rng.choice(pick)
                if kind == 'gater' and s['room'] in E.M.stairs and 0 in lg and rng.random() < .9: mv = 0
                sd = rng.getrandbits(256)
                a, nb1, cs1, ev, row = E.resolve_row(brain, s, nb, cs, mv, sd)
                snaps.append((s, nb, cs))
                s, nb, cs = a, nb1, cs1
    return brain, rng, snaps


def build():
    brain, rng, snaps = career_snaps()
    for _s, _nb, cs in snaps:
        assert cs[0] == cs[1] == cs[2], 'career personal copies are equal (shared notebook)'
    nz = [x for x in snaps if any(g != (0, 0, 0) for g in x[2])]
    rows = []
    for _ in range(N):
        st0, nb0, _c = rng.choice(snaps)
        t = rng.choice(nz)[2][0]
        cs = (t, t, t)                       # ONE shared personal triple for all three guards
        ms = X.mutate(E.M, st0, rng)
        mv = rng.choice(X.legal(E.M, ms)); sd = rng.getrandbits(256)
        a, nb1, cs1, ev, row = E.resolve_row(brain, ms, nb0, cs, mv, sd)
        assert cs1[0] == cs1[1] == cs1[2], 'guards learned the same words'
        row.update(kind='resolve', source='constructed', career=-1, run=-1, turn=ms['turn'],
                   tags=E.row_tags(ms, a, ev, mv, nb0, nb1, cs, row, -1))
        rows.append(row)
    for i, r in enumerate(rows): r['id'] = i
    return rows


def export(out):
    rows = build()
    cnt = E.counts(rows)
    top = dict(encoding=__doc__.split('\n\n')[0] + ' ' + E.ENCODING, state_fields=X.STATE_FIELDS, event_fields=X.EV_FIELDS,
               moves={'A': 0, 'R': 1, 'S': 2, 'H': 3}, status={'ACTIVE': 0, 'ESCAPED': 1, 'CAUGHT': 2, 'TIMEOUT': 3}, vectors=rows)
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, 'w') as f:
        json.dump(top, f, sort_keys=True, separators=(',', ':'))
    return rows, cnt


if __name__ == '__main__':
    out = sys.argv[1] if len(sys.argv) > 1 else OUT
    rows, cnt = export(out)
    print(json.dumps(cnt, sort_keys=True)); print(len(rows), 'rows', os.path.getsize(out), 'bytes')
    print('sha256', hashlib.sha256(open(out, 'rb').read()).hexdigest())
