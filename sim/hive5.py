"""OutguardX "hive v5" -- COUNTER-BASED TEAM PLANNER, SINGLE PLAYER, map-generic (18 Nov 2026). Reference model.

hive3.py (+ hive2, hive, ref, maps) imported, never modified. ONE change vs hive v3 (no-decay, as the web
server runs; fading between runs is a harness choice, not part of these rules):

  The per-guard coordination (roles + "reserve uncovered primary forecasts") is replaced by a
  COUNTER-BASED team planner that chooses the three guards' next rooms jointly. It reads the same 2-bit
  counters the brains keep (summed, +1 smoothed); it is NOT a trained model and not claimed "smarter".

  1. Forecast. For every legal move m: w[m] = sum over the 3 brains of (counter[g][ctx_g][m] + 1)
     (each guard's own context: G1 last 2 moves, G2 room + last move, G3 last move).
  2. Lookahead (phase-aware, hive3.dest3): the prisoner's probability of each room after 1 move and after
     2 moves, and of reaching a gate within 2 moves. Fixed point: p1 = w1*ONE//W1, p12 = p1*w2//W2.
  3. Joint choice. Every joint option (each active guard: stay or step to a room in REACH[pos]; no two
     planned guards in one room) is scored
         score = 2*catch + block   (== catch + 0.5*block, integers only)
     catch = sum over legal m of p1[m] * risk(dest m), where risk is the ACTUAL catch probability of the
             whole placement incl. dice: each guard ends in its planned room with prob 1-q, else uniform
             over REACH[pos] (share q); swap catches included; lockdown G1b included -- the same quantity
             as the bots' public risk (balance_hive3.risk), in ONE fixed point.
     block = p of the prisoner's BEST 2-move path if that path does NOT escape this turn and some planned
             guard can step onto the path's end room next turn (end room in REACH[planned room]), else 0.
             A path that escapes THIS turn gets no late blocking credit (only the catch term counts).
     Max score, ties -> lexicographically smallest room tuple (guard order G1, G2, G3).
  4. Guard 1 soft duty: if the best option's score is not more than MARGIN above the best option with
     Guard 1 on her patrol step, she patrols (the best option with her on the patrol step is used).
Dice unchanged (hive3/ref place: random branch = REACH[pos]). Lockdown G1b unchanged (hive3).
Stun: hive3's rule EXACTLY (so a v5 - v3 difference measures planning only). Everything else hive3.resolve.

CHOICE list (unspecified; simplest Solidity-portable option):
  CHOICE 1 brains combine by SUMMING (counter+1) weights over the 3 guards, legal moves only. All three
           brains contribute even if a guard is stunned (stun stops a body, not a notebook).
  CHOICE 2 the lookahead uses the current notebooks and the hypothetical history push_hist(hist, m1); no
           learning, no catches inside the lookahead (pure forecast). A step-1 exit ends the path.
  CHOICE 3 "best 2-move path to a gate" = the path (m1, m2) whose end state (room, opening) has the
           smallest phase distance to an exit; ties -> higher probability, then lower (m1, m2). A path
           that exits at step 1 has distance 0 and is TERMINAL: block = 0 for it (CHOICE 3b, timing fix).
           Off the stairs no gate is reachable in 2 moves (two-turn gate), so the best path is the one
           that gets closest. "Blocked" = some planned guard's REACH contains the path's end room.
  CHOICE 4 only active (unstunned) guards are planned and must be distinct; a stunned guard's body does
           not block a room (hive3 never treated bodies as obstacles). If no distinct option exists
           (only possible after dice stacked guards), duplicates are allowed (counted in tests).
  CHOICE 5 Guard 1's patrol step = hive2.choose(pos, g1_cycle[w1], {}) (nearest REACH room to her
           outstanding waypoint, ties lowest id). MARGIN = ONE // 4 score units = 0.125 catch
           probability. She leaves patrol only when the gain is STRICTLY greater than MARGIN.
  CHOICE 6 random shares unchanged: G1 q_amb if her own brain is confident else q_idle; G2/G3 q_guard.
  CHOICE 7 stun = hive3 rule unchanged: confident guard placed by plan on dest3(own top), prisoner went
           elsewhere, no catch. (v1 of this file used a broader stun; withdrawn as a confound.)
  CHOICE 8 catch/near/swap/opening/alert/lockdown/waypoints: hive3 formulas, unchanged.
  CHOICE 9 fixed-point risk: p_end(x) = (ONE-q)*[planned==x] + q*count(x in opts)//len(opts);
           survival s = s*(ONE-p)//ONE per placed entry; risk = ONE - s; catch += p1*risk//ONE.
"""
import os, sys
from itertools import product
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ref, hive, hive2, hive3
from ref import A, R, S, H, ONE, push_hist, ACTIVE, ESCAPED, CAUGHT, TIMEOUT
from hive3 import G1, G2, G3, G1B, GUARDS, dest3, PhaseMap

DEFAULT = dict(hive3.DEFAULT)
MARGIN = ONE // 4                       # CHOICE 5

new_run = hive3.new_run
new_nb = hive3.new_nb
briefing = hive3.briefing
place = hive3.place
learn_all = hive3.learn_all
decay_all = hive3.decay_all            # not used by the rules (no fading); kept for harnesses


def next_opening(M, room, move, opening, P=DEFAULT):
    return int(P['opening'] and room in M.stairs and move == A and not opening)


_PD = {}


def phase_dist(M, P=DEFAULT):
    """(room, opening) -> fewest prisoner moves to an exit, phase-aware. Cached per map."""
    key = (M.name, P['opening'])
    if key in _PD:
        return _PD[key]
    d = {(e, 0): 0 for e in M.exits}
    for r in M.moves:
        d[r, 0] = d[r, 1] = 99
    for _ in range(3 * M.N):
        for r in M.moves:
            for o in (0, 1):
                for m in range(4):
                    x = dest3(M, r, m, o, P)
                    if x is not None:
                        d[r, o] = min(d[r, o], 1 + d[x, next_opening(M, r, m, o, P)])
    _PD[key] = d
    return d


def forecast(M, nb, hist, room):
    """{legal move: summed (counter+1) weight} (CHOICE 1)."""
    mask = M.legal_mask(room)
    return {m: sum(ref.ctr(nb[g], hive.CTX[g](hist, room), m) + 1 for g in GUARDS)
            for m in range(4) if (mask >> m) & 1}


def lookahead(M, st, nb, P=DEFAULT):
    """-> dict(step1=[(m1, room, p1)], paths=[(m1, m2|None, end_room, end_opening, p)], P1, P2, p_gate, best)."""
    room, o, hist = st['room'], st['opening'], st['hist']
    PD = phase_dist(M, P)
    w1 = forecast(M, nb, hist, room); W1 = sum(w1.values())
    step1, paths, P1, P2 = [], [], {}, {}
    p_gate = 0
    for m1 in sorted(w1):
        x = dest3(M, room, m1, o, P); o1 = next_opening(M, room, m1, o, P)
        p1 = w1[m1] * ONE // W1
        step1.append((m1, x, p1)); P1[x] = P1.get(x, 0) + p1
        if x in M.exits:
            paths.append((m1, None, x, 0, p1)); P2[x] = P2.get(x, 0) + p1; p_gate += p1
            continue
        w2 = forecast(M, nb, push_hist(hist, m1), x); W2 = sum(w2.values())
        for m2 in sorted(w2):
            y = dest3(M, x, m2, o1, P); o2 = next_opening(M, x, m2, o1, P)
            p = p1 * w2[m2] // W2
            paths.append((m1, m2, y, o2, p)); P2[y] = P2.get(y, 0) + p
            if y in M.exits:
                p_gate += p
    best = min(paths, key=lambda q: (PD[q[2], q[3]], -q[4], q[0], -1 if q[1] is None else q[1]))
    return dict(step1=step1, paths=paths, P1=P1, P2=P2, p_gate=p_gate, best=best)


def p_end(q, planned, opts, x):
    """Fixed-point probability that a placed entry ends in room x (CHOICE 9)."""
    return (ONE - q) * (planned == x) + q * opts.count(x) // len(opts)


def risk(M, st, entries, d):
    """ACTUAL catch probability (ONE units) if the prisoner's destination is d, for placed entries
    [(g, planned, q, opts)] incl. swap catches and G1b. Same formula as balance_hive3.risk."""
    room = st['room']; s = ONE
    for g, c, q, opts in entries:
        p = p_end(q, c, opts, d)
        if g != G1B and d != room and st['pos'][g] == d:
            p += p_end(q, c, opts, room)
        s = s * (ONE - p) // ONE
    return ONE - s


def score(M, st, L, entries):
    """2*catch + block for one joint option (integers)."""
    catch = sum(p1 * risk(M, st, entries, x) // ONE for m1, x, p1 in L['step1'])
    m1, m2, end, _, pb = L['best']
    terminal = m2 is None                                     # escapes this turn: no late credit
    block = pb if not terminal and any(end in M.REACH[c] for g, c, _, _ in entries if g != G1B) else 0
    return 2 * catch + block, catch, block


def entries_for(M, st, view, active, combo, P=DEFAULT):
    out = []
    for g, c in zip(active, combo):
        q = (P['q_amb'] if view['confident'][G1] else P['q_idle']) if g == G1 else P['q_guard']
        out.append((g, c, q, M.REACH[st['pos'][g]]))
    if view['lockdown']:                                      # hive2/hive3 G1b, phase-aware
        PM = PhaseMap(M, st['opening'], P); room = st['room']
        dests = tuple(sorted({PM.dest(room, m) for m in range(4) if (view['mask'] >> m) & 1}))
        out.append((G1B, PM.dest(room, view['second'][G1]), P['q_amb2'], dests))
    return out


def plan_team(M, st, nb, P=DEFAULT, margin=MARGIN):
    """-> dict(rooms={guard: room}, score, catch, block, duty, dup, L, entries). Deterministic, integer-only."""
    view = briefing(M, st, nb, P)
    active = [g for g in GUARDS if not st['stun'][g]]
    L = lookahead(M, st, nb, P)
    opts = [tuple(M.REACH[st['pos'][g]]) for g in active]
    def sc(combo): return score(M, st, L, entries_for(M, st, view, active, combo, P))
    scored = [(sc(c), c) for c in product(*opts) if len(set(c)) == len(c)]
    dup = not scored
    if dup:                                                   # CHOICE 4 fallback
        scored = [(sc(c), c) for c in product(*opts)]
    best = min(scored, key=lambda t: (-t[0][0], t[1]))
    duty = False
    if G1 in active:
        i = active.index(G1)
        patrol = hive2.choose(M, st['pos'][G1], M.g1_cycle[st['w1']], set())
        on = [t for t in scored if t[1][i] == patrol]
        if on:
            bd = min(on, key=lambda t: (-t[0][0], t[1]))
            if best[0][0] <= bd[0][0] + margin:
                duty = True                                   # Guard 1 kept on patrol
                best = bd
    (s, c, b), combo = best
    return dict(rooms=dict(zip(active, combo)), score=s, catch=c, block=b, duty=duty, dup=dup, L=L,
                entries=entries_for(M, st, view, active, combo, P))


def guard_plan(M, st, nb, view, P=DEFAULT):
    """[(guard, planned_room, random_share, random_options)] -- same shape as hive3.guard_plan."""
    return plan_team(M, st, nb, P)['entries']


def resolve(M, st, nb, move, seed, P=DEFAULT):
    """hive3.resolve with the team plan and the CHOICE 7 stun. Returns (new_state, new_notebooks, events)."""
    assert st['status'] == ACTIVE
    o = st['opening']
    room = st['room']
    assert o == 0 or (P['opening'] and room in M.stairs), 'opening only on the stairs'
    view = briefing(M, st, nb, P)
    d = dest3(M, room, move, o, P)
    assert d is not None, 'illegal move'
    plan = guard_plan(M, st, nb, view, P)
    pos = place(plan, seed)
    st = dict(st)

    end_c = {g for g, (r, _) in pos.items() if r == d}
    swap_c = {g for g in GUARDS if P['swap'] and g in pos and d != room
              and st['pos'][g] == d and pos[g][0] == room}
    catchers = tuple(sorted(end_c | swap_c))
    caught = bool(catchers)
    conf = view['confident']
    near = (not caught) and conf[G1] and move == view['top'][G1] and G1 in pos
    T = view['T']
    stun = tuple(bool(P['stun'] and conf[g] and g in pos and not pos[g][1] and pos[g][0] == T[g]
                      and not caught and d != T[g]) for g in GUARDS)                  # CHOICE 7 = hive3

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
                        and move == A and o == 0)

    ev = dict(view=view, plan=plan, pos=pos, dest=d, caught=caught, near=near, stunned=stun,
              catchers=catchers, swap=tuple(sorted(swap_c)), opening=st['opening'],
              lockdown_started=(a == 3 and prev < 3))
    return st, nb, ev
