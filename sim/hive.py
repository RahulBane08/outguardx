"""OutguardX variant "the guard hive" -- reference model, SINGLE PLAYER (18 Nov 2026).

Built on ref.py v3 (imported, never modified). Same map, moves, dest/legal_mask/REACH/DIST/
step_toward, 2-bit saturating counters, seed fields, alert/lockdown/near miss, win/loss.
Rules use integers only. Multiplayer is out of scope for now.

Guards (each has its OWN brain = notebook of 2-bit counters, one byte per context, move m at
bits 8*ctx+2m, exactly the ref layout so ref.ctr / ref.learn / ref.predict are reused):
  Guard 1  ambusher    context = last 2 moves = hist (16 ctx, 128-bit notebook)  == ref.predict
  Guard 2  chaser      context = room*4 + last move (rooms 0..7, 32 ctx, 256-bit notebook)
  Guard 3  patroller   context = last move = hist & 3 (4 ctx, 32-bit notebook)
  Guard 1b lockdown's extra ambusher on Guard 1's SECOND guess (as ref QUELL2)
Every brain: (top, second, conf) with ref ranking; confident = conf >= thr (thr - 1 at alert 2).
All three notebooks learn after every move (+1 played / -1 others, saturating); between runs
each counter decays by saturating -1 (ref v3 rule, widened to the notebook size).

Roles:
  Guard 1  confident -> waits at dest(top1); unsure -> holds NEAREST_EXIT[room]. random 5%.
  Guard 2  confident -> steps toward dest(top2); unsure -> steps toward the prisoner. random 45%.
  Guard 3  confident and dest(top3) in REACH -> steps there; else walks PATROL. random 45%.
  Hive: an unsure guard, when another guard is confident, targets dest(SECOND guess of the most
        confident other guard) (ties: Guard 1, 2, 3). Guard 1 waits there; 2/3 step toward it.
  Stun: a guard deterministically placed on dest(its own confident top) whose prisoner went
        elsewhere (and was not caught) sits out the next turn.

CHOICE list (unspecified by the spec; simplest Solidity-portable option):
  CHOICE 1 seed: one uint256 per turn, field index = guard id (G1=0, G2=1, G3=2, G1b=3),
           roll = bits [32g, 32g+16), pick = [32g+16, 32g+32) -- identical to ref.place.
  CHOICE 2 a stunned guard sits out entirely: not placed, keeps its position, and sends no hive
           message (its brain neither counts as "confident" for others nor gets a hive target).
  CHOICE 3 alert -1 if ANY guard is stunned this turn (at most -1 per turn), not in lockdown.
  CHOICE 4 near miss stays Guard 1's (as ref v3): prisoner played Guard 1's confident top,
           Guard 1 was on the board, not caught.
  CHOICE 5 an unsure Guard 1 following the hive keeps her unsure random share (q_idle, 5%);
           Guard 3 following the hive steps toward the target without advancing her loop index.
  CHOICE 6 Guard 2/3 "placed on a confident guess" = not random AND position == dest(own top).
  CHOICE 7 a confident Guard 3 whose top is out of reach walks the loop but still counts as
           confident for hive purposes (she has a confident guess to share).
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ref
from ref import (A, R, S, H, BUNK, EXITS, CHOKE, PATROL, CHASER_HOME, HIST0, NEAREST_EXIT, REACH,
                 dest, legal_mask, step_toward, push_hist, ctr, ACTIVE, ESCAPED, CAUGHT, TIMEOUT)

G1, G2, G3, G1B = 0, 1, 2, 3          # also the seed field index (CHOICE 1)
GUARDS = (G1, G2, G3)
GNAME = {G1: 'Guard 1', G2: 'Guard 2', G3: 'Guard 3', G1B: 'Guard 1b'}
NB_BITS = (128, 256, 32)
DEFAULT = dict(ref.DEFAULT)

# ---------------------------------------------------------------- brains


def ctx1(hist, room):
    return hist


def ctx2(hist, room):
    assert 0 <= room < 8, 'Guard 2 context needs a non-exit room'
    return room * 4 + (hist & 3)


def ctx3(hist, room):
    return hist & 3


CTX = (ctx1, ctx2, ctx3)


def predict_g1(c, hist, mask):
    return ref.predict(c, ctx1(hist, 0), mask)


def predict_g2(c, room, last, mask):
    return ref.predict(c, ctx2(last, room), mask)


def predict_g3(c, last, mask):
    return ref.predict(c, ctx3(last, 0), mask)


def predict_all(nb, hist, room, mask):
    return tuple(ref.predict(nb[g], CTX[g](hist, room), mask) for g in GUARDS)


def learn_all(nb, hist, room, move):
    return tuple(ref.learn(nb[g], CTX[g](hist, room), move) for g in GUARDS)


def decay_n(c, nbits):
    low = int('01' * (nbits // 2), 2)
    hi = (c >> 1) & low
    lo = c & low
    return ((hi & lo) << 1) | (hi & ~lo & low)


def decay_all(nb):
    return tuple(decay_n(nb[g], NB_BITS[g]) for g in GUARDS)

# ---------------------------------------------------------------- run state


def new_nb():
    return (0, 0, 0)


def new_run():
    st = ref.new_run()
    st['stun'] = (False, False, False)
    return st


def _helper(g, speaks, conf):
    """Most confident OTHER speaking guard, ties to the lower id; None if none."""
    best = None
    for k in GUARDS:
        if k != g and speaks[k] and (best is None or conf[k] > conf[best]):
            best = k
    return best


def briefing(st, nb, P=DEFAULT):
    """Everything public before the prisoner commits."""
    room = st['room']
    mask = legal_mask(room)
    pr = predict_all(nb, st['hist'], room, mask)
    thr = max(1, P['thr'] - (1 if st['alert'] >= 2 else 0))
    top = tuple(p[0] for p in pr); second = tuple(p[1] for p in pr); conf = tuple(p[2] for p in pr)
    speaks = tuple(conf[g] >= thr and not st['stun'][g] for g in GUARDS)   # confident and on duty
    helper = tuple(None if (speaks[g] or st['stun'][g]) else _helper(g, speaks, conf) for g in GUARDS)
    return dict(mask=mask, top=top, second=second, conf=conf, thr=thr, confident=speaks,
                helper=helper, lockdown=st['alert'] == 3)


def guard_plan(st, view, P=DEFAULT):
    """[(guard, planned_room, random_share, random_options)] from public state only."""
    room = st['room']
    dests = tuple(sorted({dest(room, m) for m in range(4) if (view['mask'] >> m) & 1}))
    T = [dest(room, view['top'][g]) for g in GUARDS]
    hv = [None if view['helper'][g] is None else dest(room, view['second'][view['helper'][g]])
          for g in GUARDS]
    conf = view['confident']
    plan = []
    if not st['stun'][G1]:
        if conf[G1]:
            plan.append((G1, T[G1], P['q_amb'], dests))
        else:
            tgt = hv[G1] if hv[G1] is not None else NEAREST_EXIT[room]
            plan.append((G1, tgt, P['q_idle'], dests))
    if not st['stun'][G2]:
        tgt = T[G2] if conf[G2] else (hv[G2] if hv[G2] is not None else room)
        plan.append((G2, step_toward(st['chaser'], tgt), P['q_guard'], REACH[st['chaser']]))
    if not st['stun'][G3]:
        pat = st['pat']
        on_loop = pat == PATROL[st['pidx']]
        loop_target = PATROL[(st['pidx'] + 1) % len(PATROL)] if on_loop else PATROL[st['pidx']]
        if conf[G3] and T[G3] in REACH[pat]:
            nxt = T[G3]
        elif not conf[G3] and hv[G3] is not None:
            nxt = step_toward(pat, hv[G3])
        else:
            nxt = step_toward(pat, loop_target)
        plan.append((G3, nxt, P['q_guard'], REACH[pat]))
    if view['lockdown']:
        plan.append((G1B, dest(room, view['second'][G1]), P['q_amb2'], dests))
    return plan


place = ref.place          # CHOICE 1: same field layout as ref


def resolve(st, nb, move, seed, P=DEFAULT):
    """Apply one move. Returns (new_state, new_notebooks, events). Pure."""
    assert st['status'] == ACTIVE
    view = briefing(st, nb, P)
    room = st['room']
    d = dest(room, move)
    assert d is not None, 'illegal move'
    plan = guard_plan(st, view, P)
    pos = place(plan, seed)
    st = dict(st)

    caught = any(r == d for r, _ in pos.values())
    conf = view['confident']
    near = (not caught) and conf[G1] and move == view['top'][G1] and G1 in pos
    T = [dest(room, view['top'][g]) for g in GUARDS]
    stun = tuple(bool(P['stun'] and conf[g] and g in pos and not pos[g][1] and pos[g][0] == T[g]
                      and not caught and d != T[g]) for g in GUARDS)
    any_stun = any(stun)

    if P['learn']:
        nb = learn_all(nb, st['hist'], room, move)
    st['hist'] = push_hist(st['hist'], move)
    st['turn'] += 1

    if G3 in pos:
        new_pat = pos[G3][0]
        if st['pat'] == PATROL[st['pidx']] and new_pat == PATROL[(st['pidx'] + 1) % len(PATROL)]:
            st['pidx'] = (st['pidx'] + 1) % len(PATROL)
        st['pat'] = new_pat
    if G2 in pos:
        st['chaser'] = pos[G2][0]

    prev = st['alert']
    a = prev + (1 if (caught or near) else 0) - (1 if (any_stun and prev < 3) else 0)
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
            st['room'] = BUNK
            st['chaser'] = CHASER_HOME
    else:
        st['room'] = d
        if d in EXITS:
            st['status'] = ESCAPED
    if st['status'] == ACTIVE and st['turn'] >= P['turns']:
        st['status'] = TIMEOUT

    ev = dict(view=view, plan=plan, pos=pos, dest=d, caught=caught, near=near, stunned=stun,
              catchers=tuple(g for g, (r, _) in pos.items() if r == d),
              lockdown_started=(a == 3 and prev < 3))
    return st, nb, ev
