"""Export play-mode differential vectors (S6a): modes.resolve single steps, careers with the lazy fade clock, fade function table.

Run (from sim/):  python3 -I export_modes_vectors.py [outdir]      (needs numpy + pycryptodome, like bots_modes)
Default outdir: ../contracts/test/vectors/      Writes modes_rules.json, modes_career.json, modes_fade.json.
Deterministic (fixed rng seeds, no corpus seed 20261121); run twice -> byte-identical.

LAZY FADE (scope-step6 section 2.2).  Per player and per mode: epoch (= runs of THAT mode started, bumped at run START),
lastEpoch (= epoch value at the last write of the set, stamped by every step), stored set.  Effective set at a start or a step =
lazy_fade(stored, policy, missed = epoch - lastEpoch):  FULL min(missed,3) decays, SOFT once if missed >= 1, NONE identity.
run_career() asserts lazy == eager (bots_modes.play_career_mode fade, nbmode='mode', forget=dict) at every run start AND at every turn.
Packed record for the Solidity word (Medium/Hard NbRec): g2 = G2 counters; g1g3rec = G1 | G3<<128 | lastEpoch<<160 | epoch<<192.
"""
import hashlib, json, os, random, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import export_rules_vectors as X
import ref, hive, hive2, hive6, maps, modes
import bots_modes as BM
from hive3 import G1, G2, G3, G1B, GUARDS, PhaseMap
from modes import MODES, P_TOP
from ref import ACTIVE, ESCAPED, CAUGHT, TIMEOUT

M, P = maps.HOUSE, hive6.DEFAULT
OUTDIR = os.path.join(HERE, '..', 'contracts', 'test', 'vectors')
MODE_ID = {m: i for i, m in enumerate(MODES)}
POL_ID = {v: i for i, v in enumerate(BM.FADE_VALUES)}          # none 0, soft 1, full 2
NB_BITS = hive.NB_BITS                                         # (128, 256, 32)
PLAYER_BASE = 0xA11CE000
NONE_SHOWN = 255
NO_ROLL = 65536
E, Md, H = MODES
RULES_SEED, CAREER_SEED, FADE_SEED = 20261122, 20261123, 20261124       # dev seeds; never the corpus seed

# policies: all 27 combos; the covering subset (perm careers) = 3 rotations of (none,soft,full) [rot0 = FADE_V3] + 2 fallbacks
ALL_POLICIES = [dict(easy=a, medium=b, hard=c) for a in BM.FADE_VALUES for b in BM.FADE_VALUES for c in BM.FADE_VALUES]
_V = BM.FADE_VALUES
COVER_SUBSET = [dict(easy=_V[i % 3], medium=_V[(i + 1) % 3], hard=_V[(i + 2) % 3]) for i in range(3)] + [
    dict(BM.FADE_V3, hard='soft'),          # prereg fallback: Hard SOFT
    dict(BM.FADE_V3, medium='none')]        # prereg fallback: Medium NONE
assert COVER_SUBSET[0] == BM.FADE_V3


# ---------------------------------------------------------------- lazy fade (pure)
def lazy_fade_n(c, nbits, policy, missed):
    """Fade of ONE notebook integer of `nbits` bits (2-bit counters)."""
    assert policy in BM.FADE_VALUES and missed >= 0
    if policy == 'none':
        return c
    if policy == 'soft':
        return BM.soft_n(c, nbits) if missed >= 1 else c
    for _ in range(min(missed, 3)):
        c = hive.decay_n(c, nbits)
    return c


def lazy_fade(stored, policy, missed):
    """stored = (G1, G2, G3) notebooks -> effective notebooks.  FULL: min(missed,3) decays; SOFT: once if missed>=1; NONE."""
    return tuple(lazy_fade_n(stored[g], NB_BITS[g], policy, missed) for g in GUARDS)


class LazyBook:
    """One player's per-mode lazy state: stored set, epoch (bumped at run START), lastEpoch (stamped at every write)."""
    def __init__(self):
        self.stored = {m: (0, 0, 0) for m in MODES}
        self.epoch = {m: 0 for m in MODES}
        self.last = {m: 0 for m in MODES}

    def bump(self, m): self.epoch[m] += 1
    def missed(self, m): return self.epoch[m] - self.last[m]

    def write(self, m, nb):
        self.stored[m] = tuple(nb)
        self.last[m] = self.epoch[m]


def rec_words(nb, last, epoch):
    """(g2, g1g3rec) as stored on chain (NbRec)."""
    return nb[G2], nb[G1] | (nb[G3] << 128) | (last << 160) | (epoch << 192)


def decays(nb, k):
    for _ in range(k):
        nb = hive6.decay_all(nb)
    return nb


# ---------------------------------------------------------------- careers
def seed_of(cid, run, turn):
    """uint256(keccak256(abi.encode(uint256(cid), uint256(run), uint256(turn))))."""
    return int.from_bytes(modes.kec(cid, run, turn), 'big')


def choose(kind, rng, st):
    lg = X.legal(M, st)
    if kind == 1 and st['room'] in M.stairs and 0 in lg and rng.random() < .9:
        return 0
    return rng.choice(lg)


def run_career(spec, collect=None):
    """spec: id, modes[list of str], abandon[list of None|turn], policy{mode: fade}, kind 0|1, seed.
    Plays the career through modes.resolve (brain M0) with the eager fade of bots_modes.play_career_mode (nbmode='mode',
    forget=dict) and the lazy clock side by side; asserts equality at every run start and every turn.  Returns the career dict."""
    cid, ml, ab, pol = spec['id'], spec['modes'], spec['abandon'], spec['policy']
    assert len(ml) == len(ab)
    rng = random.Random(spec['seed'])
    player = PLAYER_BASE + cid
    NB = {k: hive6.new_nb() for k in MODES}; played = set(); book = LazyBook()
    runs = []; tags = {}
    def tag(k): tags[k] = tags.get(k, 0) + 1
    for run, rm in enumerate(ml):
        if rm in played:                                           # eager: bots_modes.py:343-349 (nbmode='mode', dict forget)
            if pol[rm] == 'soft':
                NB[rm] = BM.soft_all(NB[rm])
            elif pol[rm] == 'full':
                NB[rm] = hive6.decay_all(NB[rm])
        played.add(rm)
        last_before = book.last[rm]
        book.bump(rm)                                              # LAZY: epoch counts run STARTS (Engine.begin)
        missed = book.missed(rm)
        stored0 = book.stored[rm]
        eff = lazy_fade(stored0, pol[rm], missed)
        assert eff == NB[rm], ('lazy != eager at run start', cid, run, rm, pol[rm], missed)
        tag('runs'); tag('missed_%d' % min(missed, 6)); tag('mode_' + rm); tag('pol_%s_%s' % (rm, pol[rm]))
        if pol[rm] == 'full' and missed >= 4 and decays(stored0, 3) != decays(stored0, 2):
            tag('cap_discriminates')
        if pol[rm] == 'full' and missed >= 2 and decays(stored0, 2) != decays(stored0, 1):
            tag('full_multi_discriminates')
        if pol[rm] == 'soft' and missed >= 1 and BM.soft_all(stored0) != stored0:
            tag('soft_start_discriminates')
        if pol[rm] == 'soft' and missed >= 2 and BM.soft_all(stored0) != stored0:
            tag('soft_multi_epoch')
        if pol[rm] != 'none' and missed >= 1 and eff != stored0:
            tag('fade_changed_start')
        if run and ml[run - 1] != rm:
            tag('interleaved')
        nb = eff; start_nb = nb
        st = hive6.new_run(M); prev_seed = None; moves = []
        while st['status'] == ACTIVE:
            if ab[run] is not None and st['turn'] == ab[run]:
                st = dict(st, status=CAUGHT)                       # forfeit: notebooks untouched, nothing stamped
                tag('abandon0' if ab[run] == 0 else 'forfeit_mid')
                if ab[run] == 0 and stored0 != (0, 0, 0):
                    tag('abandon0_dense')
                break
            m_now = book.missed(rm)
            eff_t = lazy_fade(book.stored[rm], pol[rm], m_now)
            assert eff_t == nb, ('lazy != eager at turn', cid, run, st['turn'], rm, pol[rm], m_now)
            if st['turn'] >= 1:
                assert m_now == 0
                if pol[rm] == 'soft' and BM.soft_all(nb) != nb:
                    tag('soft_missed0_discriminates')
            shown = modes.shown_guard(st, rm, player, run, prev_seed)
            mv = choose(spec['kind'], rng, st)
            sd = seed_of(cid, run, st['turn'])
            if collect is not None:
                collect.append(dict(st=st, nb=nb, mode=rm, shown=shown, move=mv, seed=sd, cid=cid, run=run))
            st, nb, _cs, ev = modes.resolve(M, st, nb, None, mv, sd, P, hive6.M0, rm, shown)
            book.write(rm, nb)                                     # step: stored = learned set, lastEpoch = epoch
            moves.append(mv); prev_seed = sd
        NB[rm] = nb
        turns = len(moves)
        if turns:
            assert book.stored[rm] == nb and book.last[rm] == book.epoch[rm]
        else:
            assert nb == start_nb and book.stored[rm] == stored0 and book.last[rm] == last_before
        end_stored = book.stored[rm]
        # recorded end state: stored words.  Abandoned (0-turn) run: sim set (NB, faded) is not what is stored; asserted == start set.
        tag('status_' + {ESCAPED: 'escape', CAUGHT: 'caught', TIMEOUT: 'timeout'}[st['status']] if turns else 'status_none')
        if st['status'] == CAUGHT and turns and ab[run] is None:
            tag('caught_natural')
        runs.append([run, MODE_ID[rm], -1 if ab[run] is None else ab[run], turns, st['status'], ''.join(map(str, moves)),
                     missed, last_before, book.epoch[rm], [hex(x) for x in start_nb], [hex(x) for x in end_stored],
                     book.last[rm]])
    if spec.get('v3'):
        tag('career_v3')
    return dict(id=cid, kind=spec['kind'], player=player, policy=[POL_ID[pol[m]] for m in MODES], runs=runs, tags=tags)


RUN_FIELDS = ['run', 'mode', 'abandon_turn(-1 none)', 'turns', 'status', 'moves(digits)', 'missed', 'last_epoch_before', 'epoch',
              'start_nb[G1,G2,G3 hex] = snapshot nb at run start (after lazy fade)',
              'end_stored[G1,G2,G3 hex] = stored set after the run (0-turn run: equals the UNFADED stored set)', 'last_epoch_after']


def gap_runs(m):
    """m, then k-1 zero-turn abandoned runs of m, one run of another mode, m again: missed at that m run = k, k = 2..5."""
    o = [x for x in MODES if x != m]
    seq = [(m, None)]
    for k in (2, 3, 4, 5):
        seq += [(m, 0)] * (k - 1) + [(o[k % 2], None), (m, None)]
    return seq


def career_specs():
    specs = []
    def add(runs, pols, kind_seed, tagv3=True):
        for pol in pols:
            cid = len(specs)
            specs.append(dict(id=cid, modes=[r[0] for r in runs], abandon=[r[1] for r in runs], policy=pol,
                              kind=(cid + kind_seed) % 2, seed=CAREER_SEED * 1000 + cid, v3=(pol == BM.FADE_V3)))
    L = lambda s: [(dict(E=E, M=Md, H=H)[c], None) for c in s]
    add(L('EMHEMH'), ALL_POLICIES, 0)
    add(L('HHMMEE'), ALL_POLICIES, 1)
    add(L('MEEEHMHHHH'), ALL_POLICIES, 0)
    for m in MODES:
        add(gap_runs(m), ALL_POLICIES, 1)
    mixed = [(Md, None), (Md, 5), (E, None), (H, 0), (Md, None), (H, None), (H, 7), (E, 0), (Md, 0), (Md, None), (H, None)]
    add(mixed, ALL_POLICIES, 0)
    import itertools
    for perm in itertools.permutations(MODES):
        add([(m, None) for m in perm for _ in range(4)], COVER_SUBSET, 1)
    return specs


CAREER_COVER = dict(
    runs=1500, interleaved=300, missed_1=300, missed_2=100, missed_3=100, missed_4=50, missed_5=50, cap_discriminates=15,
    full_multi_discriminates=30, soft_start_discriminates=30, soft_multi_epoch=15, soft_missed0_discriminates=30,
    fade_changed_start=100, abandon0=100, abandon0_dense=50, forfeit_mid=20, status_escape=20, status_caught=100,
    status_timeout=5, career_v3=7, caught_natural=100,
    **{'mode_' + m: 300 for m in MODES}, **{'pol_%s_%s' % (m, v): 30 for m in MODES for v in BM.FADE_VALUES})


def build_careers():
    careers = [run_career(s) for s in career_specs()]
    cnt = {}
    for c in careers:
        for k, v in c['tags'].items():
            cnt[k] = cnt.get(k, 0) + v
    for k, v in CAREER_COVER.items():
        assert cnt.get(k, 0) >= v, f'career coverage: {k} = {cnt.get(k, 0)} < {v}'
    # policy matrix: all 27 combos appear in full-matrix careers; the covering subset has every value per mode and FADE_V3
    seen = {tuple(c['policy']) for c in careers}
    assert len(seen) == 27
    for i, m in enumerate(MODES):
        assert {tuple(p[x] for x in MODES)[i] for p in COVER_SUBSET} == set(BM.FADE_VALUES)
    return careers, cnt


# ---------------------------------------------------------------- fade function table
def build_fade():
    rng = random.Random(FADE_SEED)
    def pat(f): return tuple(sum(f(i) << (2 * i) for i in range(n // 2)) for n in NB_BITS)
    pats = [pat(lambda i: 3), pat(lambda i: 2), pat(lambda i: 1), pat(lambda i: 0), pat(lambda i: i % 4), pat(lambda i: 3 - i % 4)]
    pats += [tuple(rng.getrandbits(n) for n in NB_BITS) for _ in range(6)]
    rows = []
    for nb in pats:
        for pol in BM.FADE_VALUES:
            for missed in range(7):
                rows.append([[hex(x) for x in nb], POL_ID[pol], missed, [hex(x) for x in lazy_fade(nb, pol, missed)]])
    return rows


# ---------------------------------------------------------------- rules rows
class OverrideBrain:
    """Chip-output override: cs = 3 chip bytes (top | second<<2 | conf<<4); confident = conf >= thr and not stun (brain_m3l.decide)."""
    @staticmethod
    def new_state(): return None

    @staticmethod
    def view(M, st, nb, cs, base, P):
        top, sec, conf, cf = (list(base[k]) for k in ('top', 'second', 'conf', 'confident'))
        for g in GUARDS:
            o = cs[g]
            top[g], sec[g], conf[g] = o & 3, (o >> 2) & 3, (o >> 4) & 3
            cf[g] = conf[g] >= base['thr'] and not st['stun'][g]
        v = dict(base)
        v['top'], v['second'], v['conf'], v['confident'] = tuple(top), tuple(sec), tuple(conf), tuple(cf)
        return v

    @staticmethod
    def learn(M, st_before, cs, move): return cs


def final_coord(st, ev, mode, shown):
    pm = PhaseMap(M, st['opening'], P)
    view = ev['view']
    if mode == 'easy':
        return hive2.coordinate(pm, st, view)
    rv = dict(view, top=ev['top_final'], T=ev['T_final'])
    if mode == 'hard' or shown is None:
        return hive2.coordinate(pm, st, rv)
    e = next(x for x in ev['p1'] if x[0] == shown)
    return modes.coordinate(pm, st, ev['T_final'], view['confident'], fixed={shown: e[1]})


def resolve_row(st, nb, mode, shown, move, seed, chip=None):
    brain = OverrideBrain if chip else hive6.M0
    cs = tuple(chip) if chip else None
    a, nb1, _cs, ev = modes.resolve(M, st, nb, cs, move, seed, P, brain, mode, shown)
    if mode == 'easy':                                              # Easy == hive6.resolve (identity)
        a2, nb2, _c2, ev2 = hive6.resolve(M, st, nb, cs, move, seed, P, brain, 'hive3')
        assert a == a2 and nb1 == nb2 and X.enc_events(ev) == X.enc_events(ev2), 'easy identity'
    return a, nb1, ev


def tag_rule_row(st, nb, a, nb1, ev, mode, shown, move, chip):
    t = set(X.tags_of(M, 0, st, a, ev, move, nb, nb1))
    t.add('mode_' + mode)
    if mode == 'medium':
        t.add('shown_none' if shown is None else 'shown_g%d' % (shown + 1))
    v = ev['view']
    hc = [g for g in sorted(BM.hidden_guards(mode, shown)) if v['confident'][g]]
    if hc:
        t.add('hidden_conf')
    for g in hc:
        r = ev['rolls'][g]; c = v['conf'][g]
        t.add('roll_second' if r >= P_TOP[c] else 'roll_top'); t.add('hconf%d' % c)
        if r == P_TOP[c] - 1: t.add('edge_keep')
        if r == P_TOP[c]: t.add('edge_flip')
    if mode != 'easy' and ev['top_final'] != v['top']:
        t.add('final_differs')
    if v['lockdown']:
        t.add('lockdown_hard' if mode == 'hard' else 'lockdown_easy' if mode == 'easy' else
              ('lockdown_g1shown' if shown == G1 else 'lockdown_g1hidden'))
    if st['alert'] >= 2: t.add('alert2')
    if st['opening']: t.add('opening')
    if a['status'] == CAUGHT: t.add('catch_ends_run')
    if chip: t.add('chip_override')
    if st['turn'] > 0: t.add('turn_gt0')
    if mode != 'easy':
        caught = ev['caught']
        near_pre = (not caught) and v['confident'][G1] and move == v['top'][G1] and G1 in ev['pos']
        if near_pre != ev['near']: t.add('near_flip')
        stun_pre = tuple(bool(P['stun'] and v['confident'][g] and g in ev['pos'] and not ev['pos'][g][1] and ev['pos'][g][0] == v['T'][g]
                              and not caught and ev['dest'] != v['T'][g]) for g in GUARDS)
        if stun_pre != ev['stunned']: t.add('stun_flip')
        if ev['near']: t.add('near_final')
        if any(ev['stunned']): t.add('stun_final')
        coord = final_coord(st, ev, mode, shown)
        assert [(g, n) for g, n, _, _ in coord] == [(g, r) for g, r, _, _ in ev['plan'] if g != G1B], 'coord != plan'
        for g, nxt, tgt, src in coord:
            if mode == 'medium' and shown is not None and src == shown and g != shown: t.add('borrow_shown')
            if tgt is not None and tgt != st['pos'][g] and nxt == st['pos'][g]: t.add('stay_blocked')
    return t


def enc_row(rid, source, st, nb, a, nb1, ev, mode, shown, move, seed, chip, tags):
    p1 = {g: n for g, n, _, _ in ev['p1']}
    return dict(id=rid, source=source, mode=MODE_ID[mode], shown=NONE_SHOWN if shown is None else shown, move=move,
                seed=X.enc_seed(seed), chip_out=list(chip) if chip else [], state_before=X.enc_state(st), nb=X.enc_nb(nb),
                state_after=X.enc_state(a), nb_after=X.enc_nb(nb1), events=X.enc_events(ev),
                p1_room=[p1.get(g, 255) for g in GUARDS], rolls=[ev['rolls'].get(g, NO_ROLL) for g in GUARDS],
                top_final=list(ev['top_final']), T_final=list(ev['T_final']), tags=sorted(tags))


WANT = ['shown_g1', 'shown_g2', 'shown_g3', 'shown_none', 'hconf1', 'hconf2', 'hconf3', 'roll_second', 'roll_top', 'edge_keep',
        'edge_flip', 'borrow_shown', 'stay_blocked', 'lockdown_g1shown', 'lockdown_g1hidden', 'lockdown_hard', 'lockdown_easy',
        'alert2', 'stun', 'stun_final', 'near_final', 'near_flip', 'stun_flip', 'catch_ends_run', 'escape', 'timeout_24', 'opening',
        'chip_override', 'final_differs', 'three_catches', 'gate_open', 'gate_exit', 'chute', 'swap_catch', 'end_catch',
        'catch_to_cell_g2_home']
CAP = 12
RULES_COVER = dict(mode_easy=40, mode_medium=100, mode_hard=60, shown_g1=10, shown_g2=10, shown_g3=10, shown_none=10, hconf1=10, hconf2=10,
                   hconf3=10, roll_second=20, roll_top=20, edge_keep=6, edge_flip=6, borrow_shown=3, stay_blocked=2, lockdown_g1shown=3,
                   lockdown_g1hidden=3, lockdown_hard=3, alert2=10, stun=10, stun_final=10, near_final=5, near_flip=3,
                   stun_flip=3, catch_ends_run=3, escape=3, timeout_24=1, opening=5, chip_override=30, final_differs=15,
                   hidden_conf=50, gate_open=3, gate_exit=3, end_catch=10)


def build_rules():
    rng = random.Random(RULES_SEED)
    pool = []
    for i in range(70):
        ml = [rng.choice(MODES) for _ in range(rng.randint(4, 7))]
        spec = dict(id=1000 + i, modes=ml, abandon=[None] * len(ml), policy=rng.choice(ALL_POLICIES), kind=i % 2,
                    seed=RULES_SEED * 1000 + i)
        run_career(spec, collect=pool)
    rows = []; cnt = {}
    def offer(source, st, nb, mode, shown, move, seed, chip=None, force=False):
        a, nb1, ev = resolve_row(st, nb, mode, shown, move, seed, chip)
        t = tag_rule_row(st, nb, a, nb1, ev, mode, shown, move, chip)
        want = [k for k in WANT if k in t and cnt.get(k, 0) < CAP]
        base = cnt.get('mode_' + mode + '_' + source, 0) < 25 and (source == 'career')
        if not (force or want or base):
            return None
        rows.append(enc_row(len(rows), source, st, nb, a, nb1, ev, mode, shown, move, seed, chip, t))
        for k in t | {'mode_' + mode + '_' + source}:
            cnt[k] = cnt.get(k, 0) + 1
        return ev
    for pt in pool:                                                   # natural career decisions
        offer('career', pt['st'], pt['nb'], pt['mode'], pt['shown'], pt['move'], pt['seed'])
    # constructed states (X.mutate) x random mode / shown / move / seed
    for _ in range(900):
        pt = rng.choice(pool)
        st = X.mutate(M, pt['st'], rng)
        mode = rng.choice(MODES)
        if rng.random() < .15:
            st['stun'] = (True, True, True)
        if rng.random() < .15:
            st['alert'] = 3; st['lock'] = P['lock_turns']
        shown = modes.shown_guard(st, mode, PLAYER_BASE + rng.randrange(99), rng.randrange(99), rng.getrandbits(256))
        mv = rng.choice(X.legal(M, st))
        chip = None
        if rng.random() < .25:
            lg = X.legal(M, st); chip = []
            for g in GUARDS:
                tp = rng.choice(lg); sc = rng.choice([x for x in lg if x != tp] or lg)
                chip.append(tp | (sc << 2) | (rng.randrange(4) << 4))
        offer('constructed', st, pt['nb'], mode, shown, mv, rng.getrandbits(256), chip,
              force=bool(chip) and cnt.get('chip_override', 0) < 40)
    # seed search: both sides of the P_TOP edge for a hidden confident guard (r == P_TOP-1 keeps top, r == P_TOP follows second)
    have = set()
    for pt in rng.sample(pool, len(pool)):
        if pt['mode'] == 'easy':
            continue
        v = hive6.briefing(M, pt['st'], pt['nb'], None, P, hive6.M0)
        hid = BM.hidden_guards(pt['mode'], pt['shown'])
        for g in sorted(hid):
            if not v['confident'][g]:
                continue
            c = v['conf'][g]
            for side, delta in (('keep', -1), ('flip', 0)):
                key = (pt['mode'], c, side)
                if key in have:
                    continue
                target = P_TOP[c] + delta
                sd = next(s for s in (rng.getrandbits(256) for _ in range(10 ** 6)) if modes.hide_roll(s, g) == target)
                if offer('edge', pt['st'], pt['nb'], pt['mode'], pt['shown'], pt['move'], sd, force=True) is not None:
                    have.add(key)
    bad = {k: (cnt.get(k, 0), v) for k, v in RULES_COVER.items() if cnt.get(k, 0) < v}
    assert not bad, f'rules coverage below floor (have, floor): {bad}   all: {sorted(cnt.items())}'
    return rows, cnt


ENCODING = """modes vectors (S6a).  Conventions of export_rules3: seed = bytes32 hex; state = 21 ints (state_fields); events = 55 ints (event_fields,
the FINAL plan and placements; for Medium/Hard top/second/conf/confident/T are the PRE-ROLL view, as in modes.resolve ev['view']).
Mode ints: 0 easy, 1 medium, 2 hard.  Fade policy ints: 0 none, 1 soft, 2 full (policy lists are [easy, medium, hard]).
Notebooks: 3 hex strings [G1 (128 bit), G2 (256 bit), G3 (32 bit)], 2-bit counters, counter(ctx,m) at bit 2*(4*ctx+m).
FADE (modes_fade.json): rows [stored[3], policy, missed, out[3]], out = lazy_fade(stored, policy, missed): FULL min(missed,3) decays (each counter
max(0,c-1)), SOFT 3->2 once if missed>=1, NONE identity.  Chain: Engine.begin bumps epoch[player][mode]; step uses fade(stored, epoch-lastEpoch)
and writes stored = learned set, lastEpoch = epoch.  NbRec words: g2 = G2, g1g3rec = G1 | G3<<128 | lastEpoch<<160 | epoch<<192.
RULES (modes_rules.json) rows: id, source (career|constructed|edge), mode, shown (0..2, 255 = none: medium with every guard stunned or non-medium),
move, seed, chip_out ([] = brain M0; else 3 chip bytes top|second<<2|conf<<4 per guard, confident = conf >= thr and not stunned),
state_before, nb (EFFECTIVE set, post-fade), state_after, nb_after, events, p1_room[3] (pass-1 planned room per guard, 255 = stunned/absent),
rolls[3] (hide_roll uint16 per hidden confident guard, 65536 = no roll; follows second iff roll >= P_TOP[conf], P_TOP = {3:58982, 2:49152, 1:32768, 0:32768}),
top_final[3], T_final[3], tags.  Easy rows equal hive6.resolve (asserted at export).
CAREER (modes_career.json): careers [{id, kind (0 random, 1 press-A-on-stairs), player, policy[3], runs[], tags}], runs are arrays (run_fields).
Brain M0 (house edition).  Per turn t of run r: seed = uint256(keccak256(abi.encode(uint256(careerId), uint256(r), uint256(t)))), move = moves[t],
shown = modes.shown_guard with player = player, run_id = r, prev_seed = this run's previous turn seed (shown0 hash at turn 0).
A run with abandon_turn = k forfeits when its turn counter reaches k (k = 0: zero turns, nothing written, nothing stamped; epoch still bumped).
start_nb = effective set at begin (lazy fade); end_stored = stored words after the run; missed = epoch - last_epoch_before.
Stored set of a mode before its first write is zeros.  Easy with policy != none needs an epoch slot (see report open issues)."""


def dump(path, obj):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, 'w') as f:
        json.dump(obj, f, sort_keys=True, separators=(',', ':'))


def export(outdir):
    rrows, rcnt = build_rules()
    careers, ccnt = build_careers()
    fade = build_fade()
    top = dict(encoding=ENCODING, state_fields=X.STATE_FIELDS, event_fields=X.EV_FIELDS)
    dump(os.path.join(outdir, 'modes_rules.json'), dict(top, vectors=rrows, cover=rcnt))
    dump(os.path.join(outdir, 'modes_career.json'), dict(top, run_fields=RUN_FIELDS, careers=careers, cover=ccnt))
    dump(os.path.join(outdir, 'modes_fade.json'), dict(encoding=ENCODING, vectors=fade))
    return rrows, rcnt, careers, ccnt, fade


if __name__ == '__main__':
    outdir = sys.argv[1] if len(sys.argv) > 1 else OUTDIR
    rrows, rcnt, careers, ccnt, fade = export(outdir)
    print('rules rows', len(rrows), json.dumps(rcnt, sort_keys=True))
    print('career count', len(careers), json.dumps(ccnt, sort_keys=True))
    print('fade rows', len(fade))
    for n in ('modes_rules.json', 'modes_career.json', 'modes_fade.json'):
        p = os.path.join(outdir, n)
        print(n, os.path.getsize(p), 'bytes sha256', hashlib.sha256(open(p, 'rb').read()).hexdigest())
