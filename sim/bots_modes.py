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
PNB_BITS = 4096          # >= any personal-notebook width; decay_n is per 2-bit counter, so extra width is harmless
def play_career_mode(cid, ctype, brain, mode, kind, pol=None, seed=None, nruns=None, goff=0, forfeit=False,
                     nbmode='shared', forget='on', stats=None, detail=False, pforget='on'):
    """Mirror of eval_p4.play_career stepping modes.resolve. -> (escaped, runs, forfeits).
    mode: str, or list of per-run modes (len nruns; run r uses mode[r]).
    nbmode 'shared' = one notebook set; 'mode' = one set per mode, a run reads/writes only its own mode's set
      (chip state cs is ONE shared object either way).
    forget 'on' = notebooks persist (deployed); 'off' = fresh hive6.new_nb() at the start of every run (cs persists);
      'fast' = hive6.decay_all(nb) once on every notebook set between runs.
    stats: optional dict filled with mode-mismatch counts stats[(run_mode, cat)] = [hits, total], cat in
      same/other/never = (guard, ctx) last trained in the same mode / another mode / never; hit = pre-roll top[g] == move.
    detail=True -> (escaped, runs, forfeits, [(mode, escaped_bool)])."""
    import eval_p4 as E
    pol = D if pol is None else pol
    seed = E.career_seed(cid) if seed is None else seed
    P = P0
    player = seed % 2 ** 160
    rng = random.Random(seed)
    special = ctype in ('strong', 'mode_feinter')
    p = D.new_params('habitual', rng) if special else pol.new_params(ctype, rng)
    if special:
        p['type'] = ctype
    assert nbmode in ('shared', 'mode') and forget in ('on', 'off', 'fast', 'fastown')
    NB = {k: hive6.new_nb() for k in (modes.MODES if nbmode == 'mode' else ('all',))}
    cs = brain.new_state(); esc = 0; forf = 0
    last_mode = {}; per_run = []; played = set()
    n = rng.randint(3, 6)
    nruns = n if nruns is None else nruns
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
        played.add(key)
        if run > 0 and pforget != 'on':                  # chips' personal notebooks cs[0] (ChipsP4 layout: (pnb, last6))
            pnb = cs[0]
            pnb = tuple(0 for _ in pnb) if pforget == 'off' else tuple(hive.decay_n(c, PNB_BITS) for c in pnb)
            cs = (pnb,) + tuple(cs[1:])
        nb = NB[key]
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
            else:
                lk = look(kind, M, st, nb, cs, P, brain, rmode, shown)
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
        esc += st['status'] == ref.ESCAPED
        per_run.append((rmode, bool(st['status'] == ref.ESCAPED)))
    if detail:
        return esc, nruns, forf, per_run
    return esc, nruns, forf
