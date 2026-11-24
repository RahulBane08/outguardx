"""OutguardX "hive v6" = hive3 + last-4-moves state + brain (chip) slot hook + planner switch. New model.

hive3.py / hive5.py are imported, never modified.  Apart from Cell Hold safety, with brain=M0 and planner='hive3' this is hive3
exactly (st gains one extra key, 'last4'); with planner='hive5' it is hive5 exactly.

st['last4']: the last 4 moves of THIS run, oldest first, appended on every resolved move, NOT reset by a
catch, reset only by new_run.  Same rule as train/data.py (moves_run -> raw_rec 'last' = moves_run[-4:];
moves_run starts empty each run, appended every move, a catch only resets the bot's own mem, not moves_run).

Brain: pure object with new_state() -> cs; view(M, st, nb, cs, view, P) -> NEW view dict;
learn(M, st_before, cs, move) -> new cs.  A brain may change only 'top','second','conf','confident';
briefing() recomputes 'T' for guards whose top changed, with hive3.PhaseMap(M, opening, P).dest, and
asserts every top is legal under view['mask'].  M0 is the identity brain.

resolve() is hive3.resolve (L95-168) with ONLY these diffs:
  1. view = hive6.briefing(M, st, nb, cs, P, brain)   (brain hook; same as hive3.briefing under M0)
  2. plan = hive3.guard_plan(M, st, view, P) if planner == 'hive3' else hive5.guard_plan(M, st, nb, view, P)
  3. cs = brain.learn(M, st_before, cs, move), called just before the notebook learn
  4. st['last4'] updated next to the hist push
  Signature gains cs/brain/planner and returns (st, nb, cs, ev).
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ref, hive2, hive3, hive5
from ref import A, R, S, H, push_hist, ACTIVE, ESCAPED, CAUGHT, TIMEOUT
from hive3 import G1, G2, G3, G1B, GUARDS, dest3, PhaseMap

DEFAULT = dict(hive3.DEFAULT)
SWAP_ONLY = hive3.SWAP_ONLY
HIVE2 = hive3.HIVE2

predict_all = hive3.predict_all
learn_all = hive3.learn_all
decay_all = hive3.decay_all
new_nb = hive3.new_nb
place = hive3.place

BRAIN_KEYS = ('top', 'second', 'conf', 'confident')


class M0:
    """Identity brain: no chip."""
    @staticmethod
    def new_state():
        return None

    @staticmethod
    def view(M, st, nb, cs, view, P):
        return view

    @staticmethod
    def learn(M, st_before, cs, move):
        return cs


def new_run(M):
    st = hive3.new_run(M)
    st['last4'] = ()
    return st


def briefing(M, st, nb, cs=None, P=DEFAULT, brain=M0):
    base = hive3.briefing(M, st, nb, P)
    v = brain.view(M, st, nb, cs, base, P)
    if v is base:
        return v
    assert v is not base and set(v) == set(base), 'brain must return a new view with the same keys'
    for k in base:
        assert k in BRAIN_KEYS or k == 'T' or v[k] == base[k], f'brain changed {k!r}'
    pm = PhaseMap(M, st['opening'], P)
    T = list(base['T'])
    for g in GUARDS:
        assert (v['mask'] >> v['top'][g]) & 1, 'brain top is illegal under mask'
        if v['top'][g] != base['top'][g]:
            T[g] = pm.dest(st['room'], v['top'][g])
    v = dict(v); v['T'] = tuple(T)
    return v


def safe_cell_hold(room, move):
    return room == 0 and move == H  # Cell in both maps


def endpoint_catchers(pos, room, dest, move):
    if safe_cell_hold(room, move):
        return set()
    return {g for g, (r, _) in pos.items() if r == dest}


def resolve(M, st, nb, cs, move, seed, P=DEFAULT, brain=M0, planner='hive3'):
    """Apply one move. Returns (new_state, new_notebooks, events). Pure."""
    assert st['status'] == ACTIVE
    o = st['opening']
    room = st['room']
    assert o == 0 or (P['opening'] and room in M.stairs), 'opening only on the stairs'
    view = briefing(M, st, nb, cs, P, brain)
    d = dest3(M, room, move, o, P)
    assert d is not None, 'illegal move'
    plan = (hive3.guard_plan(M, st, view, P) if planner == 'hive3'
            else hive5.guard_plan(M, st, nb, view, P))
    pos = place(plan, seed)
    st = dict(st)

    end_c = endpoint_catchers(pos, room, d, move)
    swap_c = {g for g in GUARDS if P['swap'] and g in pos and d != room
              and st['pos'][g] == d and pos[g][0] == room}
    catchers = tuple(sorted(end_c | swap_c))
    caught = bool(catchers)
    conf = view['confident']; T = view['T']
    near = (not caught) and conf[G1] and move == view['top'][G1] and G1 in pos
    stun = tuple(bool(P['stun'] and conf[g] and g in pos and not pos[g][1] and pos[g][0] == T[g]
                      and not caught and d != T[g]) for g in GUARDS)

    cs = brain.learn(M, st, cs, move)       # st is still the state before the move
    if P['learn']:
        nb = learn_all(nb, st['hist'], room, move)
    st['hist'] = push_hist(st['hist'], move)
    st['last4'] = (tuple(st['last4']) + (move,))[-4:]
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
    return st, nb, cs, ev
