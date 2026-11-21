"""Export P4 (219-input joint layout) differential vectors for the on-chain encoder.

Run:  python3 -I export_p4_vectors.py [outdir]      (stdlib only; deterministic)
Default outdir: ../contracts/test/vectors/
Writes: p4_full.json  (FULL = C2_G1_s2, C3_G2_s2, C2_G3_s2 in slots G1,G2,G3)
        p4_joint.json (JOINT = C0_J_s3 in all 3 slots)
        chip_C2_G1_s2.json chip_C3_G2_s2.json chip_C2_G3_s2.json chip_C0_J_s3.json (verbatim copies of
        train/results_r2/*, same format as chip_M3-L_guard.json) + p4_chips.json (keccak256 of each netlist).

numpy is not installed under -I, so a dummy 'numpy' module is registered before importing the sim
(brain_p4 -> data_p4/data import it at module level; none of the code paths used here call it).

Record (one per sampled decision x one guard g; g rotates 0,1,2 over the sampled decisions):
  id, g, source ('career'|'constructed'), cid, tags[], state_before (enc_state 21 ints), notebooks[3] (hive6 nb, hex),
  last6 (list, oldest first, the EFFECTIVE one: [] when turn==0 as ChipsP4._l6), last6_len, last6_packed
  (uint16, move i at bits 2i, oldest in the low bits), cs_last6_raw (what cs[1] held before the turn-0 reset),
  pnb_before[3] (hex of the 3 personal-notebook sim ints; the AFTER ints are not stored: they equal pnb_before with
  the 3 words replaced, to keep the files small), ctx[3] (sim context of nb0/nb1/nb2), slot_word[3] (on-chain word
  index: nb0 -> ctx>>5 (0..127), nb1 -> 128+(ctx>>5) (128..131), nb2 -> 132+(ctx>>5) (132)),
  words_before[3], words_after[3] (256-bit words, hex; counter(ctx,m) = (word >> (8*(ctx&31)+2*m)) & 3),
  mask (base mask used), mask_override (true: counterfactual base mask with the Hide bit forced on; on HOUSE the
  _dest old-rule branch is dead for real states, see notes), m0 (top/second/conf/confident/T of the M0 base view),
  bits (219 chars), bits_packed ('0x'+28 bytes little endian, bit i = input i), out (chip byte), move, state_after.
"""
import os, sys, json, random, hashlib, types, shutil

HERE = os.path.dirname(os.path.abspath(__file__))
sys.modules.setdefault('numpy', types.ModuleType('numpy'))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import export_rules_vectors as X
import ref, hive3, hive6, maps
import brain_m3l as B
import brain_p4 as BP
import data_r2 as D2
from ref import ACTIVE, H

M, P = maps.HOUSE, hive3.DEFAULT
RESDIR = os.path.join(HERE, 'train', 'results_r2')
OUTDIR = os.path.join(HERE, '..', 'contracts', 'test', 'vectors')
MANIFEST = os.path.join(D2.OUTDIR, 'manifest.json')      # train ids only; test/long manifests never read
FULL = ('chip_C2_G1_s2', 'chip_C3_G2_s2', 'chip_C2_G3_s2')
JOINT = ('chip_C0_J_s3',) * 3
NIN = 219
NCAREERS = 60           # train careers, stride-sampled over the sorted ids
BASE_P = 0.03          # baseline sampling prob per decision
CAP = 14                 # decisions kept per rare tag
MASK256 = (1 << 256) - 1
TAGS_REQUIRED = ['turn0', 'len0', 'len1', 'len2', 'len3', 'len4', 'len5', 'len6', 'room6', 'room7',
                 'oldrule_room6', 'oldrule_room7', 'g0', 'g1', 'g2', 'w127', 'w128', 'ctr3', 'ctr0',
                 'ctr3_all', 'open0', 'open1', 'catch_keep']


# ---------------------------------------------------------------- helpers
def pack(bits):
    return '0x' + sum(b << i for i, b in enumerate(bits)).to_bytes(28, 'little').hex()


def unpack(h):
    raw = bytes.fromhex(h[2:]); assert len(raw) == 28
    return [(raw[i // 8] >> (i % 8)) & 1 for i in range(NIN)]


def pack6(l6):
    return sum(m << (2 * i) for i, m in enumerate(l6))


def slots(ctx):
    assert ctx[0] < 4096 and ctx[1] < 128 and ctx[2] < 32
    return [ctx[0] >> 5, 128 + (ctx[1] >> 5), 132 + (ctx[2] >> 5)]


def word_of(pnb, k, ctx):
    return (pnb[k] >> (256 * (ctx[k] >> 5))) & MASK256


def w32(x): return '0x%064x' % x


def keccak256(data):
    rc = [0x1, 0x8082, 0x800000000000808a, 0x8000000080008000, 0x808b, 0x80000001, 0x8000000080008081,
          0x8000000000008009, 0x8a, 0x88, 0x80008009, 0x8000000a, 0x8000808b, 0x800000000000008b,
          0x8000000000008089, 0x8000000000008003, 0x8000000000008002, 0x8000000000000080, 0x800a,
          0x800000008000000a, 0x8000000080008081, 0x8000000000008080, 0x80000001, 0x8000000080008008]
    rot = [[0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61], [28, 55, 25, 21, 56], [27, 20, 39, 8, 14]]
    m64 = (1 << 64) - 1
    rl = lambda x, n: ((x << n) | (x >> (64 - n))) & m64 if n else x

    def f(a):
        for r in range(24):
            c = [a[x][0] ^ a[x][1] ^ a[x][2] ^ a[x][3] ^ a[x][4] for x in range(5)]
            d = [c[(x - 1) % 5] ^ rl(c[(x + 1) % 5], 1) for x in range(5)]
            a = [[a[x][y] ^ d[x] for y in range(5)] for x in range(5)]
            b = [[0] * 5 for _ in range(5)]
            for x in range(5):
                for y in range(5):
                    b[y][(2 * x + 3 * y) % 5] = rl(a[x][y], rot[x][y])
            a = [[b[x][y] ^ (~b[(x + 1) % 5][y] & m64 & b[(x + 2) % 5][y]) for y in range(5)] for x in range(5)]
            a[0][0] ^= rc[r]
        return a
    rate = 136
    data = bytearray(data) + b'\x01'
    while len(data) % rate: data.append(0)
    data[-1] |= 0x80
    a = [[0] * 5 for _ in range(5)]
    for off in range(0, len(data), rate):
        for i in range(rate // 8):
            a[i % 5][i // 5] ^= int.from_bytes(data[off + 8 * i:off + 8 * i + 8], 'little')
        a = f(a)
    return b''.join(a[i % 5][i // 5].to_bytes(8, 'little') for i in range(4))[:32].hex()


# ---------------------------------------------------------------- one record
def make_record(brain, chips, st, nb, cs, move, g, source, cid, mask_override=None):
    """st/nb/cs: before state. Uses ChipsP4 itself for bits/out/learn; asserts the packing round-trips."""
    v = hive6.briefing(M, st, nb, cs, P, brain)
    base = hive3.briefing(M, st, nb, P)
    bits = brain.last_bits[g]; out = brain.last_out[g]
    assert bits == brain.live_bits(M, st, nb, cs, base, P, g), 'cached bits != live_bits'
    if mask_override is not None:        # counterfactual base mask (dead _dest branch); bits/out recomputed by ChipsP4 code
        assert mask_override != base['mask']
        base = dict(base); base['mask'] = mask_override
        bits = brain.live_bits(M, st, nb, cs, base, P, g); out = B.eval_chip(chips[g], bits)
    assert len(bits) == NIN and all(b in (0, 1) for b in bits)
    bp = pack(bits)
    assert unpack(bp) == bits, 'bits_packed does not re-decode to live_bits'
    assert B.eval_chip(chips[g], bits) == out and 0 <= out < 64
    l6 = list(brain._l6(st, cs)); l6_raw = list(cs[1])
    ctx = brain._pctx(st['room'], st['hist'], l6)
    cs1 = brain.learn(M, st, cs, move)
    pnb0, pnb1 = cs[0], cs1[0]
    sl = slots(ctx)
    wb = [word_of(pnb0, k, ctx) for k in range(3)]
    wa = [word_of(pnb1, k, ctx) for k in range(3)]
    for k in range(3):                                   # word-level learn == sim learn; untouched words equal
        assert ref.learn(wb[k], ctx[k] & 31, move) == wa[k], 'word learn != sim learn'
        rest0 = pnb0[k] & ~(MASK256 << (256 * (ctx[k] >> 5))); rest1 = pnb1[k] & ~(MASK256 << (256 * (ctx[k] >> 5)))
        assert rest0 == rest1, 'learn touched another word'
    assert cs1[1] == (tuple(l6) + (move,))[-6:]
    # tags
    ctrs = [[ref.ctr(pnb0[k], ctx[k], m) for m in range(4)] for k in range(3)]
    tags = ['g%d' % g, 'len%d' % len(l6), 'room%d' % st['room'], 'open%d' % st['opening']]
    if st['turn'] == 0: tags.append('turn0')
    if st['catches'] >= 1 and len(l6) > 0: tags.append('catch_keep')
    mask = base['mask']
    for m in range(4):
        if hive3.dest3(M, st['room'], m, st['opening'], P) is None and (mask >> m) & 1:
            tags.append('oldrule_room%d' % st['room']); break
    for w in sl:
        if w in (127, 128, 131, 132): tags.append('w%d' % w)
    if any(ctr[move] == 3 for ctr in ctrs): tags.append('ctr3')
    if all(ctr[move] == 3 for ctr in ctrs): tags.append('ctr3_all')
    if any(ctr[m] == 0 for ctr in ctrs for m in range(4) if m != move): tags.append('ctr0')
    if any(ctr[move] == 0 for ctr in ctrs): tags.append('ctr0_played')
    if any(ctr[m] == 3 and m != move for ctr in ctrs for m in range(4)): tags.append('ctr3_other')
    tags = sorted(set(tags))
    rec = dict(g=g, source=source, cid=cid, tags=tags, mask=base['mask'], mask_override=mask_override is not None,
               m0=dict(top=list(base['top']), second=list(base['second']), conf=list(base['conf']),
                       confident=[int(x) for x in base['confident']], T=list(base['T'])), state_before=X.enc_state(st), notebooks=X.enc_nb(nb),
               last6=l6, last6_len=len(l6), last6_packed=pack6(l6), cs_last6_raw=l6_raw,
               pnb_before=[hex(x) for x in pnb0], ctx=list(ctx), slot_word=sl,
               words_before=[w32(x) for x in wb], words_after=[w32(x) for x in wa],
               bits=''.join(map(str, bits)), bits_packed=bp, out=out, move=move)
    return rec, tags


# ---------------------------------------------------------------- play
def career_list():
    ids = json.load(open(MANIFEST))['splits']['train']['career_ids']
    ids = sorted(ids)
    step = len(ids) // NCAREERS
    return ids[::step][:NCAREERS]


def sampler_state():
    return dict(counts={}, rr=0)


def play(brain, chips, cids, rng, ss, recs, pool):
    for cid in cids:
        ctype = cid.rsplit('#', 1)[0]
        seed = D2.career_seed(cid)
        crng = random.Random(seed)
        p = D2.new_params(ctype, crng)
        nb = hive6.new_nb(); cs = brain.new_state()
        nruns = crng.randint(3, 6)
        for run in range(nruns):
            grng = random.Random(seed * 1000 + run)
            st = hive6.new_run(M); mem = {'k': 0}; pmem = {}
            if p['type'] == 'mixture' and p['per'] == 'run':
                pmem['cur'] = crng.choices(range(len(p['subs'])), p['w'])[0]
            while st['status'] == ACTIVE:
                v = hive6.briefing(M, st, nb, cs, P, brain)
                lk = (v, v['confident'], v['top'], hive3.guard_plan(M, st, v, P))
                mv = D2.act(p, st, lk, nb, mem, pmem, crng)
                g = ss['rr'] % 3
                # decide whether to keep: compute tags cheaply by building the record (cheap enough)
                rec, tags = make_record(brain, chips, st, nb, cs, mv, g, 'career', cid)
                rare = [t for t in tags if not t.startswith('room') and ss['counts'].get(t, 0) < CAP]
                if rare or rng.random() < BASE_P:
                    ss['rr'] += 1
                    for t in tags: ss['counts'][t] = ss['counts'].get(t, 0) + 1
                    recs.append(rec)
                if len(pool) < 400 and rng.random() < 0.05:
                    pool.append((dict(st), nb, cs))
                st, nb, cs, ev = hive6.resolve(M, st, nb, cs, mv, grng.getrandbits(256), P, brain)
                if ev['caught']:
                    mem = {'k': 0}
                else:
                    mem['k'] += 1


def legal_moves(st): return X.legal(M, st)


def construct(brain, chips, rng, ss, recs, pool):
    """Explicit states for tags natural play missed. Each: a pooled career context (nb, personal notebooks) with the
    state overridden (room/opening/turn/catches/last6 and pre-trained counters), then a legal move."""
    def mk(need):
        for _ in range(400):
            st, nb, cs = rng.choice(pool)
            st = X.mutate(M, st, rng)
            pnb = cs[0]
            room = need.get('room')
            if room is None: room = st['room']
            st['room'] = room
            st['opening'] = need.get('opening', int(room in M.stairs and rng.random() < .5)) if room in M.stairs else 0
            k = need.get('len', rng.randrange(7))
            l6 = tuple(need.get('l6', tuple(rng.randrange(4) for _ in range(k))))
            k = len(l6)
            st['turn'] = max(k, 1) + rng.randrange(8) if k else (0 if need.get('turn0') else rng.randrange(1, 8))
            if need.get('turn0'): st['turn'] = 0
            st['last4'] = l6[-4:] if st['turn'] > 0 else ()
            if need.get('catches') is not None: st['catches'] = need['catches']
            if need.get('g') is not None: ss['rr'] = need['g']
            lg = legal_moves(st)
            if not lg: continue
            mv = rng.choice(lg)
            if need.get('sat'):                              # saturate counters of the played move (and floor others)
                l6u = l6 if st['turn'] > 0 else ()
                ctx = brain._pctx(st['room'], st['hist'], l6u)
                pn = list(pnb)
                for _ in range(need['sat']):
                    pn = [ref.learn(pn[j], ctx[j], mv) for j in range(3)]
                pnb = tuple(pn)
            cs2 = (pnb, l6)
            return st, nb, cs2, mv
        raise RuntimeError('cannot construct %r' % need)

    needs = []
    for r in (6, 7):
        for o in (0, 1):
            needs.append(dict(room=r, opening=o, len=rng.randrange(1, 7)))
    for k in range(7):
        needs.append(dict(len=k))
    needs += [dict(turn0=True, len=0), dict(turn0=True, len=3)]        # turn 0 with stale cs[1] (reset must apply)
    needs += [dict(sat=3, len=l) for l in (0, 2, 6)] + [dict(sat=4, len=6)]
    needs += [dict(len=6, l6=(3,) * 6), dict(len=6, l6=(0,) * 6), dict(len=0), dict(len=1, l6=(3,)),
              dict(len=3, l6=(3, 3, 3)), dict(len=6, l6=(2, 3, 3, 3, 3, 3)), dict(len=6, l6=(1, 0, 0, 0, 0, 0))]
    needs += [dict(catches=c, len=l) for c in (1, 2) for l in (1, 4, 6)]
    needs += [dict(g=g, room=r, opening=1, len=4) for g in range(3) for r in (6, 7)]
    needs += [dict(g=g, sat=3, len=5) for g in range(3)]
    needs += [dict(room=r, opening=o, len=l, maskhide=True) for r in (6, 7) for o in (0, 1) for l in (0, 3, 6)]
    needs += [dict(g=g, room=r, opening=1, len=2, maskhide=True) for g in range(3) for r in (6, 7)]
    for need in needs:
        st, nb, cs, mv = mk(need)
        g = need.get('g', ss['rr'] % 3)
        # the constructed turn-0 case: cs[1] non-empty but _l6 must return ()
        mo = None
        if need.get('maskhide'):
            mo = hive3.briefing(M, st, nb, P)['mask'] | 8
        rec, tags = make_record(brain, chips, st, nb, cs, mv, g, 'constructed_mask' if mo is not None else 'constructed', None, mo)
        ss['rr'] += 1
        for t in tags: ss['counts'][t] = ss['counts'].get(t, 0) + 1
        recs.append(rec)


def build(names, label):
    chips = [B.load_chip(os.path.join(RESDIR, n + '.json')) for n in names]
    brain = BP.ChipsP4(chips)
    assert all(c['n_in'] == NIN for c in chips) and brain.joint == [True] * 3
    rng = random.Random(20261121 + len(label)); ss = sampler_state(); recs = []; pool = []
    play(brain, chips, career_list(), rng, ss, recs, pool)
    ncareer = len(recs)
    construct(brain, chips, rng, ss, recs, pool)
    for i, r in enumerate(recs): r['id'] = i
    return recs, ncareer


def summary(recs):
    c = {}
    for r in recs:
        for t in r['tags']: c[t] = c.get(t, 0) + 1
    c['n'] = len(recs)
    c['nonempty_last6_at_turn0_reset'] = sum(1 for r in recs if r['state_before'][2] == 0 and r['cs_last6_raw'])
    return dict(sorted(c.items()))


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else OUTDIR
    os.makedirs(out, exist_ok=True)
    assert keccak256(b'') == 'c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470'
    assert keccak256(b'abc') == '4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45'
    chipfiles = {}
    for n in sorted(set(FULL + JOINT)):                  # netlist files: verbatim copies, same format as chip_M3-L_guard.json
        src = os.path.join(RESDIR, n + '.json'); dst = os.path.join(out, n + '.json')
        shutil.copyfile(src, dst)
        j = json.load(open(src)); raw = bytes.fromhex(j['netlist'][2:])
        assert len(raw) == 7 * j['gates'] and j['nIn'] == NIN and j['nOut'] == 6
        chipfiles[n] = dict(file=n + '.json', nIn=j['nIn'], gates=j['gates'], conf_t=j['conf_t'],
                            netlist_bytes=len(raw), netlist_keccak256='0x' + keccak256(raw),
                            sha256=hashlib.sha256(open(src, 'rb').read()).hexdigest())
    json.dump(dict(chips=chipfiles, FULL=list(FULL), JOINT=list(JOINT)), open(os.path.join(out, 'p4_chips.json'), 'w'), indent=1)
    sums = {}
    for label, names in (('full', FULL), ('joint', JOINT)):
        recs, nc = build(names, label)
        s = summary(recs); sums[label] = s
        # coverage assertions
        for t in ('turn0', 'len0', 'len1', 'len2', 'len3', 'len4', 'len5', 'len6', 'room6', 'room7', 'oldrule_room6',
                  'oldrule_room7', 'g0', 'g1', 'g2', 'w127', 'w128', 'w131', 'w132', 'ctr3', 'ctr0', 'ctr3_all', 'open0',
                  'open1', 'catch_keep', 'ctr0_played'):
            assert s.get(t, 0) >= 3, f'{label}: tag {t} count {s.get(t, 0)} < 3'
        assert s['nonempty_last6_at_turn0_reset'] >= 1
        top = dict(encoding=__doc__, label=label, chips=list(names), n_in=NIN, n_career_records=nc,
                   n_constructed_records=len(recs) - nc, conf_t=[list(c) for c in (B.load_chip(os.path.join(RESDIR, n + '.json'))['conf_t'] for n in names)],
                   state_fields=X.STATE_FIELDS, moves={'A': 0, 'R': 1, 'S': 2, 'H': 3},
                   notes='ChipsP4 cs=(pnb[3], last6); last6 used only when turn>0; ctx0 = last 6 moves oldest-high (H-padded), '
                         'ctx1 = room*16+hist, ctx2 = room; pnb is SHARED by the 3 guards (g only selects chip + role block).',
                   summary=s, vectors=recs)
        path = os.path.join(out, f'p4_{label}.json')
        with open(path, 'w') as f:
            json.dump(top, f, separators=(',', ':'))
        print(label, len(recs), 'records', f'({nc} career + {len(recs) - nc} constructed)', os.path.getsize(path), 'bytes',
              hashlib.sha256(open(path, 'rb').read()).hexdigest())
        print(json.dumps(s))
    for n, d in chipfiles.items():
        print(n, d['netlist_keccak256'], d['sha256'][:12])


if __name__ == '__main__':
    main()
