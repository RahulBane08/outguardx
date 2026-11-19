"""OutguardX reference model v3 (18 Nov 2026).
v2: near miss needs Quell placed; a stun cannot lower alert during lockdown; confident Quell random share 25% -> 5%.
v3 (after the agent playtest): no Hide on the stairs (Sluice Stair, Eel Ladder);
decay = saturating -1 per counter (was >>1); Hob/Pell random share = Q_GUARD (tuned).

The ONE source of truth. The brain circuit (brain_circuit.py), the balance sim and the
future Solidity contract must all match this file exactly. Rules use integers only.

Encodings (also the on-chain layout):
  moves      A=0 R=1 S=2 H=3 (2 bits)
  counters   uint128: context c (= hist, 0..15) owns byte c; move m's 2-bit counter is at
             bits 8c+2m (low) and 8c+2m+1 (high)
  hist       4 bits: (move before last << 2) | last move. A run starts at HIST0 = (H,H) = 15
  mask       4 bits: bit m set if move m is legal in the current room (H is legal except on the stairs)
  seed       uint256 (on-chain: keccak(blockhash(commitBlock+1), player, runId, turn)).
             Guard g reads two 16-bit fields: roll = bits [32g, 32g+16), pick = [32g+16, 32g+32)
"""

A, R, S, H = 0, 1, 2, 3
MOVE_NAMES = 'ARSH'
BUNK, GALLERY, BRINE, TURBINE, SILT, LEDGER, SLUICE, LADDER, SPILL, LOCK = range(10)
ROOM_NAMES = ('Bunkhold', 'Gauge Gallery', 'Brine Kitchen', 'Turbine Hall', 'Silt Yard',
              "Keeper's Ledger", 'Sluice Stair', 'Eel Ladder', 'Spillway Apron', 'Tidelock')
NROOMS = 10
# room -> {move: destination}; H (stay) is implicit and legal everywhere except NO_HIDE
MAP = {
    BUNK:    {A: GALLERY, S: BRINE},
    GALLERY: {A: TURBINE, R: BUNK,    S: BRINE},
    BRINE:   {A: SILT,    R: BUNK,    S: GALLERY},
    TURBINE: {A: SLUICE,  R: GALLERY, S: LEDGER},
    SILT:    {A: LADDER,  R: BRINE,   S: LEDGER},   # coal chute: one-way for the player
    LEDGER:  {A: SLUICE,  R: TURBINE, S: LADDER},
    SLUICE:  {A: SPILL,   R: TURBINE, S: LEDGER},
    LADDER:  {A: LOCK,    R: SILT,    S: LEDGER},
}
EXITS = (SPILL, LOCK)
CHOKE = (SLUICE, LADDER)     # the stairs: the last room before each exit
NO_HIDE = CHOKE              # v3: nowhere to hide on the stairs (stops Hide-camping at a chokepoint)
PATROL = (TURBINE, SLUICE, LEDGER, LADDER, SILT, LEDGER)   # Pell's loop; LEDGER appears twice
CHASER_HOME = LEDGER
HIST0 = (H << 2) | H

# guard ids (also the seed field index)
QUELL, HOB, PELL, QUELL2 = 0, 1, 2, 3

# run status
ACTIVE, ESCAPED, CAUGHT, TIMEOUT = 0, 1, 2, 3

# probabilities are out of 65536
ONE = 65536
DEFAULT = dict(
    thr=2,          # confidence needed to act on the prediction; -1 from alert 2
    q_amb=3277,     # Quell random share when confident (0.05; v1 had 0.25, which made a
                    # correct brain guard the exit worse than an unsure one)
    q_idle=3277,    # Quell random share when holding the gate (0.05)
    q_guard=29491,  # Hob and Pell random share (0.45; v2 had 0.6, which made catches feel like luck in the agent playtest)
    q_amb2=8192,    # lockdown second ambusher random share (0.125)
    turns=24, catches=3, lock_turns=4,
    learn=True, stun=True,   # control switches for balance runs
)

# ---------------------------------------------------------------- map helpers

def dest(room, move):
    """Destination of `move` from `room`, or None if illegal."""
    if room in EXITS:
        return None
    if move == H:
        return None if room in NO_HIDE else room
    return MAP[room].get(move)


def legal_mask(room):
    return sum(1 << m for m in range(4) if dest(room, m) is not None)


def _guard_graph():
    adj = {r: set() for r in range(NROOMS)}
    for r, mv in MAP.items():
        for d in mv.values():
            adj[r].add(d); adj[d].add(r)
    return adj

ADJ = _guard_graph()                                    # guards walk both ways
REACH = {r: tuple(sorted(ADJ[r] | {r})) for r in range(NROOMS)}


def _bfs(t):
    dist = {t: 0}; frontier = [t]
    while frontier:
        nxt = []
        for u in frontier:
            for v in sorted(ADJ[u]):
                if v not in dist:
                    dist[v] = dist[u] + 1; nxt.append(v)
        frontier = nxt
    return dist

DIST = {t: _bfs(t) for t in range(NROOMS)}
NEAREST_EXIT = {r: min(EXITS, key=lambda e: (DIST[e][r], e)) for r in range(NROOMS)}


def step_toward(pos, target):
    """One guard step toward target; ties go to the lowest room id."""
    return min(REACH[pos], key=lambda x: (DIST[target][x], x))

# ---------------------------------------------------------------- brain

LOW_BITS = int('01' * 64, 2)   # 0x5555...: low bit of every 2-bit counter


def ctr(counters, hist, m):
    return (counters >> (8 * hist + 2 * m)) & 3


def predict(counters, hist, mask):
    """-> (top, second, conf). The circuit computes exactly this.
    Rank key = (legal, counter); ties go to the lower move index.
    conf = (counter[top] - counter[second]) mod 4."""
    c = [ctr(counters, hist, m) for m in range(4)]
    key = [(((mask >> m) & 1) << 2) | c[m] for m in range(4)]
    order = sorted(range(4), key=lambda m: (-key[m], m))
    top, second = order[0], order[1]
    return top, second, (c[top] - c[second]) & 3


def learn(counters, hist, move):
    """2-bit saturating: the played move +1 (max 3), every other move -1 (min 0)."""
    for m in range(4):
        v = ctr(counters, hist, m)
        nv = min(v + 1, 3) if m == move else max(v - 1, 0)
        sh = 8 * hist + 2 * m
        counters = (counters & ~(3 << sh)) | (nv << sh)
    return counters


def decay(counters):
    """Between runs: every counter drops by 1, saturating at 0 (3->2, 2->1, 1->0).
    v2 used >>1 (3->1), which left every run starting unconfident. Bitwise per 2-bit counter
    (hi, lo) -> (hi & lo, hi & ~lo)."""
    hi = (counters >> 1) & LOW_BITS
    lo = counters & LOW_BITS
    return ((hi & lo) << 1) | (hi & ~lo & LOW_BITS)


def push_hist(hist, move):
    return ((hist << 2) | move) & 15

# ---------------------------------------------------------------- run state

def new_run():
    return dict(room=BUNK, hist=HIST0, turn=0, catches=0, alert=0, lock=0, stun=False,
                chaser=CHASER_HOME, pat=PATROL[0], pidx=0, status=ACTIVE)


def briefing(st, counters, P):
    """Everything public before the player commits."""
    room = st['room']
    mask = legal_mask(room)
    top, second, conf = predict(counters, st['hist'], mask)
    thr = max(1, P['thr'] - (1 if st['alert'] >= 2 else 0))
    return dict(mask=mask, top=top, second=second, conf=conf, thr=thr,
                confident=conf >= thr, lockdown=st['alert'] == 3)


def guard_plan(st, view, P):
    """[(guard, planned_room, random_share, random_options)] from public state only."""
    room = st['room']
    T = dest(room, view['top'])
    dests = tuple(sorted({dest(room, m) for m in range(4) if (view['mask'] >> m) & 1}))
    plan = []
    if not st['stun']:
        if view['confident']:
            plan.append((QUELL, T, P['q_amb'], dests))
        else:
            plan.append((QUELL, NEAREST_EXIT[room], P['q_idle'], dests))
    plan.append((HOB, step_toward(st['chaser'], T if view['confident'] else room),
                 P['q_guard'], REACH[st['chaser']]))
    pat = st['pat']
    on_loop = pat == PATROL[st['pidx']]
    loop_target = PATROL[(st['pidx'] + 1) % len(PATROL)] if on_loop else PATROL[st['pidx']]
    pell = T if (view['confident'] and T in REACH[pat]) else step_toward(pat, loop_target)
    plan.append((PELL, pell, P['q_guard'], REACH[pat]))
    if view['lockdown']:
        plan.append((QUELL2, dest(room, view['second']), P['q_amb2'], dests))
    return plan


def place(plan, seed):
    """-> {guard: (room, was_random)}"""
    out = {}
    for g, planned, q, opts in plan:
        roll = (seed >> (32 * g)) & 0xFFFF
        pick = (seed >> (32 * g + 16)) & 0xFFFF
        out[g] = (opts[pick % len(opts)], True) if roll < q else (planned, False)
    return out


def resolve(st, counters, move, seed, P=DEFAULT):
    """Apply one revealed move. Returns (new_state, new_counters, events). Pure."""
    assert st['status'] == ACTIVE
    view = briefing(st, counters, P)
    d = dest(st['room'], move)
    assert d is not None, 'illegal move'
    plan = guard_plan(st, view, P)
    pos = place(plan, seed)
    st = dict(st)

    caught = any(r == d for r, _ in pos.values())
    near = (not caught) and view['confident'] and move == view['top'] and QUELL in pos
    q_room, q_rand = pos.get(QUELL, (None, True))
    stunned = (P['stun'] and view['confident'] and QUELL in pos and not q_rand
               and not caught and d != q_room)

    if P['learn']:
        counters = learn(counters, st['hist'], move)
    st['hist'] = push_hist(st['hist'], move)
    st['turn'] += 1

    # Pell: real position; advance the loop index only when stepping along the loop
    new_pat = pos[PELL][0]
    if st['pat'] == PATROL[st['pidx']] and new_pat == PATROL[(st['pidx'] + 1) % len(PATROL)]:
        st['pidx'] = (st['pidx'] + 1) % len(PATROL)
    st['pat'] = new_pat
    st['chaser'] = pos[HOB][0]

    # Warden: catch or near miss +1, stun -1 (not during lockdown: only the timer ends it);
    # reaching 3 starts a lockdown of lock_turns turns
    prev = st['alert']
    a = prev + (1 if (caught or near) else 0) - (1 if (stunned and prev < 3) else 0)
    a = max(0, min(3, a))
    if a == 3:
        if prev < 3 or caught:
            st['lock'] = P['lock_turns']
        else:
            st['lock'] -= 1
            if st['lock'] == 0:
                a = 2
    else:
        st['lock'] = 0
    st['alert'] = a
    st['stun'] = stunned

    if caught:
        st['catches'] += 1
        st['stun'] = False
        if st['catches'] >= P['catches']:
            st['status'] = CAUGHT
        else:
            st['room'] = BUNK
            st['chaser'] = CHASER_HOME
    else:
        st['room'] = d
        if d in EXITS:
            st['status'] = ESCAPED
    if st['status'] == ACTIVE and st['turn'] >= P['turns']:
        st['status'] = TIMEOUT

    ev = dict(view=view, plan=plan, pos=pos, dest=d, caught=caught, near=near,
              stunned=stunned, lockdown_started=(a == 3 and prev < 3))
    return st, counters, ev
