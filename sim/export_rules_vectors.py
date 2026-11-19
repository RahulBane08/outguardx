"""Export rule test vectors of hive6.resolve (brain M0, planner 'hive3') for a Solidity differential test.

Run:  python3 -I export_rules_vectors.py [out.json]      (stdlib only; deterministic)
Default out: ../contracts/test/vectors/rules.json   (full copy of the encoding is stored under "encoding")

vector = {id, map, tags[], source, illegal, state_before[21], notebooks[3], cs[], move, seed,
          and, unless illegal:  state_after[21], notebooks_after[3], cs_after[], events[55]}
Every record is a FLAT array of non-negative ints (stdJson readUintArray). Notebooks are 0x-hex strings
(they are up to ~230 bits; readUintArray accepts hex strings). seed is a 0x 32-byte hex string (bytes32).
cs = brain counter state: M0 has none (None) -> []. illegal=true: resolve must revert, no *_after fields.

ENUMS
  map       0 house, 1 ladder
  house rooms 0 Cell 1 Hall 2 Kitchen 3 Engine Room 4 Yard 5 Office 6 West Stairs 7 East Stairs 8 West Gate(exit)
              9 East Gate(exit); chute: Yard -S-> Office is one-way (Office has no move to Yard)
  ladder rooms 0 Cell 1 West 1 2 West 2 3 West Stairs 4 East 1 5 East 2 6 East Stairs 7 West Gate(exit) 8 East Gate(exit)
  moves     0 A, 1 R, 2 S, 3 H (Hide: illegal on stairs rooms)
  status    0 ACTIVE 1 ESCAPED 2 CAUGHT 3 TIMEOUT
  guards    0 G1, 1 G2, 2 G3, 3 G1b (lockdown-only second ambusher, no body); seed/pos index = guard id

SEED (ref.place, used unchanged by hive3/hive6): seed = uint256 of the bytes32 (big-endian, so bit 0 is the
  LAST hex digit). Per placed guard g (in plan): roll = (seed >> 32g) & 0xFFFF ; pick = (seed >> (32g+16)) & 0xFFFF.
  if roll < q (q out of 65536, plan slot) -> room = options[pick % len(options)], random=1; else room = planned, random=0.
  Plan options = REACH[pos[g]] (sorted, includes staying) for G1/G2/G3; for G1b the sorted distinct dests of legal moves.
  Stunned guards are not in the plan (not placed, no dice used). No other randomness exists.

STATE (21): 0 room 1 hist(4 bit,(prev<<2)|last, start 15) 2 turn 3 catches 4 alert(0..3) 5 lock 6 stun_G1 7 stun_G2
  8 stun_G3 9 pos_G1 10 pos_G2 11 pos_G3 12 w1(G1 cycle idx) 13 w3(G3 patrol idx) 14 status 15 opening(0/1)
  16 last4_len(0..4) 17..20 last4 moves oldest first, unused tail = 0
NOTEBOOKS: [G1, G2, G3] counters (uint, hex string), same order as guards.
EVENTS (55): 0 caught 1 near 2 lockdown_started 3 opening_after 4 dest(phase-aware destination room)
  5..7 stunned G1..G3 8 catchers_mask (bit g; endpoint+swap catchers) 9 swap_mask (bit g; swap catchers)
  10 view.mask(legal moves bitmask bit m) 11..13 top G1..G3 14..16 second 17..19 conf 20 thr 21..23 confident
  24..26 T (forecast dest G1..G3)
  27..42 plan, per guard g=0..3 at 27+4g: [present, planned_room, q, n_options]  (absent -> 0,0,0,0)
  43..54 placement, per guard g=0..3 at 43+3g: [placed, room, random(1 if roll<q)]  (absent -> 0,0,0)

TAGS (detected from before/after/events): illegal_move stairs_no_hide chute gate_open gate_cancel gate_exit
  end_catch swap_catch(swap-only catcher) catch_to_cell_g2_home three_catches timeout_24 escape danger_up stun
  lockdown notebook_update last4_across_catch dice_random_roll dice_forecast_roll
  dice_boundary (constructed, appended after the 520 base vectors: for one guard roll == q exactly (NOT random) or
  roll == q-1 (random); every other placed guard has roll 0xFFFF; kills the `roll < q` -> `roll <= q` mutant)
"""
import json, os, random, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import ref, hive3, hive6
from ref import A, R, S, H, ACTIVE, ESCAPED, CAUGHT, TIMEOUT
from hive6 import G1, G2, G3, M0
from maps import HOUSE, LADDER

MAPS = (HOUSE, LADDER)
P = hive6.DEFAULT
OUT = os.path.join(HERE, '..', 'contracts', 'test', 'vectors', 'rules.json')
STATE_LEN, EV_LEN = 21, 55

STATE_FIELDS = ['room', 'hist', 'turn', 'catches', 'alert', 'lock', 'stun_G1', 'stun_G2', 'stun_G3', 'pos_G1',
                'pos_G2', 'pos_G3', 'w1', 'w3', 'status', 'opening', 'last4_len', 'last4_0', 'last4_1',
                'last4_2', 'last4_3']
EV_FIELDS = (['caught', 'near', 'lockdown_started', 'opening_after', 'dest', 'stunned_G1', 'stunned_G2',
              'stunned_G3', 'catchers_mask', 'swap_mask', 'view_mask'] +
             [f'top_G{i}' for i in (1, 2, 3)] + [f'second_G{i}' for i in (1, 2, 3)] +
             [f'conf_G{i}' for i in (1, 2, 3)] + ['thr'] + [f'confident_G{i}' for i in (1, 2, 3)] +
             [f'T_G{i}' for i in (1, 2, 3)] +
             [f'plan_g{g}_{k}' for g in range(4) for k in ('present', 'planned', 'q', 'n_options')] +
             [f'place_g{g}_{k}' for g in range(4) for k in ('placed', 'room', 'random')])
assert len(STATE_FIELDS) == STATE_LEN and len(EV_FIELDS) == EV_LEN


def enc_state(st):
    l4 = list(st['last4'])
    return [st['room'], st['hist'], st['turn'], st['catches'], st['alert'], st['lock'],
            *(int(x) for x in st['stun']), *st['pos'], st['w1'], st['w3'], st['status'], st['opening'],
            len(l4), *(l4 + [0] * (4 - len(l4)))]


def dec_state(a):
    assert len(a) == STATE_LEN
    return dict(room=a[0], hist=a[1], turn=a[2], catches=a[3], alert=a[4], lock=a[5],
                stun=(bool(a[6]), bool(a[7]), bool(a[8])), pos=tuple(a[9:12]), w1=a[12], w3=a[13],
                status=a[14], opening=a[15], last4=tuple(a[17:17 + a[16]]))


def enc_nb(nb): return [hex(x) for x in nb]
def dec_nb(a): return tuple(int(x, 16) for x in a)
def enc_cs(cs): assert cs is None; return []          # M0 only
def dec_cs(a): assert a == []; return None


def enc_events(ev):
    v = ev['view']
    out = [int(ev['caught']), int(ev['near']), int(ev['lockdown_started']), ev['opening'], ev['dest'],
           *(int(x) for x in ev['stunned']),
           sum(1 << g for g in ev['catchers']), sum(1 << g for g in ev['swap']),
           v['mask'], *v['top'], *v['second'], *v['conf'], v['thr'], *(int(x) for x in v['confident']), *v['T']]
    planned = {g: (r, q, len(o)) for g, r, q, o in ev['plan']}
    for g in range(4):
        out += [1, planned[g][0], planned[g][1], planned[g][2]] if g in planned else [0, 0, 0, 0]
    for g in range(4):
        out += [1, ev['pos'][g][0], int(ev['pos'][g][1])] if g in ev['pos'] else [0, 0, 0]
    assert len(out) == EV_LEN
    return out


def enc_seed(s): return '0x%064x' % s


def tags_of(M, mapid, b, a, ev, move, nb0, nb1):
    t = set()
    room = b['room']
    if room in M.stairs and b['opening'] == 0 and move == A and not ev['caught'] and a['opening'] == 1: t.add('gate_open')
    if b['opening'] == 1 and room in M.stairs and move in (R, S) and a['opening'] == 0 and not ev['caught']: t.add('gate_cancel')
    if b['opening'] == 1 and move == A and room in M.stairs and a['status'] == ESCAPED: t.add('gate_exit')
    end_c = {g for g, (r, _) in ev['pos'].items() if r == ev['dest']}
    if end_c and ev['caught']: t.add('end_catch')
    if set(ev['swap']) - end_c: t.add('swap_catch')
    if ev['caught'] and a['status'] == ACTIVE and a['room'] == M.start and a['pos'][G2] == M.g2_home: t.add('catch_to_cell_g2_home')
    if a['status'] == CAUGHT and a['catches'] == 3: t.add('three_catches')
    if a['status'] == TIMEOUT and a['turn'] == 24: t.add('timeout_24')
    if a['status'] == ESCAPED: t.add('escape')
    if a['alert'] > b['alert']: t.add('danger_up')
    if any(a['stun']): t.add('stun')
    if ev['lockdown_started']: t.add('lockdown')
    if nb1 != nb0: t.add('notebook_update')
    if ev['caught'] and len(b['last4']) >= 1 and a['last4'] == (tuple(b['last4']) + (move,))[-4:]: t.add('last4_across_catch')
    if mapid == 0 and room == 4 and move == S and ev['dest'] == 5 and not ev['caught'] and a['room'] == 5: t.add('chute')
    if any(r for _, r in ev['pos'].values()): t.add('dice_random_roll')
    if any(not r for _, r in ev['pos'].values()): t.add('dice_forecast_roll')
    return t


def legal(M, st):
    mk = M.legal_mask(st['room'])
    return [m for m in range(4) if (mk >> m) & 1]


def vec(M, mapid, st, nb, cs, move, seed, source):
    """Run resolve; returns a vector dict (illegal -> illegal vector)."""
    v = dict(map=mapid, source=source, move=move, seed=enc_seed(seed), state_before=enc_state(st),
             notebooks=enc_nb(nb), cs=enc_cs(cs))
    try:
        a, nb1, cs1, ev = hive6.resolve(M, st, nb, cs, move, seed, P, M0, 'hive3')
    except AssertionError:
        v['illegal'] = True
        t = {'illegal_move'}
        if st['room'] in M.stairs and move == H: t.add('stairs_no_hide')
        v['tags'] = sorted(t)
        return v
    v['illegal'] = False
    v['tags'] = sorted(tags_of(M, mapid, st, a, ev, move, nb, nb1))
    v.update(state_after=enc_state(a), notebooks_after=enc_nb(nb1), cs_after=enc_cs(cs1), events=enc_events(ev))
    return v


def mutate(M, st, rng):
    """Random reachable-looking state change for constructed coverage."""
    st = dict(st)
    st['room'] = rng.choice([r for r in range(M.N) if r not in M.exits])
    st['pos'] = tuple(rng.randrange(M.N) for _ in range(3))
    st['hist'] = rng.randrange(16)
    st['alert'] = rng.randrange(4)
    st['lock'] = P['lock_turns'] if st['alert'] == 3 else 0
    st['catches'] = rng.randrange(3)
    st['turn'] = rng.choice([rng.randrange(24), 23, 23])
    st['w1'] = rng.randrange(len(M.g1_cycle)); st['w3'] = rng.randrange(len(M.g3_patrol))
    st['opening'] = int(st['room'] in M.stairs and rng.random() < .5)
    st['stun'] = tuple(rng.random() < .15 for _ in range(3))
    st['last4'] = tuple(rng.randrange(4) for _ in range(rng.randrange(5)))
    return st


def build():
    pool = []   # (vector)
    rng = random.Random(20261118)
    # 1. real playtest turns (all of them are kept)
    real = []
    for l in open(os.path.join(HERE, 'playtest3_log.jsonl')):
        r = json.loads(l)
        if r['kind'] != 'turn': continue
        b = dict(r['before']); b['pos'] = tuple(b['pos']); b['stun'] = tuple(b['stun']); b['last4'] = ()
        real.append(vec(HOUSE, 0, b, tuple(int(x, 16) for x in r['notebooks_before']), None, r['move_id'],
                        int(r['seed'], 16), 'playtest3'))
    # 2. fuzz careers (generator of test_hive6.fuzz) + 3. mutated constructed states
    for mapid, M in enumerate(MAPS):
        for c in range(900):
            nb = hive6.new_nb()
            for run in range(rng.randint(2, 4)):
                s = hive6.new_run(M)
                while s['status'] == ACTIVE:
                    mv = rng.choice(legal(M, s)); sd = rng.getrandbits(256)
                    pool.append(vec(M, mapid, s, nb, None, mv, sd, 'fuzz'))
                    if rng.random() < .35:
                        ms = mutate(M, s, rng)
                        ml = legal(M, ms)
                        pool.append(vec(M, mapid, ms, nb, None, rng.choice(ml), rng.getrandbits(256), 'constructed'))
                    s, nb, _, _ = hive6.resolve(M, s, nb, None, mv, sd, P, M0, 'hive3')
    # illegal moves: every illegal move in a spread of rooms/phases
    ill = []
    for mapid, M in enumerate(MAPS):
        for room in range(M.N):
            if room in M.exits: continue
            for m in range(4):
                if not (M.legal_mask(room) >> m) & 1:
                    st = dict(hive6.new_run(M), room=room)
                    ill.append(vec(M, mapid, st, hive6.new_nb(), None, m, rng.getrandbits(256), 'constructed'))
    for mapid, M in enumerate(MAPS):                      # Hide on a stairs room, both opening phases
        for room in M.stairs:
            for o in (0, 1):
                for _ in range(3):
                    st = dict(hive6.new_run(M), room=room, opening=o)
                    ill.append(vec(M, mapid, st, hive6.new_nb(), None, H, rng.getrandbits(256), 'constructed'))
    # selection: all real + all illegal + per-tag quota + random fill
    chosen = list(real) + ill
    taken = {id(v) for v in chosen}
    alltags = ['chute', 'gate_open', 'gate_cancel', 'gate_exit', 'end_catch', 'swap_catch', 'catch_to_cell_g2_home',
               'three_catches', 'timeout_24', 'escape', 'danger_up', 'stun', 'lockdown', 'notebook_update',
               'last4_across_catch']
    rng.shuffle(pool)
    for tg in alltags:
        n = 0
        for v in pool:
            if tg in v['tags'] and id(v) not in taken and n < 14:
                chosen.append(v); taken.add(id(v)); n += 1
    for v in pool:
        if len(chosen) >= 520: break
        if id(v) not in taken: chosen.append(v); taken.add(id(v))
    chosen += boundary_vectors()          # appended AFTER the base 520, so their ids and content are unchanged
    for i, v in enumerate(chosen):
        v['id'] = i
    return chosen


def boundary_vectors():
    """dice_boundary: for each placed guard (G1,G2,G3 fresh run; G1b in a lockdown state) one vector with
    roll == q (planner slot kept, random=0) and one with roll == q-1 (random=1). Others roll 0xFFFF."""
    out = []
    M = HOUSE
    for lockdown in (False, True):
        st = dict(hive6.new_run(M), alert=3, lock=P['lock_turns']) if lockdown else hive6.new_run(M)
        view = hive6.briefing(M, st, hive6.new_nb(), None, P, M0)
        plan = hive3.guard_plan(M, st, view, P)
        for g, planned, q, opts in plan:
            if lockdown and g != 3: continue                  # lockdown state: boundary on G1b only
            for roll in (q, q - 1):
                seed = 0
                for h, _, _, _ in plan:
                    seed |= (roll if h == g else 0xFFFF) << (32 * h)
                seed |= 1 << (32 * g + 16)                    # pick = 1
                v = vec(M, 0, st, hive6.new_nb(), None, A, seed, 'constructed')
                v['tags'] = sorted(set(v['tags']) | {'dice_boundary'})
                out.append(v)
    return out


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else OUT
    vs = build()
    enc = dict(doc=__doc__, state_fields=STATE_FIELDS, event_fields=EV_FIELDS,
               maps={'0': 'house', '1': 'ladder'},
               rooms={'house': list(HOUSE.room_names), 'ladder': list(LADDER.room_names)},
               moves={'A': 0, 'R': 1, 'S': 2, 'H': 3},
               status={'ACTIVE': 0, 'ESCAPED': 1, 'CAUGHT': 2, 'TIMEOUT': 3},
               guards={'G1': 0, 'G2': 1, 'G3': 2, 'G1b': 3},
               seed='bytes32 hex; uint256 big-endian; guard g: roll=(seed>>32g)&0xFFFF, pick=(seed>>(32g+16))&0xFFFF; '
                    'roll<q -> options[pick%len(options)] (random=1) else planned room',
               params=dict(P={k: v for k, v in P.items()}), cs='M0 brain has no state: [] ')
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, 'w') as f:
        json.dump(dict(encoding=enc, vectors=vs), f, separators=(',', ':'))
    cnt = {}
    for v in vs:
        for t in v['tags']: cnt[t] = cnt.get(t, 0) + 1
    print(len(vs), 'vectors', os.path.getsize(out), 'bytes', cnt)


if __name__ == '__main__':
    main()
