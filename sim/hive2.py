"""OutguardX "hive v2" -- reference model, SINGLE PLAYER, map-generic (18 Nov 2026).

Implements design answers Q1 (roles + "reserve uncovered primary forecasts") and Q2 (Guard 1
has a real body and an exit-to-exit patrol). Built on ref.py v3 and hive.py v1 (both imported,
never modified): same moves, 2-bit counters, ref.predict ranking/conf, learn, decay, thresholds,
alert/near miss/stun/lockdown, win/loss, 24 turns, 3 catches. Rules use integers only.

Brains (= hive v1, reused): Guard 1 ctx = last 2 moves (16), Guard 2 ctx = room*4 + last move
(rooms padded to 8 -> 32 ctx, so the Guard 2 circuit is the same size on both maps), Guard 3 ctx
= last move (4). Per-player notebooks; +1/-1 saturating learn; saturating -1 decay between runs.

Roles (Q1):
  Guard 1 exit-area ambusher: confident -> its own predicted destination (one step toward it if
          out of reach); otherwise walks its patrol cycle (map.g1_cycle).
  Guard 2 room-aware interceptor: confident -> own predicted destination (one step toward it);
          otherwise steps toward the prisoner's CURRENT room.
  Guard 3 short-pattern patroller: confident AND own destination in REACH -> go there; otherwise
          walks the interior patrol (map.g3_patrol).
Coordination (Q1), resolved in fixed order G1 -> G2 -> G3 with a set `reserved` of planned rooms:
  1. own confident primary destination, if role-compatible and not in reserved;
  2. else borrow a confident on-duty teammate's primary destination, ONLY if it is in this
     guard's REACH and not reserved; sender order G2 -> G1 -> G3, skipping self;
  3. else the role default target.
  The guard's planned room = the unreserved room in REACH[pos] nearest the target (ties: lowest
  room id); none unreserved -> stay. The planned room (not the target) is reserved.
  Stunned guards neither broadcast nor reserve. No second guesses in coordination.
Bodies (Q2): every guard has a stored position; G1/G3 store an outstanding waypoint index,
advanced when the guard stands on it. Random branch options = REACH[current position] for all
three guards. Stun keeps position. A catch sends the prisoner to start and Guard 2 home (the
inherited hive v1 capture rule, NOT a physical move); Guard 1 and Guard 3 stay put. A new run
resets all positions (G1 cycle[0], G2 home, G3 patrol[0]; waypoint index 1).

CHOICE list (unspecified by the design; simplest Solidity-portable option):
  CHOICE 1 seed fields as ref.place / hive v1: G1=0, G2=1, G3=2, G1b=3; roll [32g,32g+16),
           pick [32g+16,32g+32); random if roll < q; option = opts[pick % len(opts)].
  CHOICE 2 random shares unchanged: G1 q_amb when confident else q_idle (both 5%); G2/G3 q_guard
           (45%); G1b q_amb2 (12.5%).
  CHOICE 3 one placement function for every case: nearest unreserved room in REACH (incl. stay)
           by (DIST[target][x], x). So an own out-of-reach forecast = one step toward it.
  CHOICE 4 "role-compatible": G1 and G2 always (one step toward an out-of-reach forecast); G3 only
           if its destination is in REACH this turn.
  CHOICE 5 Guard 3 patrol uses the same waypoint rule as Guard 1 (outstanding index, advance on
           arrival; walk back toward it after a detour) instead of ref's pidx-on-loop rule.
  CHOICE 6 lockdown extra ambusher G1b kept exactly as hive v1/ref QUELL2: dest(Guard 1's SECOND
           guess), options = prisoner destinations, no body, no reservation. It is the only
           placement that can "teleport"; it exists only during lockdown.
  CHOICE 7 near miss, stun, alert inherited from hive v1: near = G1 confident+on duty, prisoner
           played G1's top, G1 placed, no catch. Stun = guard confident, placed by plan (not
           random) on dest(own top), prisoner went elsewhere, no catch. Alert -1 if any stun
           (not in lockdown). A borrowed-target guard can only be stunned if it happened to
           stand on its own top destination.
  CHOICE 8 waypoint advance is checked on the guard's new position after every placement,
           including random placements (it "reached" the waypoint).
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ref, hive
from ref import H, HIST0, push_hist, ACTIVE, ESCAPED, CAUGHT, TIMEOUT

G1, G2, G3, G1B = 0, 1, 2, 3
GUARDS = (G1, G2, G3)
ORDER = (G1, G2, G3)            # plan resolution order
SENDERS = (G2, G1, G3)          # borrow tie order
DEFAULT = dict(ref.DEFAULT)

predict_all = hive.predict_all
learn_all = hive.learn_all
decay_all = hive.decay_all
new_nb = hive.new_nb


def new_run(M):
    return dict(room=M.start, hist=HIST0, turn=0, catches=0, alert=0, lock=0,
                stun=(False, False, False),
                pos=(M.g1_cycle[0], M.g2_home, M.g3_patrol[0]),
                w1=1 % len(M.g1_cycle), w3=1 % len(M.g3_patrol), status=ACTIVE)


def briefing(M, st, nb, P=DEFAULT):
    """Everything public before the prisoner commits."""
    room = st['room']
    mask = M.legal_mask(room)
    pr = predict_all(nb, st['hist'], room, mask)
    thr = max(1, P['thr'] - (1 if st['alert'] >= 2 else 0))
    top = tuple(p[0] for p in pr); second = tuple(p[1] for p in pr); conf = tuple(p[2] for p in pr)
    speaks = tuple(conf[g] >= thr and not st['stun'][g] for g in GUARDS)
    T = tuple(M.dest(room, top[g]) for g in GUARDS)
    return dict(mask=mask, top=top, second=second, conf=conf, thr=thr, confident=speaks, T=T,
                lockdown=st['alert'] == 3)


def choose(M, p, target, reserved):
    """Nearest unreserved room in REACH[p] to target (ties: lowest id); none -> stay."""
    opts = [x for x in M.REACH[p] if x not in reserved]
    if not opts:
        return p
    return min(opts, key=lambda x: (M.DIST[target][x], x))


def default_target(M, st, g):
    if g == G1:
        return M.g1_cycle[st['w1']]
    if g == G2:
        return st['room']
    return M.g3_patrol[st['w3']]


def coordinate(M, st, view):
    """-> [(guard, planned_room, target, source)], source = own id / sender id / None (default)."""
    reserved = set(); out = []
    T = view['T']; conf = view['confident']
    for g in ORDER:
        if st['stun'][g]:
            continue
        p = st['pos'][g]
        tgt = src = None
        if conf[g] and T[g] not in reserved and (g != G3 or T[g] in M.REACH[p]):
            tgt, src = T[g], g
        else:
            for s in SENDERS:
                if s != g and conf[s] and T[s] in M.REACH[p] and T[s] not in reserved:
                    tgt, src = T[s], s
                    break
        if tgt is None:
            tgt = default_target(M, st, g)
        nxt = choose(M, p, tgt, reserved)
        reserved.add(nxt)
        out.append((g, nxt, tgt, src))
    return out


def guard_plan(M, st, view, P=DEFAULT):
    """[(guard, planned_room, random_share, random_options)] from public state only."""
    room = st['room']
    plan = []
    for g, nxt, _, _ in coordinate(M, st, view):
        if g == G1:
            q = P['q_amb'] if view['confident'][G1] else P['q_idle']
        else:
            q = P['q_guard']
        plan.append((g, nxt, q, M.REACH[st['pos'][g]]))
    if view['lockdown']:
        dests = tuple(sorted({M.dest(room, m) for m in range(4) if (view['mask'] >> m) & 1}))
        plan.append((G1B, M.dest(room, view['second'][G1]), P['q_amb2'], dests))
    return plan


place = ref.place          # CHOICE 1


def resolve(M, st, nb, move, seed, P=DEFAULT):
    """Apply one move. Returns (new_state, new_notebooks, events). Pure."""
    assert st['status'] == ACTIVE
    view = briefing(M, st, nb, P)
    room = st['room']
    d = M.dest(room, move)
    assert d is not None, 'illegal move'
    plan = guard_plan(M, st, view, P)
    pos = place(plan, seed)
    st = dict(st)

    caught = any(r == d for r, _ in pos.values())
    conf = view['confident']; T = view['T']
    near = (not caught) and conf[G1] and move == view['top'][G1] and G1 in pos
    stun = tuple(bool(P['stun'] and conf[g] and g in pos and not pos[g][1] and pos[g][0] == T[g]
                      and not caught and d != T[g]) for g in GUARDS)

    if P['learn']:
        nb = learn_all(nb, st['hist'], room, move)
    st['hist'] = push_hist(st['hist'], move)
    st['turn'] += 1

    newpos = list(st['pos'])
    for g in GUARDS:
        if g in pos:
            newpos[g] = pos[g][0]
    if G1 in pos and newpos[G1] == M.g1_cycle[st['w1']]:
        st['w1'] = (st['w1'] + 1) % len(M.g1_cycle)
    if G3 in pos and newpos[G3] == M.g3_patrol[st['w3']]:
        st['w3'] = (st['w3'] + 1) % len(M.g3_patrol)

    prev = st['alert']
    a = prev + (1 if (caught or near) else 0) - (1 if (any(stun) and prev < 3) else 0)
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
    st['stun'] = stun

    if caught:
        st['catches'] += 1
        st['stun'] = (False, False, False)
        if st['catches'] >= P['catches']:
            st['status'] = CAUGHT
        else:
            st['room'] = M.start
            newpos[G2] = M.g2_home          # inherited capture rule (not a physical move)
    else:
        st['room'] = d
        if d in M.exits:
            st['status'] = ESCAPED
    st['pos'] = tuple(newpos)
    if st['status'] == ACTIVE and st['turn'] >= P['turns']:
        st['status'] = TIMEOUT

    ev = dict(view=view, plan=plan, pos=pos, dest=d, caught=caught, near=near, stunned=stun,
              catchers=tuple(g for g, (r, _) in pos.items() if r == d),
              lockdown_started=(a == 3 and prev < 3))
    return st, nb, ev
