"""Mode-aware bots for OutguardX play modes (modes.py, PRISON-GAME.md 16.10 v4). New file; nothing imported is modified.

look()               lk tuple for the existing bot act() functions, by what the bot can see.
catch_prob()         EXACT P(move is caught) over the hidden-guard rolls and the place() bits, under the model
                     that the keccak roll words and the place() bit fields of the one seed are independent
                     uniform values (they all derive from seed[t]; exact over that idealisation, not over seeds).
strong_scripter()    argmin catch_prob (then phase distance to an exit, then move id).
wants_forfeit()      selective forfeiter rule (see its docstring).
mode_feinter_act()   habit with arrows, avoid confident pre-roll T without.
play_career_mode()   closed loop through modes.resolve (mirror of eval_p4.play_career).

Approximations (documented):
 * scripter look(): each hidden guard's plan entry is replaced by its exact MARGINAL final-room
   distribution, encoded as (g, room_top, q', opts') with q' = 1 - m(room_top) (mass off the pass-1 top room)
   and opts' = rooms (other than room_top) repeated ~200*m(x)/q' times (min 1).  Guards are then treated as
   independent, which loses the correlation the shared rolls create through coordination; rounding error
   ~1/400.  catch_prob() does NOT approximate: it re-plans per roll combination.
 * casual look(): hidden guards are "anywhere in reach" (q = 65536 over REACH[pos]); only shown arrows are used.
"""
import os, sys, random
from fractions import Fraction
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import ref, hive, hive2, hive3, hive6, maps, modes
import data as D
from hive3 import G1, G2, G3, G1B, GUARDS, PhaseMap, dest3
from modes import P_TOP

M, P0 = maps.HOUSE, hive3.DEFAULT
ONE = 65536


# ------------------------------------------------------------------ shared helpers
def hidden_guards(mode, shown):
    """Guards whose arrow the player does not see (the ones that get a hide roll)."""
    if mode == 'easy':
        return set()
    if mode == 'hard' or shown is None:
        return set(GUARDS)
    return set(GUARDS) - {shown}


def plan_for_rolls(M, st, view, P, mode, shown, second):
    """modes.plan_mode with the hide rolls given as an outcome set instead of seed-derived:
    `second` = guards whose roll says 'follow second'.  Only hidden confident guards are looked at.
    Returns dict(plan, top_final, T_final)."""
    assert mode in modes.MODES
    if mode == 'easy':
        return dict(plan=hive3.guard_plan(M, st, view, P), top_final=view['top'], T_final=view['T'])
    pm = PhaseMap(M, st['opening'], P)
    p1 = hive2.coordinate(pm, st, view)
    hidden = hidden_guards(mode, shown)
    top_final = list(view['top']); T_final = list(view['T'])
    for g in sorted(hidden):
        if view['confident'][g] and g in second:
            top_final[g] = view['second'][g]
            T_final[g] = pm.dest(st['room'], top_final[g])
    top_final = tuple(top_final); T_final = tuple(T_final)
    rv = dict(view, top=top_final, T=T_final)
    if mode == 'hard' or shown is None:
        coord = hive2.coordinate(pm, st, rv)
    else:
        e = next(x for x in p1 if x[0] == shown)
        coord = modes.coordinate(pm, st, T_final, view['confident'], fixed={shown: e[1]})
    return dict(plan=modes._entries(pm, st, view, P, coord), top_final=top_final, T_final=T_final)


def roll_combos(view, mode, shown):
    """[(weight Fraction, frozenset of guards rolled to 'second')] over hidden confident guards."""
    hc = sorted(g for g in hidden_guards(mode, shown) if view['confident'][g])
    out = []
    for mask in range(1 << len(hc)):
        w = Fraction(1); sec = set()
        for i, g in enumerate(hc):
            pt = Fraction(P_TOP[view['conf'][g]], ONE)
            if (mask >> i) & 1:
                sec.add(g); w *= 1 - pt
            else:
                w *= pt
        out.append((w, frozenset(sec)))
    return out


def p_end(entry, x):
    """Exact P(guard of this plan entry ends in room x) over its (roll, pick) bits."""
    g, planned, q, opts = entry
    k = modes._count_k(opts, x)
    return Fraction((ONE - q) * ONE * (planned == x) + q * k, ONE * ONE)


def _p_guard_catches(M, st, P, entry, d):
    room = st['room']; g = entry[0]
    p = p_end(entry, d)
    if P['swap'] and g != G1B and d != room and st['pos'][g] == d:
        p += p_end(entry, room)
    return p


def catch_prob(M, st, view, P, mode, shown, move):
    """EXACT P(caught) for `move`: sum over roll combos of 1 - prod_g P(g does not catch).
    Guards are independent given the combo (separate seed bit fields).  Includes G1b."""
    d = dest3(M, st['room'], move, st['opening'], P)
    assert d is not None, 'illegal move'
    if hive6.safe_cell_hold(st['room'], move):
        return Fraction(0)
    total = Fraction(0)
    for w, sec in roll_combos(view, mode, shown):
        plan = plan_for_rolls(M, st, view, P, mode, shown, sec)['plan']
        safe = Fraction(1)
        for e in plan:
            safe *= 1 - _p_guard_catches(M, st, P, e, d)
        total += w * (1 - safe)
    return total


def guard_marginals(M, st, view, P, mode, shown):
    """{g: {room: Fraction}} exact marginal final-room distribution per plan guard (rolls and place averaged)."""
    marg = {}
    for w, sec in roll_combos(view, mode, shown):
        plan = plan_for_rolls(M, st, view, P, mode, shown, sec)['plan']
        for e in plan:
            g, planned, q, opts = e
            m = marg.setdefault(g, {})
            for x in {planned} | set(opts):
                m[x] = m.get(x, 0) + w * p_end(e, x)
    return marg


# ------------------------------------------------------------------ look
def easy_look(M, st, nb, cs, P, brain):
    v = hive6.briefing(M, st, nb, cs, P, brain)
    return (v, v['confident'], v['top'], hive3.guard_plan(M, st, v, P))


def _shown_set(view, mode, shown):
    if mode == 'easy':
        return set(GUARDS)
    if mode == 'medium' and shown is not None:
        return {shown}
    return set()


def _encode_marginal(entry_top, m):
    """(g, room_top, q', opts') encoding of marginal m (see module docstring)."""
    g, room_top = entry_top[0], entry_top[1]
    rest = {x: v for x, v in m.items() if x != room_top and v > 0}
    tot = sum(rest.values())
    if tot == 0:
        return (g, room_top, 0, (room_top,))
    qp = int(round(tot * ONE))
    opts = []
    for x in sorted(rest):
        opts += [x] * max(1, int(round(200 * rest[x] / tot)))
    return (g, room_top, qp, tuple(opts))


def look(kind, M, st, nb, cs, P, brain, mode, shown):
    if kind == 'easy' or mode == 'easy':
        return easy_look(M, st, nb, cs, P, brain)
    v = hive6.briefing(M, st, nb, cs, P, brain)
    if kind == 'casual':
        vis = _shown_set(v, mode, shown)
        pm = PhaseMap(M, st['opening'], P)
        entries = modes._entries(pm, st, v, P, hive2.coordinate(pm, st, v))
        plan = []
        for g, planned, q, opts in entries:
            if g in vis or (g == G1B and G1 in vis):
                plan.append((g, planned, q, opts))
            elif g != G1B:                                   # hidden, non-stunned: anywhere in reach
                plan.append((g, st['pos'][g], ONE, pm.REACH[st['pos'][g]]))
        def mk(vals, zero):
            return tuple(vals[g] if g in vis else zero for g in GUARDS)
        v = dict(v, top=mk(v['top'], 0), second=mk(v['second'], 0), conf=mk(v['conf'], 0),
                 T=mk(v['T'], 0), confident=mk(v['confident'], False))
        return (v, v['confident'], v['top'], plan)
    if kind == 'scripter':
        hidden = hidden_guards(mode, shown)
        combos = roll_combos(v, mode, shown)
        plans = [plan_for_rolls(M, st, v, P, mode, shown, sec)['plan'] for _, sec in combos]
        top_plan = plans[0]                                      # all-top combo (first, mask 0)
        marg = guard_marginals(M, st, v, P, mode, shown)
        out = []
        for i, e in enumerate(top_plan):
            g = e[0]
            varies = any(pl[i] != e for pl in plans)
            if g != G1B and g in hidden and (v['confident'][g] or varies):
                out.append(_encode_marginal(e, marg[g]))
            else:
                out.append(e)
        return (v, v['confident'], v['top'], out)
    raise ValueError(kind)


# ------------------------------------------------------------------ bots
def _legal(v):
    return [m for m in range(4) if (v['mask'] >> m) & 1]


def strong_scripter(M, st, nb, cs, P, brain, mode, shown):
    """argmin over legal moves of (catch_prob, phase distance to nearest exit of the destination, move id)."""
    v = hive6.briefing(M, st, nb, cs, P, brain)
    X = D.X
    return min(_legal(v), key=lambda m: (catch_prob(M, st, v, P, mode, shown, m), D.X.PD[X.nxt(st, m)], m))


def wants_forfeit(M, st, nb, cs, move, seed, P, brain, mode, shown):
    """Selective forfeiter.  True iff revealing `move` would make some guard's notebook counter for
    (its context, move) REACH the confidence threshold P['thr'] where it was below it before
    (ref.ctr < thr before, >= thr after the modes.resolve notebook update).  Counters are read from the
    notebooks returned by modes.resolve, so a rule with learning off never forfeits."""
    _, nb2, _, _ = modes.resolve(M, st, nb, cs, move, seed, P, brain, mode, shown)
    thr = P['thr']
    for g in GUARDS:
        ctx = hive.CTX[g](st['hist'], st['room'])
        if ref.ctr(nb[g], ctx, move) < thr <= ref.ctr(nb2[g], ctx, move):
            return True
    return False


def mode_feinter_act(p, st, lk, mode, shown):
    """lk[0] must be the FULL pre-roll view.  Arrow shown -> habit; none -> legal move whose destination is
    not a confident guard's pre-roll T, ties by habit order."""
    v = lk[0]
    if mode == 'easy' or (mode == 'medium' and shown is not None):
        return D.route(st, v, D.X.PD, p['perm'])
    traps = {v['T'][g] for g in GUARDS if v['confident'][g]}
    return min(_legal(v), key=lambda m: (D.X.dest(st, m) in traps, p['perm'].index(m)))


# ------------------------------------------------------------------ closed loop
# Personal notebooks (ChipsP4 cs[0]) use ref.ctr: counter (ctx, m) lives at bit 8*ctx + 2*m.  The widest component is
# nb0 with ctx c0 = last-6-moves code in [0, 4**6) = [0, 4096): max bit index 8*4095 + 2*3 + 1 = 32767 -> 8 * 4096 = 32768 bits.
# (nb1 ctx = room*16+hist < 160, nb2 ctx = room < 10: both far narrower.)  decay_n is per 2-bit counter, so extra width is harmless.
PNB_BITS = 32768


def soft_n(c, nbits):
    """Soft fade of one notebook integer: every 2-bit counter equal to 3 becomes 2; 2, 1, 0 unchanged."""
    low = int('01' * (nbits // 2), 2)
    hi = (c >> 1) & low
    lo = c & low
    return c ^ (hi & lo)


def soft_all(nb):
    """soft_n on every guard notebook (like hive.decay_all)."""
    return tuple(soft_n(nb[g], hive.NB_BITS[g]) for g in GUARDS)


FADE_KEYS = ('easy', 'medium', 'hard')
FADE_VALUES = ('none', 'soft', 'full')
FADE_V3 = {'easy': 'none', 'medium': 'soft', 'hard': 'full'}      # pre-reg 2


def feint_branch(st, lk, eps, rng_state_draw):
    """Which branch as_feint / feint_ctrl takes this turn: 'eps' (random move), 'betray' (stairs, confident G1, top != A),
    else 'cond' (the conditioning line).  rng_state_draw = the eps draw value (peeked, not consumed)."""
    if rng_state_draw < eps:
        return 'eps'
    v, conf, top, plan = lk
    if st['room'] in D.X.M.stairs and conf[0] and top[0] != ref.A:
        return 'betray'
    return 'cond'


def peek_branch(p, st, lk, rng):
    """feint_branch with the eps draw peeked from `rng` (state saved and restored: moves and rng state unchanged)."""
    s0 = rng.getstate(); r = rng.random(); rng.setstate(s0)
    return feint_branch(st, lk, p['eps'], r)


def feint_ctrl_act(p, st, lk, nb, mem, pmem, rng, crng, counts=None, cmode=None):
    """Matched control for as_feint: identical to data.act -> balance_hive3.b_feint (same eps draw from the career
    rng, same stairs/betray branch, same final dodge) EXCEPT the conditioning line: want = crng.choice(legal)
    instead of the A/S alternation on mem['k'].  crng is a separate Random: never touches `rng`.
    counts: optional dict, counts[(cmode, branch)] += 1 (branch from peek_branch; changes no move and no rng state)."""
    import balance_hive3 as bh3
    v, conf, top, plan = lk
    L = D.legal(v)
    if counts is not None:
        k = (cmode, peek_branch(p, st, lk, rng)); counts[k] = counts.get(k, 0) + 1
    if rng.random() < p['eps']:
        return rng.choice(L)
    X = D.X
    if st['room'] in X.M.stairs and conf[0] and top[0] != ref.A:
        return bh3.dodge(X, st, v, plan, ref.A)
    want = crng.choice(L)
    return bh3.dodge(X, st, v, plan, want)


def play_career_mode(cid, ctype, brain, mode, kind, pol=None, seed=None, nruns=None, goff=0, forfeit=False,
                     nbmode='shared', forget='on', stats=None, detail=False, pforget='on', trace=None, counts=None):
    """Mirror of eval_p4.play_career stepping modes.resolve. -> (escaped, runs, forfeits).
    mode: str, or list of per-run modes (len nruns; run r uses mode[r]).
    nbmode 'shared' = one notebook set; 'mode' = one set per mode, a run reads/writes only its own mode's set
      (chip state cs is ONE shared object either way).
    forget 'on' = notebooks persist (deployed); 'off' = fresh hive6.new_nb() at the start of every run (cs persists);
      'fast' = hive6.decay_all(nb) once on every notebook set between runs.
    stats: optional dict filled with mode-mismatch counts stats[(run_mode, cat)] = [hits, total], cat in
      same/other/never = (guard, ctx) last trained in the same mode / another mode / never; hit = pre-roll top[g] == move.
    forget may also be a dict {'easy'|'medium'|'hard': 'none'|'soft'|'full'} (nbmode='mode' only): at the start of a run of
      mode m, if set m was played before in this career, apply none = nothing, soft = soft_all, full = hive.decay_all to NB[m]
      ONCE (the 'fastown' timing).  Other sets and the personal notebooks are untouched.
    ctype 'feint_ctrl': as_feint params, but the A/S conditioning is replaced by a uniform legal move from a separate rng.
    counts: optional dict; ctype 'as_feint' / 'feint_ctrl' add counts[(mode, 'eps'|'betray'|'cond')] += 1 per move (no effect on play).
    trace: optional list; gets (run, mode, 'start', NB-copy) after the fade and (run, mode, 'end', NB-copy) after the run.
    detail=True -> (escaped, runs, forfeits, [(mode, escaped_bool)])."""
    import eval_p4 as E
    pol = D if pol is None else pol
    seed = E.career_seed(cid) if seed is None else seed
    P = P0
    player = seed % 2 ** 160
    rng = random.Random(seed)
    special = ctype in ('strong', 'mode_feinter')
    crng = None
    if ctype == 'feint_ctrl':
        p = pol.new_params('as_feint', rng)              # same rng consumption as as_feint
        p['type'] = 'feint_ctrl'
        crng = random.Random(seed * 7 + 0xFE1A7)
    else:
        p = D.new_params('habitual', rng) if special else pol.new_params(ctype, rng)
        if special:
            p['type'] = ctype
    if isinstance(forget, dict):
        assert nbmode == 'mode' and tuple(sorted(forget)) == tuple(sorted(FADE_KEYS)), (nbmode, forget)
        assert all(v in FADE_VALUES for v in forget.values()), forget
    else:
        assert forget in ('on', 'off', 'fast', 'fastown'), forget
    assert nbmode in ('shared', 'mode'), nbmode
    NB = {k: hive6.new_nb() for k in (modes.MODES if nbmode == 'mode' else ('all',))}
    cs = brain.new_state(); esc = 0; forf = 0
    last_mode = {}; per_run = []; played = set()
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
            NB = {k: hive6.decay_all(v) for k, v in NB.items()}   # every set fades after ANY run
        elif forget == 'fastown' and key in played:
            NB[key] = hive6.decay_all(NB[key])                    # a set fades once between ITS OWN runs
        elif isinstance(forget, dict) and key in played:
            act_f = forget[key]                                   # ONLY the set being played, once, per mode policy
            if act_f == 'soft':
                NB[key] = soft_all(NB[key])
            elif act_f == 'full':
                NB[key] = hive6.decay_all(NB[key])
        played.add(key)
        if run > 0 and pforget != 'on':                  # chips' personal notebooks cs[0] (ChipsP4 layout: (pnb, last6))
            pnb = cs[0]
            pnb = tuple(0 for _ in pnb) if pforget == 'off' else tuple(hive.decay_n(c, PNB_BITS) for c in pnb)
            cs = (pnb,) + tuple(cs[1:])
        nb = NB[key]
        if trace is not None:
            trace.append((run, rmode, 'start', dict(NB)))
        grng = random.Random(seed * 1000 + run + goff)
        st = hive6.new_run(M); mem = {'k': 0}; pmem = {}
        if p['type'] == 'mixture' and p['per'] == 'run':
            pmem['cur'] = rng.choices(range(len(p['subs'])), p['w'])[0]
        prev_seed = None
        while st['status'] == ref.ACTIVE:
            shown = modes.shown_guard(st, rmode, player, run, prev_seed)
            if ctype == 'strong':
                mv = strong_scripter(M, st, nb, cs, P, brain, rmode, shown)
            elif ctype == 'mode_feinter':
                mv = mode_feinter_act(p, st, easy_look(M, st, nb, cs, P, brain), rmode, shown)
            elif ctype == 'feint_ctrl':
                lk = look(kind, M, st, nb, cs, P, brain, rmode, shown)
                mv = feint_ctrl_act(p, st, lk, nb, mem, pmem, rng, crng, counts, rmode)
            else:
                lk = look(kind, M, st, nb, cs, P, brain, rmode, shown)
                if counts is not None and ctype == 'as_feint':
                    kk = (rmode, peek_branch(p, st, lk, rng)); counts[kk] = counts.get(kk, 0) + 1
                mv = pol.act(p, st, lk, nb, mem, pmem, rng)
            seed_m = grng.getrandbits(256)
            if stats is not None:
                top = hive6.briefing(M, st, nb, cs, P, brain)['top']
                for g in GUARDS:
                    c = (g, hive.CTX[g](st['hist'], st['room']))
                    lm = last_mode.get(c)
                    cat = 'never' if lm is None else ('same' if lm == rmode else 'other')
                    h = stats.setdefault((rmode, cat), [0, 0])
                    h[0] += top[g] == mv; h[1] += 1
            if forfeit and wants_forfeit(M, st, nb, cs, mv, seed_m, P, brain, rmode, shown):
                forf += 1
                st = dict(st, status=ref.CAUGHT)               # contract: run ends CAUGHT, notebooks/cs untouched
                break
            ctxs = [(g, hive.CTX[g](st['hist'], st['room'])) for g in GUARDS] if stats is not None else ()
            st, nb, cs, ev = modes.resolve(M, st, nb, cs, mv, seed_m, P, brain, rmode, shown)
            for c in ctxs:
                last_mode[c] = rmode
            prev_seed = seed_m
            if ev['caught']:
                mem = {'k': 0}
            else:
                mem['k'] += 1
        NB[key] = nb
        if trace is not None:
            trace.append((run, rmode, 'end', dict(NB)))
        esc += st['status'] == ref.ESCAPED
        per_run.append((rmode, bool(st['status'] == ref.ESCAPED)))
    if detail:
        return esc, nruns, forf, per_run
    return esc, nruns, forf
