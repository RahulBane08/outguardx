"""Export rules3 vectors: hive6.resolve with Chips3 (all 3 guards M3-L chip, own personal notebooks), planner 'hive3', HOUSE.

Run:  python3 -I export_rules3_vectors.py [out.json]     (stdlib only; deterministic)
Default out: ../contracts/test/vectors/rules3.json
"""
import json, os, random, sys, hashlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_rules_vectors as X
import hive6
from ref import ACTIVE
from maps import HOUSE
from brain3 import Chips3, forfeit
from export_m3l_vectors import player

NW = ((0, 2), (2, 4), (6, 1))       # copied from check_fork_chips.py (that module has no __main__ guard, cannot be imported)


def words_to_cs(w):
    return tuple(sum(w[b + i] << (256 * i) for i in range(n)) for b, n in NW)


def cs_to_words(cs):
    mask = (1 << 256) - 1
    return [(cs[k] >> (256 * i)) & mask for k in range(3) for i in range(NW[k][1])]

M, P = HOUSE, hive6.DEFAULT
OUT = os.path.join(HERE, '..', 'contracts', 'test', 'vectors', 'rules3.json')
NCAREERS = 18
COVER = dict(caught=10, three_catches=3, lockdown=5, escape=3, timeout_24=3, forfeit=3,
             guards_differ=20, personal_cross_run=10, stun=5)

ENCODING = """rules3 vectors: hive6.resolve(HOUSE, P=hive6.DEFAULT, planner 'hive3') with ALL 3 guards on the M3-L chip, each guard with its
OWN personal notebooks. Every guard learns every resolved move from the pre-move state; forfeit only sets status CAUGHT, nothing learned.
Row: id (index), kind ('resolve'|'forfeit'), source ('career'|'constructed'), career (index, -1 constructed), run (0-based in career, -1
constructed), turn (state_before turn), tags (sorted list).
state_before/state_after: 21 ints (export_rules_vectors STATE layout, see state_fields). notebooks/notebooks_after: 3 hex (G1,G2,G3 ref notebooks).
personal/personal_after: 21 hex words, guard-major, 7 per guard (Solidity OutguardChips.personal[player][layout][g]); per guard words
0-1 = notebook0 (last3), 2-5 = notebook1 (room x hist), 6 = notebook2 (room); word i of a notebook is its i-th 256-bit limb, low limb first
(check_fork_chips.cs_to_words / words_to_cs).
move (0 A,1 R,2 S,3 H), seed (bytes32 hex). chip_in[3]: per-guard 186 feature bits packed ('0x' + 24 bytes little-endian, bit i = feature i);
chip_out[3]: per-guard chip byte (top=out&3, second=(out>>2)&3, conf=out>>4; confident = conf>=max(1,thr-(alert>=2)) and not stun[g]).
events[55]: enc_events (see event_fields); guard g top/second/conf/confident come from chip g.
Forfeit rows: state_after = state_before with status=CAUGHT(2); notebooks/personal unchanged; move=0, seed 0x0; no chip_in/chip_out/events.
Chaining: within a run state_before == previous state_after, notebooks/personal likewise; a new run = hive6.new_run with notebooks and personal carried.
Constructed rows: state = X.mutate(career state), personal[g] from 3 different career snapshots.
tags: X.tags_of plus forfeit, guards_differ (chip_out not all equal), personal_cross_run (run>0 and personal_before nonzero), caught (event caught)."""


def enc_pers(cs): return [hex(w) for g in range(3) for w in cs_to_words(cs[g])]
def dec_pers(a): return tuple(words_to_cs([int(x, 16) for x in a[7 * g:7 * g + 7]]) for g in range(3))


def resolve_row(brain, st, nb, cs, move, seed):
    a, nb1, cs1, ev = hive6.resolve(M, st, nb, cs, move, seed, P, brain, 'hive3')
    return a, nb1, cs1, ev, dict(
        state_before=X.enc_state(st), notebooks=X.enc_nb(nb), personal=enc_pers(cs), move=move, seed=X.enc_seed(seed),
        chip_in=list(brain.last_in), chip_out=list(brain.last_out), state_after=X.enc_state(a),
        notebooks_after=X.enc_nb(nb1), personal_after=enc_pers(cs1), events=X.enc_events(ev))


def row_tags(st, a, ev, move, nb, nb1, cs, row, run):
    t = X.tags_of(M, 0, st, a, ev, move, nb, nb1)
    if ev['caught']: t.add('caught')
    if len(set(row['chip_out'])) > 1: t.add('guards_differ')
    if run > 0 and any(g != (0, 0, 0) for g in cs): t.add('personal_cross_run')
    return sorted(t)


def build():
    brain = Chips3()
    rng = random.Random(20261120)
    rows, snaps = [], []
    kinds = ['habit', 'loose', 'random', 'dodger', 'gater', 'dodger']
    probe = Chips3()
    for c in range(NCAREERS):
        kind = kinds[c % len(kinds)]
        pl = player(rng, kind if kind in ('habit', 'loose') else 'random')
        nb = hive6.new_nb(); cs = brain.new_state()
        nruns = rng.randint(2, 4)
        forfeit_run = rng.randrange(nruns) if c % 3 == 0 else -1
        for run in range(nruns):
            s = hive6.new_run(M)
            ff_turn = rng.randint(3, 10) if run == forfeit_run else -1
            while s['status'] == ACTIVE:
                if s['turn'] == ff_turn:
                    a = forfeit(s)
                    rows.append(dict(kind='forfeit', source='career', career=c, run=run, turn=s['turn'], tags=['forfeit'],
                                     state_before=X.enc_state(s), notebooks=X.enc_nb(nb), personal=enc_pers(cs), move=0,
                                     seed='0x%064x' % 0, state_after=X.enc_state(a), notebooks_after=X.enc_nb(nb),
                                     personal_after=enc_pers(cs)))
                    s = a
                    break
                lg = X.legal(M, s)
                mv = pl(lg, s['turn'], s['last4'])
                if kind == 'dodger':                 # lookahead: fewest catches over 6 random seeds; ties -> stairs A, else random
                    sc = {m: sum(hive6.resolve(M, s, nb, cs, m, rng.getrandbits(256), P, probe, 'hive3')[3]['caught'] for _ in range(6)) for m in lg}
                    best = min(sc.values())
                    pick = [m for m in lg if sc[m] == best]
                    mv = 0 if (s['room'] in M.stairs and 0 in pick) else rng.choice(pick)
                if kind == 'gater' and s['room'] in M.stairs and 0 in lg and rng.random() < .9: mv = 0   # press A on stairs: open gate, then exit
                sd = rng.getrandbits(256)
                a, nb1, cs1, ev, row = resolve_row(brain, s, nb, cs, mv, sd)
                row.update(kind='resolve', source='career', career=c, run=run, turn=s['turn'],
                           tags=row_tags(s, a, ev, mv, nb, nb1, cs, row, run))
                rows.append(row); snaps.append((s, nb, cs))
                s, nb, cs = a, nb1, cs1
    nz = [x for x in snaps if any(g != (0, 0, 0) for g in x[2])]
    for _ in range(60):
        st0, nb0, _c = rng.choice(snaps)
        ps = rng.sample(nz, 3)
        cs = tuple(p[2][g] for g, p in enumerate(ps))
        ms = X.mutate(M, st0, rng)
        mv = rng.choice(X.legal(M, ms)); sd = rng.getrandbits(256)
        a, nb1, cs1, ev, row = resolve_row(brain, ms, nb0, cs, mv, sd)
        row.update(kind='resolve', source='constructed', career=-1, run=-1, turn=ms['turn'],
                   tags=row_tags(ms, a, ev, mv, nb0, nb1, cs, row, -1))
        rows.append(row)
    for i, r in enumerate(rows): r['id'] = i
    return rows


def counts(rows):
    cnt = {}
    for r in rows:
        for t in r['tags']: cnt[t] = cnt.get(t, 0) + 1
    return cnt


def check_cover(cnt):
    for k, v in COVER.items():
        assert cnt.get(k, 0) >= v, f'coverage: {k} = {cnt.get(k, 0)} < {v}'


def export(out):
    rows = build()
    cnt = counts(rows); check_cover(cnt)
    top = dict(encoding=ENCODING, state_fields=X.STATE_FIELDS, event_fields=X.EV_FIELDS,
               moves={'A': 0, 'R': 1, 'S': 2, 'H': 3}, status={'ACTIVE': 0, 'ESCAPED': 1, 'CAUGHT': 2, 'TIMEOUT': 3},
               vectors=rows)
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, 'w') as f:
        json.dump(top, f, sort_keys=True, separators=(',', ':'))
    return rows, cnt


if __name__ == '__main__':
    out = sys.argv[1] if len(sys.argv) > 1 else OUT
    rows, cnt = export(out)
    print(json.dumps(cnt, sort_keys=True)); print(len(rows), 'rows', os.path.getsize(out), 'bytes')
    print('sha256', hashlib.sha256(open(out, 'rb').read()).hexdigest())
