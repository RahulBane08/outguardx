"""OutguardX "hive v3" -- committed exit, SINGLE PLAYER, map-generic (18 Nov 2026). Reference model.

hive2.py + maps.py imported, never modified. Exactly two rule changes vs hive v2:

1. SWAP CATCH. If a guard moves from room X to room Y and the prisoner moves from Y to X in the same
   turn, the prisoner is caught (they pass through each other). The hive v2 endpoint rule stays:
   caught if any placed guard ends in the prisoner's destination.
2. TWO-TURN EXIT ("committed exit"). Each run has a public flag `opening` (0/1). On a stairs room:
   A with opening=0 -> the prisoner stays on the stairs and opening becomes 1;
   A with opening=1 -> the prisoner moves to the gate (escape unless caught);
   R / S            -> normal move, opening resets to 0. Hide stays illegal on the stairs.
   Any catch resets opening to 0. The history records A both times; moves, brains, circuits, roles,
   coordination, q, maps and spawns are unchanged. Opening is phase state, not Hide.
   Phase-aware destination adaptor dest3(): dest(stairs, A) = stairs if opening=0, gate if opening=1.
   It is used EVERYWHERE the rules compute a destination (guard forecasts T, lockdown options and
   Guard 1b, the prisoner's move). Guards respond only through their forecasts and roles: no rush rule.

Switches (like ref's learn/stun): P['swap'], P['opening']. DEFAULT = both on (hive v3).
SWAP_ONLY = hive v2 + swap catch (the control). Both off == hive v2 exactly (tested).

CHOICE list (unspecified; simplest Solidity-portable option):
  CHOICE 1 the swap test uses the guard's stored position before the turn (X) and its placed room
           after the roll (Y), random or planned alike. Guard 1b (lockdown) has no body, so it can
           never swap; stunned guards are not placed, so they cannot swap.
  CHOICE 2 a swap needs a real move by the prisoner (dest != room). Hide or the first A on the
           stairs (both stay) can only be caught by the endpoint rule.
  CHOICE 3 events report catchers = endpoint catchers + swap catchers (sorted, unique) and
           ev['swap'] = the swap catchers alone. Near miss and stun use the combined `caught`.
  CHOICE 4 opening becomes 1 only if: rule on, room is a stairs room, move A, opening was 0, not
           caught, and the run is still ACTIVE afterwards. Otherwise it is 0 after every turn
           (so a timeout, a catch, R, S, or the exit all clear it). A run starts with opening=0.
  CHOICE 5 the adaptor is a thin view of the Map whose only override is dest(); legal_mask is
           unchanged (A is legal on the stairs in both phases), REACH/DIST/patrols delegate.
  CHOICE 6 stun and near miss are the hive v2 formulas evaluated with the phase-aware T and dest
           (e.g. a guard confident in A at opening=0 forecasts the stairs, not the gate).
  CHOICE 7 on-chain cost: opening is 1 bit of run state; dest3 is one extra compare on the stairs.
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ref, hive2
from ref import A, R, S, H, push_hist, ACTIVE, ESCAPED, CAUGHT, TIMEOUT
from hive2 import G1, G2, G3, G1B, GUARDS

DEFAULT = dict(hive2.DEFAULT, swap=True, opening=True)
SWAP_ONLY = dict(DEFAULT, opening=False)          # control: hive v2 + swap catch only
HIVE2 = dict(DEFAULT, swap=False, opening=False)  # both switches off == hive v2

predict_all = hive2.predict_all
learn_all = hive2.learn_all
decay_all = hive2.decay_all
new_nb = hive2.new_nb
place = hive2.place


def dest3(M, room, move, opening, P=DEFAULT):
    """Phase-aware destination: the first A on the stairs stays put."""
    if P['opening'] and move == A and room in M.stairs and not opening:
        return room
    return M.dest(room, move)


class PhaseMap:
    """The map as seen in phase `opening` (CHOICE 5): dest() is phase-aware, all else delegates."""
    def __init__(self, M, opening, P=DEFAULT):
        self._M = M; self._o = opening; self._P = P

    def __getattr__(self, k):
        return getattr(self._M, k)

    def dest(self, room, move):
        return dest3(self._M, room, move, self._o, self._P)


def new_run(M):
    st = hive2.new_run(M)
    st['opening'] = 0
    return st


def briefing(M, st, nb, P=DEFAULT):
    """Everything public before the prisoner commits, incl. `opening` and phase-aware T."""
    v = hive2.briefing(PhaseMap(M, st['opening'], P), st, nb, P)
    v['opening'] = st['opening']
    return v


def coordinate(M, st, view):
    return hive2.coordinate(M, st, view)


def guard_plan(M, st, view, P=DEFAULT):
    return hive2.guard_plan(PhaseMap(M, st['opening'], P), st, view, P)


def resolve(M, st, nb, move, seed, P=DEFAULT):
    """Apply one move. Returns (new_state, new_notebooks, events). Pure."""
    assert st['status'] == ACTIVE
    o = st['opening']
    room = st['room']
    assert o == 0 or (P['opening'] and room in M.stairs), 'opening only on the stairs'
    view = briefing(M, st, nb, P)
    d = dest3(M, room, move, o, P)
    assert d is not None, 'illegal move'
    plan = guard_plan(M, st, view, P)
    pos = place(plan, seed)
    st = dict(st)

    end_c = {g for g, (r, _) in pos.items() if r == d}
    swap_c = {g for g in GUARDS if P['swap'] and g in pos and d != room
              and st['pos'][g] == d and pos[g][0] == room}
    catchers = tuple(sorted(end_c | swap_c))
    caught = bool(catchers)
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
    st['opening'] = int(P['opening'] and not caught and st['status'] == ACTIVE and room in M.stairs
                        and move == A and o == 0)                                      # CHOICE 4

    ev = dict(view=view, plan=plan, pos=pos, dest=d, caught=caught, near=near, stunned=stun,
              catchers=catchers, swap=tuple(sorted(swap_c)), opening=st['opening'],
              lockdown_started=(a == 3 and prev < 3))
    return st, nb, ev
