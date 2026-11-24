"""G2 learned-target experiment, chunk G2a: the v5-G2 rules shim (runs/s23/g2-prereg.txt v2 A1-A3, A9; scope g2-scope.txt s1, s3, s5).
NEW FILE.  Nothing imported is modified: modes.py / hive*.py / bots_modes.py stay byte-identical (a step-5 manifest hashes them).

G2 action (what a learned G2 chip emits, 6 bits):  act = out & 15 in 0..15, conf = out >> 4 in 0..3.
  act 0          M0 G2 policy (chip confidence ignored)  == today's "G2off" exactly (A1).
  act 1..10      target room act-1 (HOUSE rooms 0..9, incl. both gates).
  act 11..15     invalid -> act 0 (a branch, never a revert).
A target is ACTIVE iff 1 <= act <= 10 and conf >= view['thr'] and G2 is not stunned.  Otherwise the turn is exactly M0.

v5-G2 rule (A3, after review r82), everything else is modes.py v4:
  * planner: an active target is G2's own choice, UNCONDITIONALLY: nxt = hive2.choose(pos, target, reserved)  (nearest room of REACH[pos] minus
    reserved by (DIST[target][x], x): ties -> lowest room id; stay if nothing is free), also when the target room itself is already reserved
    (the turn is then reservation-diverted).  nxt is reserved as usual.
  * G1/G3 cannot borrow the new target: they see the M0 forecast of G2 exactly as at act 0 (incl. G2's own M0 hide roll with the SAME word).
  * hidden G2 (hard, or medium and not the shown guard) with an active target reads ONE hide word r = hide_roll(seed, G2):
        r <  P_TOP[conf]  -> follows the target (the rest of the plan is built around it);
        r >= P_TOP[conf]  -> the WHOLE plan (shown guards' fixed rooms, reservations, rolls) is the act-0 plan with the same words.
    Every OTHER shown guard (medium) is planned exactly as at act 0 (fixed room = act-0 pre-roll plan, same in hit and miss; the arrow shows it);
    a shown G2 is fixed at its pre-roll target step; easy has no rolls.
  * stun (prereg v3 A10) = today's predicate with T = THIS turn's target: stunned only if G2 placed by plan (non-random) ON the target room
    (arrival), no team catch, prisoner elsewhere.  A far target (transit) or a reservation-diverted turn is never stun-eligible; a miss is baseline.
  * what the player sees (look7): v['T'][G2] = target, v['conf'][G2] = conf, v['confident'][G2] = True; v['top'/'second'][G2] stay the M0 values.
  * action 0 (or inactive) calls modes.plan_mode / bots_modes.look untouched; the event dict has the 'g2' key ONLY when a target is active.
  * ChipsG2L + decode_packed: the learned chip's 6-bit word -> act = out & 15, conf = out >> 4; learned() is the provider that reads it.

Eval side: play_career_g2() = bots_modes.play_career_mode (same RNG consumption, fade, nbmode) with a per-turn G2 action provider
  provider(M, st, nb, cs, P, brain, view, mode, shown) -> (act, conf)   (None = always act 0)
and optional hooks on_row(snap) (state before the player looks) and on_step(...) (every resolved move).
"""
import os, sys, random
from fractions import Fraction
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import ref, hive, hive2, hive3, hive6, maps, modes
import bots_modes as B
import data as D
import brain_p4 as BP
from ref import ACTIVE, ESCAPED, CAUGHT, TIMEOUT, push_hist
from hive3 import G1, G2, G3, G1B, GUARDS, PhaseMap, dest3
from hive2 import ORDER, SENDERS
from modes import P_TOP, hide_roll

M, P0 = maps.HOUSE, hive3.DEFAULT
ONE = 65536
NROOMS = len(M.REACH)
NO_TARGET = (0, 0)
FORBIDDEN_CORPORA = (20261121, 20261125)


# ------------------------------------------------------------------ action decode
def target_of(M, st, view, g2):
    """(act, conf) -> target room or None (action 0 / invalid / low confidence / G2 stunned)."""
    act, conf = g2
    assert 0 <= act <= 15 and 0 <= conf <= 3, g2
    # if G2 is stunned, or the action is not a room (0 = chase, 11..15 = invalid), or the confidence is below this turn's threshold, then there is
    # no target (a branch back to M0, never a revert); conf == thr counts as confident (same >= as brain_m3l.decide).
    if st['stun'][G2] or not (1 <= act <= 10) or conf < view['thr']:
        return None
    return act - 1                                  # act 1..10 = HOUSE room 0..9 (all 10 rooms incl. both gates)


# ------------------------------------------------------------------ learned-brain adapter + packed decoder
def decode_packed(out):
    """6-bit G2 chip output word -> (act, conf): act = out & 15 (low 4 bits), conf = out >> 4 (high 2 bits)."""
    assert 0 <= out < 64, out
    return out & 15, out >> 4


class ChipsG2L(BP.ChipsP4):
    """P4 brain whose G2 slot is a learned-target chip.  G1/G3 run their chips as in FULL; the G2 slot stays OFF for the M0 view (action 0 = M0 G2
    policy, A1) and the learned chip is read only through g2_action().  g2_eval: bits(219) -> 6-bit packed int (a real chip: B.eval_chip(chip, bits))."""

    def __init__(self, chips, g2_eval, **kw):
        kw['off'] = set(kw.get('off', ())) | {G2}
        super().__init__(chips, **kw)
        self.g2_eval = g2_eval

    def g2_action(self, M, st, nb, cs, P):
        bits = self.live_bits(M, st, nb, cs, hive3.briefing(M, st, nb, P), P, G2)
        return decode_packed(self.g2_eval(bits))


def learned(M, st, nb, cs, P, brain, view, mode, shown):
    """Provider reading the action from a ChipsG2L brain."""
    return brain.g2_action(M, st, nb, cs, P)


# ------------------------------------------------------------------ planner
def coordinate7(pm, st, T, conf, g2t=None, fixed=None):
    """modes.coordinate with ONE addition: an active G2 target (room) is G2's own choice, taken UNCONDITIONALLY: G2 steps to
    hive2.choose(pos, g2t, reserved) even when g2t itself is already reserved (then it is diverted).  T/conf are the M0 view (G1/G3 borrow
    from it: the new target is never broadcast).  g2t=None == modes.coordinate."""
    fixed = fixed or {}
    reserved = set(fixed.values()); out = []
    for g in ORDER:
        if st['stun'][g]:
            continue
        if g in fixed:
            out.append((g, fixed[g], None, None))
            continue
        p = st['pos'][g]
        tgt = src = None
        if g == G2 and g2t is not None:
            tgt, src = g2t, G2
        elif conf[g] and T[g] not in reserved and (g != G3 or T[g] in pm.REACH[p]):
            tgt, src = T[g], g
        else:
            for s in SENDERS:
                if s != g and conf[s] and T[s] in pm.REACH[p] and T[s] not in reserved:
                    tgt, src = T[s], s
                    break
        if tgt is None:
            tgt = hive2.default_target(pm, st, g)
        nxt = hive2.choose(pm, p, tgt, reserved)
        reserved.add(nxt)
        out.append((g, nxt, tgt, src))
    return out


def _diverted(coord, fixed, g2t):
    """True iff g2t was already reserved when G2 planned (an earlier guard, or a fixed shown guard, holds it): that turn is not stun-eligible (A10)."""
    reserved = {v for g, v in fixed.items() if g != G2}
    for e in coord:
        if e[0] == G2:
            break
        reserved.add(e[1])
    return g2t in reserved


def hides_g2(view, mode, shown):
    """True iff G2 reads a hide word this turn (medium non-shown, hard)."""
    return G2 in B.hidden_guards(mode, shown)


def roll_guards(view, mode, shown, g2t):
    """Guards that read a hide word: hidden AND (confident, or G2 with an active target)."""
    hid = B.hidden_guards(mode, shown)
    return [g for g in sorted(hid) if view['confident'][g] or (g == G2 and g2t is not None)]


def plan_rolled(M, st, view, P, mode, shown, words, g2t=None, c=3):
    """modes.plan_mode with the hide words given ({g: 16-bit word}; read only for roll_guards) and the G2 target rule (prereg A3).
    -> dict(p1, plan, top_final, T_final, rolls, follows, T_eff, conf_eff)."""
    assert mode in modes.MODES
    conf0 = view['confident']
    if g2t is not None and hides_g2(view, mode, shown) and words[G2] >= P_TOP[c]:
        # if hidden G2 misses its roll (word >= P_TOP[c]), then the WHOLE turn is the act-0 plan with the same words: no target influence survives
        o = plan_rolled(M, st, view, P, mode, shown, words, None, c)
        return dict(o, follows=False)
    pm = PhaseMap(M, st['opening'], P)
    p1 = coordinate7(pm, st, view['T'], conf0, g2t)
    top_final = list(view['top']); T_final = list(view['T'])
    rolls = {}
    for g in roll_guards(view, mode, shown, g2t):
        r = words[g]; rolls[g] = r
        # if a confident hidden guard's word is >= P_TOP[its conf], then it plays its second prediction.  For G2 with a hit this is only what
        # borrowers see (its own step is the target): G1/G3 see G2's M0 forecast exactly as at act 0, same word.
        if conf0[g] and r >= P_TOP[view['conf'][g]]:
            top_final[g] = view['second'][g]
            T_final[g] = pm.dest(st['room'], top_final[g])
    top_final = tuple(top_final); T_final = tuple(T_final)
    fixed = {}
    if mode == 'easy':
        coord = p1; top_final = view['top']; T_final = view['T']
    elif mode == 'hard' or shown is None:
        coord = coordinate7(pm, st, T_final, conf0, g2t)
    else:
        # a shown guard is planned exactly as at act 0: its fixed room comes from the act-0 pre-roll plan (independent of G2's target and roll, equal in the
        # hit and the miss branch); only a shown G2 is fixed at its own target step.  G2's target is then placed around those fixed rooms.
        src = p1 if shown == G2 else coordinate7(pm, st, view['T'], conf0, None)
        e = next(x for x in src if x[0] == shown)
        fixed = {shown: e[1]}
        coord = coordinate7(pm, st, T_final, conf0, g2t, fixed=fixed)
    diverted = _diverted(p1 if shown == G2 else coord, {} if shown == G2 else fixed, g2t) if g2t is not None else False
    conf_eff = list(conf0); T_eff = list(T_final)
    if g2t is not None:
        conf_eff[G2] = not diverted; T_eff[G2] = g2t        # arrival-based stun is eligible only if the target was free when G2 planned
    return dict(p1=p1, plan=modes._entries(pm, st, view, P, coord), top_final=top_final, T_final=T_final, rolls=rolls,
                follows=g2t is not None, T_eff=tuple(T_eff), conf_eff=tuple(conf_eff))


def _bins(thresholds):
    cuts = sorted({0, ONE, *thresholds})
    return [(cuts[i], cuts[i + 1]) for i in range(len(cuts) - 1)]


def outcomes(M, st, view, P, mode, shown, g2t=None, c=3):
    """Every distinct hide-word outcome: [(weight Fraction, plan_rolled dict)], weights sum to 1.  The first entry is the all-top/follow outcome.
    Exact over the 16-bit hide words (bins split at P_TOP thresholds)."""
    rg = roll_guards(view, mode, shown, g2t)
    per = []
    for g in rg:
        th = set()
        if g == G2 and g2t is not None:
            th.add(P_TOP[c])
            if view['confident'][G2]:
                th.add(P_TOP[view['conf'][G2]])
        else:
            th.add(P_TOP[view['conf'][g]])
        per.append([(lo, Fraction(hi - lo, ONE)) for lo, hi in _bins(th)])
    outs = [(Fraction(1), {})]
    for g, bl in zip(rg, per):
        outs = [(w * w2, {**d, g: lo}) for w, d in outs for lo, w2 in bl]
    return [(w, plan_rolled(M, st, view, P, mode, shown, d, g2t, c)) for w, d in outs]


def catch_prob7(M, st, view, P, mode, shown, move, g2t=None, c=3):
    """EXACT P(caught) for `move` (B.catch_prob with the G2 target rule).  g2t=None == B.catch_prob."""
    d = dest3(M, st['room'], move, st['opening'], P)
    assert d is not None, 'illegal move'
    if hive6.safe_cell_hold(st['room'], move):
        return Fraction(0)
    total = Fraction(0)
    for w, o in outcomes(M, st, view, P, mode, shown, g2t, c):
        safe = Fraction(1)
        for e in o['plan']:
            safe *= 1 - B._p_guard_catches(M, st, P, e, d)
        total += w * (1 - safe)
    return total


# ------------------------------------------------------------------ resolve (= modes.resolve + G2 target rule)
def resolve7(M, st, nb, cs, move, seed, P=P0, brain=hive6.M0, mode='easy', shown=None, g2=NO_TARGET):
    """modes.resolve with the v5-G2 planner.  g2 = (act, conf).  With an inactive g2 the plan IS modes.plan_mode's and every output
    equals modes.resolve's (the event dict has no extra key)."""
    from hive6 import briefing, place, learn_all
    A = ref.A
    assert st['status'] == ACTIVE
    o = st['opening']
    room = st['room']
    assert o == 0 or (P['opening'] and room in M.stairs), 'opening only on the stairs'
    view = briefing(M, st, nb, cs, P, brain)
    d = dest3(M, room, move, o, P)
    assert d is not None, 'illegal move'
    g2t = target_of(M, st, view, g2)
    if g2t is None:
        pmode = modes.plan_mode(M, st, view, P, mode, shown, seed)
        conf = view['confident']; T = pmode['T_final']; follows = False
    else:
        words = {g: hide_roll(seed, g) for g in roll_guards(view, mode, shown, g2t)}
        pmode = plan_rolled(M, st, view, P, mode, shown, words, g2t, g2[1])
        conf = pmode['conf_eff']; T = pmode['T_eff']; follows = pmode['follows']
    plan = pmode['plan']; top_final = pmode['top_final']; T_final = pmode['T_final']
    pos = place(plan, seed)
    st = dict(st)

    end_c = hive6.endpoint_catchers(pos, room, d, move)
    swap_c = {g for g in GUARDS if P['swap'] and g in pos and d != room
              and st['pos'][g] == d and pos[g][0] == room}
    catchers = tuple(sorted(end_c | swap_c))
    caught = bool(catchers)
    near = (not caught) and view['confident'][G1] and move == top_final[G1] and G1 in pos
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
                        and move == A and o == 0)

    ev = dict(view=view, plan=plan, pos=pos, dest=d, caught=caught, near=near, stunned=stun,
              catchers=catchers, swap=tuple(sorted(swap_c)), opening=st['opening'],
              lockdown_started=(a == 3 and prev < 3),
              mode=mode, shown=shown, p1=pmode['p1'], rolls=pmode['rolls'],
              top_final=top_final, T_final=T_final)
    if g2t is not None:
        ev['g2'] = dict(act=g2[0], conf=g2[1], target=g2t, follows=follows)      # only when a target is active (act 0 events are modes.resolve's exactly)
    return st, nb, cs, ev


# ------------------------------------------------------------------ what the player sees
def _view7(v, g2t, c):
    conf = list(v['conf']); cf = list(v['confident']); T = list(v['T'])
    conf[G2] = c; cf[G2] = True; T[G2] = g2t
    return dict(v, conf=tuple(conf), confident=tuple(cf), T=tuple(T))


def look7(kind, M, st, nb, cs, P, brain, mode, shown, g2=NO_TARGET):
    """bots_modes.look with the G2 target visible.  Inactive g2 -> bots_modes.look untouched."""
    v = hive6.briefing(M, st, nb, cs, P, brain)
    g2t = target_of(M, st, v, g2)
    if g2t is None:
        return B.look(kind, M, st, nb, cs, P, brain, mode, shown)
    c = g2[1]
    v7 = _view7(v, g2t, c)
    pm = PhaseMap(M, st['opening'], P)
    p1 = coordinate7(pm, st, v['T'], v['confident'], g2t)
    if mode == 'medium' and shown not in (None, G2):
        # the shown guard's arrow is its act-0 planned room (what resolution fixes), not a room shaped by G2's target
        p0 = {e[0]: e for e in coordinate7(pm, st, v['T'], v['confident'], None)}
        p1 = [p0[e[0]] if e[0] == shown else e for e in p1]
    entries = modes._entries(pm, st, v, P, p1)
    if kind == 'easy' or mode == 'easy':
        return (v7, v7['confident'], v7['top'], entries)
    if kind == 'casual':
        vis = B._shown_set(v, mode, shown)
        plan = []
        for g, planned, q, opts in entries:
            if g in vis or (g == G1B and G1 in vis):
                plan.append((g, planned, q, opts))
            elif g != G1B:
                plan.append((g, st['pos'][g], ONE, pm.REACH[st['pos'][g]]))
        mk = lambda vals, zero: tuple(vals[g] if g in vis else zero for g in GUARDS)
        v7 = dict(v7, top=mk(v7['top'], 0), second=mk(v7['second'], 0), conf=mk(v7['conf'], 0),
                  T=mk(v7['T'], 0), confident=mk(v7['confident'], False))
        return (v7, v7['confident'], v7['top'], plan)
    if kind == 'scripter':
        hidden = B.hidden_guards(mode, shown)
        outs = outcomes(M, st, v, P, mode, shown, g2t, c)
        plans = [o['plan'] for _, o in outs]
        top_plan = plans[0]
        marg = {}
        for w, o in outs:
            for e in o['plan']:
                m = marg.setdefault(e[0], {})
                for x in {e[1]} | set(e[3]):
                    m[x] = m.get(x, 0) + w * B.p_end(e, x)
        out = []
        for i, e in enumerate(top_plan):
            g = e[0]
            varies = any(pl[i] != e for pl in plans)
            if g != G1B and g in hidden and (v7['confident'][g] or varies):
                out.append(B._encode_marginal(e, marg[g]))
            else:
                out.append(e)
        return (v7, v7['confident'], v7['top'], out)
    raise ValueError(kind)


def strong_scripter7(M, st, nb, cs, P, brain, mode, shown, g2=NO_TARGET):
    v = hive6.briefing(M, st, nb, cs, P, brain)
    g2t = target_of(M, st, v, g2)
    if g2t is None:
        return B.strong_scripter(M, st, nb, cs, P, brain, mode, shown)
    return min(B._legal(v), key=lambda m: (catch_prob7(M, st, v, P, mode, shown, m, g2t, g2[1]), D.X.PD[D.X.nxt(st, m)], m))


# ------------------------------------------------------------------ provider helpers
def forced(act, conf=3):
    """Provider that always plays the same (act, conf)."""
    def prov(M, st, nb, cs, P, brain, view, mode, shown):
        return (act, conf)
    return prov


# ------------------------------------------------------------------ closed loop
def play_career_g2(cid, ctype, brain, mode, kind, pol=None, seed=None, nruns=None, goff=0, nbmode='shared', forget='on',
                   provider=None, detail=False, pforget='on', trace=None, counts=None, on_row=None, on_step=None):
    """Mirror of bots_modes.play_career_mode (forfeit / stats unsupported) stepping resolve7 with a per-turn G2 action provider.
    -> (escaped, runs, 0) or, detail=True, (escaped, runs, 0, [(mode, escaped_bool)]).
    on_row(snap): called once per turn BEFORE the player looks (snap holds LIVE objects: copy before keeping).
    on_step(info): called after every resolve7."""
    import eval_p4 as E
    pol = D if pol is None else pol
    seed = E.career_seed(cid) if seed is None else seed
    P = P0
    player = seed % 2 ** 160
    rng = random.Random(seed)
    special = ctype in ('strong', 'mode_feinter')
    crng = None
    if ctype == 'feint_ctrl':
        p = pol.new_params('as_feint', rng)
        p['type'] = 'feint_ctrl'
        crng = random.Random(seed * 7 + 0xFE1A7)
    else:
        p = D.new_params('habitual', rng) if special else pol.new_params(ctype, rng)
        if special:
            p['type'] = ctype
    if isinstance(forget, dict):
        assert nbmode == 'mode' and tuple(sorted(forget)) == tuple(sorted(B.FADE_KEYS)), (nbmode, forget)
        assert all(v in B.FADE_VALUES for v in forget.values()), forget
    else:
        assert forget in ('on', 'off', 'fast', 'fastown'), forget
    assert nbmode in ('shared', 'mode'), nbmode
    NB = {k: hive6.new_nb() for k in (modes.MODES if nbmode == 'mode' else ('all',))}
    cs = brain.new_state(); esc = 0
    per_run = []; played = set()
    n = rng.randint(3, 6)
    nruns = n if nruns is None else nruns
    if trace is not None:
        trace.append((-1, None, 'params', dict(p)))
    if not isinstance(mode, str):
        assert len(mode) == nruns, (len(mode), nruns)
    for run in range(nruns):
        rmode = mode if isinstance(mode, str) else mode[run]
        key = rmode if nbmode == 'mode' else 'all'
        if forget == 'off':
            NB = {k: hive6.new_nb() for k in NB}
        elif forget == 'fast' and run > 0:
            NB = {k: hive6.decay_all(v) for k, v in NB.items()}
        elif forget == 'fastown' and key in played:
            NB[key] = hive6.decay_all(NB[key])
        elif isinstance(forget, dict) and key in played:
            act_f = forget[key]
            if act_f == 'soft':
                NB[key] = B.soft_all(NB[key])
            elif act_f == 'full':
                NB[key] = hive6.decay_all(NB[key])
        played.add(key)
        if run > 0 and pforget != 'on':
            pnb = cs[0]
            pnb = tuple(0 for _ in pnb) if pforget == 'off' else tuple(hive.decay_n(c_, B.PNB_BITS) for c_ in pnb)
            cs = (pnb,) + tuple(cs[1:])
        nb = NB[key]
        if trace is not None:
            trace.append((run, rmode, 'start', dict(NB)))
        grng = random.Random(seed * 1000 + run + goff)
        st = hive6.new_run(M); mem = {'k': 0}; pmem = {}
        if p['type'] == 'mixture' and p['per'] == 'run':
            pmem['cur'] = rng.choices(range(len(p['subs'])), p['w'])[0]
        prev_seed = None
        while st['status'] == ACTIVE:
            shown = modes.shown_guard(st, rmode, player, run, prev_seed)
            if on_row is not None:
                on_row(dict(cid=cid, ctype=ctype, run=run, turn=st['turn'], mode=rmode, shown=shown, player=player, prev_seed=prev_seed,
                            kind=kind, pol=pol, M=M, P=P, brain=brain, st=st, nb=nb, cs=cs, p=p, mem=mem, pmem=pmem, rng=rng, grng=grng))
            if provider is None:
                g2 = NO_TARGET
            else:
                g2 = provider(M, st, nb, cs, P, brain, hive6.briefing(M, st, nb, cs, P, brain), rmode, shown)
            if ctype == 'strong':
                mv = strong_scripter7(M, st, nb, cs, P, brain, rmode, shown, g2)
            elif ctype == 'mode_feinter':
                mv = B.mode_feinter_act(p, st, look7('easy', M, st, nb, cs, P, brain, rmode, shown, g2), rmode, shown)
            elif ctype == 'feint_ctrl':
                lk = look7(kind, M, st, nb, cs, P, brain, rmode, shown, g2)
                mv = B.feint_ctrl_act(p, st, lk, nb, mem, pmem, rng, crng, counts, rmode)
            else:
                lk = look7(kind, M, st, nb, cs, P, brain, rmode, shown, g2)
                if counts is not None and ctype == 'as_feint':
                    kk = (rmode, B.peek_branch(p, st, lk, rng)); counts[kk] = counts.get(kk, 0) + 1
                mv = pol.act(p, st, lk, nb, mem, pmem, rng)
            seed_m = grng.getrandbits(256)
            st0, nb0, cs0 = st, nb, cs
            st, nb, cs, ev = resolve7(M, st, nb, cs, mv, seed_m, P, brain, rmode, shown, g2)
            if on_step is not None:
                on_step(dict(run=run, mode=rmode, shown=shown, move=mv, seed=seed_m, g2=g2, st0=st0, nb0=nb0, cs0=cs0, st=st, nb=nb, cs=cs, ev=ev))
            prev_seed = seed_m
            if ev['caught']:
                mem = {'k': 0}
            else:
                mem['k'] += 1
        NB[key] = nb
        if trace is not None:
            trace.append((run, rmode, 'end', dict(NB)))
        esc += st['status'] == ESCAPED
        per_run.append((rmode, bool(st['status'] == ESCAPED)))
    if detail:
        return esc, nruns, 0, per_run
    return esc, nruns, 0
