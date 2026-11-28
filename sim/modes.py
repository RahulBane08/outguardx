"""OutguardX play modes (PRISON-GAME.md 16.10 v4): easy / medium / hard on top of hive6 (planner hive3).

Easy is hive6.resolve(planner='hive3') bit for bit.  Medium/hard hide some guards' arrows from the
player and, for hidden confident guards, roll (hide_roll) whether the guard really follows its top
prediction (P_TOP[conf]) or its second.  New file; hive*.py / ref.py are imported, never modified.
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from Crypto.Hash import keccak
import ref, hive2, hive3, hive6
from ref import ACTIVE, ESCAPED, CAUGHT, TIMEOUT, push_hist
from hive3 import G1, G2, G3, G1B, GUARDS, dest3, PhaseMap
from hive2 import ORDER, SENDERS

MODES = ('easy', 'medium', 'hard')
P_TOP = {3: 58982, 2: 49152, 1: 32768, 0: 32768}
DEFAULT = hive6.DEFAULT
THREE_GUARD = {**DEFAULT, "alert_max": 2}


# ------------------------------------------------------------------ abi + keccak
def _keccak(b):
    return keccak.new(digest_bits=256).update(b).digest()


def _w(x):
    return int(x).to_bytes(32, 'big')


def _str_tail(s):
    d = s.encode()
    return _w(len(d)) + d + b'\0' * (-len(d) % 32)


def abi_encode(*args):
    """Solidity abi.encode for ints (uint/address/uint8: one word) and str (dynamic)."""
    head_len = 32 * len(args)
    head, tail = b'', b''
    for a in args:
        if isinstance(a, str):
            head += _w(head_len + len(tail)); tail += _str_tail(a)
        else:
            head += _w(a)
    return head + tail


def kec(*args):
    return _keccak(abi_encode(*args))


def hide_roll(seed, g):
    """uint16(uint256(keccak256(abi.encode(seed, "hide", uint8(g)))))."""
    return int.from_bytes(kec(seed, 'hide', g), 'big') & 0xFFFF


def shown_guard(st, mode, player, run_id, prev_seed):
    """Index of the guard whose arrow is shown (medium only), else None."""
    if mode != 'medium':
        return None
    eligible = [g for g in GUARDS if not st['stun'][g]]
    if not eligible:
        return None
    if st['turn'] == 0:
        h = kec(player, run_id, 'show0')
    else:
        h = kec(prev_seed, 'show')
    return eligible[int.from_bytes(h, 'big') % len(eligible)]


def _count_k(opts, planned):
    """#v in [0,65536) with opts[v % n] == planned, closed form."""
    n = len(opts)
    return sum((65536 - i + n - 1) // n for i, o in enumerate(opts) if o == planned)


def arrow_odds(q, opts, planned):
    """Exact (num, den): chance the guard ends in `planned` given random share q/65536."""
    k = _count_k(opts, planned)
    return (65536 - q) * 65536 + q * k, 65536 ** 2


# ------------------------------------------------------------------ planning
def coordinate(pm, st, T, conf, fixed=None):
    """hive2.coordinate generalised: `fixed` {g: room} guards keep that room, their room is reserved
    from the start, and they are skipped by the pass (their entry stays in ORDER position).
    fixed=None is hive2.coordinate (T/conf = view['T'] / view['confident'])."""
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
        if conf[g] and T[g] not in reserved and (g != G3 or T[g] in pm.REACH[p]):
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


def _entries(pm, st, view, P, coord):
    """Plan entries from a coordinate() result, exactly like hive2.guard_plan (incl. lockdown G1b)."""
    room = st['room']; plan = []
    for g, nxt, _, _ in coord:
        q = (P['q_amb'] if view['confident'][G1] else P['q_idle']) if g == G1 else P['q_guard']
        plan.append((g, nxt, q, pm.REACH[st['pos'][g]]))
    if view['lockdown']:
        dests = tuple(sorted({pm.dest(room, m) for m in range(4) if (view['mask'] >> m) & 1}))
        plan.append((G1B, pm.dest(room, view['second'][G1]), P['q_amb2'], dests))
    return plan


def plan_mode(M, st, view, P, mode, shown, seed):
    assert mode in MODES
    pm = PhaseMap(M, st['opening'], P)
    p1 = hive2.coordinate(pm, st, view)
    if mode == 'easy':
        return dict(p1=p1, plan=hive3.guard_plan(M, st, view, P), rolled_view=view,
                    top_final=view['top'], T_final=view['T'], rolls={})
    hidden = set(GUARDS) if (mode == 'hard' or shown is None) else set(GUARDS) - {shown}
    rolls = {g: hide_roll(seed, g) for g in sorted(hidden) if view['confident'][g]}
    top_final = list(view['top']); T_final = list(view['T'])
    for g, r in rolls.items():
        top_final[g] = view['second'][g] if r >= P_TOP[view['conf'][g]] else view['top'][g]
        T_final[g] = pm.dest(st['room'], top_final[g])
    top_final = tuple(top_final); T_final = tuple(T_final)
    rv = dict(view, top=top_final, T=T_final)
    if mode == 'hard' or shown is None:
        coord = hive2.coordinate(pm, st, rv)
    else:
        assert T_final[shown] == view['T'][shown]       # shown is never rolled
        e = next(x for x in p1 if x[0] == shown)
        coord = coordinate(pm, st, T_final, view['confident'], fixed={shown: e[1]})
    return dict(p1=p1, plan=_entries(pm, st, view, P, coord), rolled_view=rv,
                top_final=top_final, T_final=T_final, rolls=rolls)


# ------------------------------------------------------------------ resolve (= hive6.resolve + 3 diffs)
def resolve(M, st, nb, cs, move, seed, P=DEFAULT, brain=hive6.M0, mode='easy', shown=None):
    from hive6 import briefing, place, learn_all
    A = ref.A
    assert st['status'] == ACTIVE
    o = st['opening']
    room = st['room']
    assert o == 0 or (P['opening'] and room in M.stairs), 'opening only on the stairs'
    view = briefing(M, st, nb, cs, P, brain)
    d = dest3(M, room, move, o, P)
    assert d is not None, 'illegal move'
    pmode = plan_mode(M, st, view, P, mode, shown, seed)             # DIFF 1: plan
    plan = pmode['plan']; top_final = pmode['top_final']; T_final = pmode['T_final']
    pos = place(plan, seed)
    st = dict(st)

    end_c = hive6.endpoint_catchers(pos, room, d, move)
    swap_c = {g for g in GUARDS if P['swap'] and g in pos and d != room
              and st['pos'][g] == d and pos[g][0] == room}
    catchers = tuple(sorted(end_c | swap_c))
    caught = bool(catchers)
    conf = view['confident']; T = T_final
    near = (not caught) and conf[G1] and move == top_final[G1] and G1 in pos          # DIFF 2
    stun = tuple(bool(P['stun'] and conf[g] and g in pos and not pos[g][1] and pos[g][0] == T[g]
                      and not caught and d != T[g]) for g in GUARDS)                  # DIFF 3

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
    a = max(0, min(P.get("alert_max", 3), a))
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
              lockdown_started=(a == 3 and prev < 3),
              mode=mode, shown=shown, p1=pmode['p1'], rolls=pmode['rolls'],
              top_final=top_final, T_final=T_final)
    return st, nb, cs, ev


# ------------------------------------------------------------------ what the player sees
def public_briefing(M, st, nb, cs, P, brain, mode, shown):
    assert mode in MODES
    view = hive6.briefing(M, st, nb, cs, P, brain)
    pm = PhaseMap(M, st['opening'], P)
    p1 = hive2.coordinate(pm, st, view)
    entries = _entries(pm, st, view, P, p1)
    if mode == 'easy':
        vis = set(GUARDS)
    elif mode == 'medium':
        vis = {shown} if shown is not None else set()
    else:
        vis = set()
    arrows = []
    for g, planned, q, opts in entries:
        if mode == 'easy' or (mode == 'medium' and (g in vis or (g == G1B and G1 in vis and view['lockdown']))):
            num, den = arrow_odds(q, opts, planned)
            arrows.append((g, planned, num, den))

    def mask_(vals, zero):
        return tuple(vals[g] if g in vis else zero for g in GUARDS)
    return dict(pos=st['pos'], room=st['room'], mask=view['mask'], alert=st['alert'],
                alertMax=P.get("alert_max", 3),
                lockdown=view['lockdown'], opening=st['opening'], mode=mode, shown=shown, arrows=arrows,
                top=mask_(view['top'], 0), second=mask_(view['second'], 0), conf=mask_(view['conf'], 0),
                T=mask_(view['T'], 0), confident=mask_(view['confident'], False))


# ------------------------------------------------------------------ self test
def _selftest():
    h = '0x' + kec(123456789, 'hide', 0).hex()
    assert h == '0x4d0f4a887196443c784fa693fffc90738e49c9ec5cebf504c9bb3e1579beafdf', h
    assert '0x' + kec(123456789, 'hide', 1).hex() == '0x46e9e74af4129983028ed72b39ef9559fb1653ab1db35e3b1a1852bc7cdb155d'
    assert '0x' + kec(123456789, 'hide', 2).hex() == '0xa6354c9badcc91e8b17c407e59e42da313107517f5032b68e49919b4adb70838'
    assert '0x' + kec(123456789, 'show').hex() == '0x54a9fa68919b5ac6cfd7774affdd34b43477aa1e20515d4b478677fc44f1ba3f'
    assert '0x' + kec(0xa1, 7, 'show0').hex() == '0x868a12f4f1ec342307bc39604fbc42728cfe530691c66504d9da2e74b0398605'
    assert hide_roll(123456789, 0) == 0xafdf
    for opts, pl in (((1, 2, 3, 4), 2), ((5, 5, 6), 5), ((1, 2, 3), 9), ((7,), 7), ((1, 2, 3, 4, 5, 6, 7), 3)):
        assert _count_k(opts, pl) == sum(1 for v in range(65536) if opts[v % len(opts)] == pl)
    num, den = arrow_odds(29491, (1, 2, 3, 4), 2)
    assert abs(num / den - 0.6625) < 1e-4, num / den
    print('selftest ok', num / den)


def _careers(n, mode, brain, M, P, seed0=0, shown_log=None):
    """Smoke: n careers stepping modes.resolve only. Asserts legality of top_final, shown not stunned."""
    import random
    import data as D
    for i in range(n):
        ctype = D.TYPES[i % len(D.TYPES)]
        rng = random.Random(seed0 + i)
        p = D.new_params(ctype, rng)
        nb = hive6.new_nb(); cs = brain.new_state()
        for run in range(rng.randint(3, 6)):
            grng = random.Random((seed0 + i) * 1000 + run)
            st = hive6.new_run(M); mem = {'k': 0}; pmem = {}
            if p['type'] == 'mixture' and p['per'] == 'run':
                pmem['cur'] = rng.choices(range(len(p['subs'])), p['w'])[0]
            prev_seed = None
            while st['status'] == ACTIVE:
                shown = shown_guard(st, mode, 0xa1, run, prev_seed)
                if shown is not None:
                    assert not st['stun'][shown]
                v = hive6.briefing(M, st, nb, cs, P, brain)
                lk = (v, v['confident'], v['top'], hive3.guard_plan(M, st, v, P))
                mv = D.act(p, st, lk, nb, mem, pmem, rng)
                seed = grng.getrandbits(256)
                st, nb, cs, ev = resolve(M, st, nb, cs, mv, seed, P, brain, mode, shown)
                prev_seed = seed
                for g in GUARDS:
                    assert (ev['view']['mask'] >> ev['top_final'][g]) & 1, 'illegal top_final'
                if ev['caught']:
                    mem = {'k': 0}
                else:
                    mem['k'] += 1


def _easy_identity(n, brain, M, P):
    import random
    import data as D
    cmp_keys = None
    for i in range(n):
        ctype = D.TYPES[i % len(D.TYPES)]
        rng = random.Random(10_000 + i)
        p = D.new_params(ctype, rng)
        nb = hive6.new_nb(); cs = brain.new_state()
        for run in range(rng.randint(3, 6)):
            grng = random.Random(i * 1000 + run)
            st = hive6.new_run(M); mem = {'k': 0}; pmem = {}
            if p['type'] == 'mixture' and p['per'] == 'run':
                pmem['cur'] = rng.choices(range(len(p['subs'])), p['w'])[0]
            while st['status'] == ACTIVE:
                v = hive6.briefing(M, st, nb, cs, P, brain)
                lk = (v, v['confident'], v['top'], hive3.guard_plan(M, st, v, P))
                mv = D.act(p, st, lk, nb, mem, pmem, rng)
                seed = grng.getrandbits(256)
                a = hive6.resolve(M, st, nb, cs, mv, seed, P, brain)
                b = resolve(M, st, nb, cs, mv, seed, P, brain, 'easy', None)
                assert a[0] == b[0] and a[1] == b[1] and a[2] == b[2], 'state diverged'
                common = set(a[3]) & set(b[3])
                assert common == set(a[3])
                for k in common:
                    assert a[3][k] == b[3][k], k
                st, nb, cs, ev = a
                if ev['caught']:
                    mem = {'k': 0}
                else:
                    mem['k'] += 1
    print('easy bit-identity ok', n, 'careers')


if __name__ == '__main__':
    HERE = os.path.dirname(os.path.abspath(__file__))
    sys.path.insert(0, os.path.join(HERE, 'train'))
    import maps, eval_r2, brain_p4 as BP
    _selftest()
    M, P = maps.HOUSE, hive3.DEFAULT
    # coordinate() with no fixed guard == hive2.coordinate (checked inside the identity run via easy; direct here)
    _easy_identity(300, hive6.M0, M, P)
    chips = BP.ChipsP4(eval_r2.chipset('C3', 2))
    _easy_identity(300, chips, M, P)
    for mode in ('medium', 'hard'):
        _careers(200, mode, hive6.M0, M, P)
        print(mode, 'smoke ok (M0)')
        _careers(200, mode, BP.ChipsP4(eval_r2.chipset('C3', 2)), M, P)
        print(mode, 'smoke ok (chips)')
