"""Export M3-L chip test vectors: feature bits (186) + chip output + hive6.resolve with M3LBrain(guards=(G2,)), planner 'hive3'.

Run:  python3 -I export_m3l_vectors.py [out.json]     (stdlib only; deterministic)
Default out: ../contracts/test/vectors/m3l.json

Record (one per decision): id, source, map(0 house), state_before[21] (enc_state of export_rules_vectors), notebooks[3] (hex),
  cs[3] (hex; personal counters last3 / room x hist / room), m0{mask,top,second,conf,confident,T}[3 guards, M0 base view],
  bits ("0"/"1" x186, char i = feature i), bits_packed ('0x' + 24 bytes little-endian, bit i = feature i = (byte[i//8]>>(i%8))&1),
  out (chip byte; top=out&3, second=(out>>2)&3, conf=out>>4), move, seed (bytes32 hex), state_after[21], notebooks_after,
  cs_after, events[55] (enc_events of the M3L resolve; G2 fields come from the chip).
"""
import json, os, random, sys, hashlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_rules_vectors as X
import ref, hive3, hive6, brain_m3l as B
from ref import ACTIVE
from hive6 import M0, G1, G2, G3
from maps import HOUSE

M, P = HOUSE, hive6.DEFAULT
OUT = os.path.join(HERE, '..', 'contracts', 'test', 'vectors', 'm3l.json')
NF = 186


def pack(bits):
    v = sum(b << i for i, b in enumerate(bits))
    return '0x' + v.to_bytes(24, 'little').hex()


def unpack(h):
    raw = bytes.fromhex(h[2:]); assert len(raw) == 24
    return [(raw[i // 8] >> (i % 8)) & 1 for i in range(NF)]


def enc_csx(cs): return [hex(x) for x in cs]


def m0view(v):
    return dict(mask=v['mask'], top=list(v['top']), second=list(v['second']), conf=list(v['conf']),
                confident=[int(x) for x in v['confident']], T=list(v['T']))


def record(brain, st, nb, cs, move, seed, source):
    base = hive6.briefing(M, st, nb, None, P, M0)
    a, nb1, cs1, ev = hive6.resolve(M, st, nb, cs, move, seed, P, brain, 'hive3')
    bits, out = list(brain.last_bits), brain.last_out
    return dict(map=0, source=source, state_before=X.enc_state(st), notebooks=X.enc_nb(nb), cs=enc_csx(cs),
                m0=m0view(base), bits=''.join(map(str, bits)), bits_packed=pack(bits), out=out, move=move,
                seed=X.enc_seed(seed), state_after=X.enc_state(a), notebooks_after=X.enc_nb(nb1),
                cs_after=enc_csx(cs1), events=X.enc_events(ev)), a, nb1, cs1


def player(rng, kind):
    """-> fn(legal_moves, turn, last) choosing a move. Habitual players make counters climb to 3."""
    if kind == 'random':
        return lambda lg, t, last: rng.choice(lg)
    cyc = [rng.randrange(4) for _ in range(rng.randint(1, 4))]
    noise = {'habit': .1, 'loose': .35}[kind]
    def f(lg, t, last):
        m = cyc[t % len(cyc)]
        return m if (m in lg and rng.random() > noise) else rng.choice(lg)
    return f


def build():
    brain = B.M3LBrain(guards=(G2,))
    rng = random.Random(20261119)
    recs = []
    for l in open(os.path.join(HERE, 'playtest3_log.jsonl')):      # real playtest states, empty personal counters
        r = json.loads(l)
        if r['kind'] != 'turn': continue
        b = dict(r['before']); b['pos'] = tuple(b['pos']); b['stun'] = tuple(b['stun']); b['last4'] = ()
        recs.append(record(brain, b, tuple(int(x, 16) for x in r['notebooks_before']), brain.new_state(),
                           r['move_id'], int(r['seed'], 16), 'playtest3')[0])
    for c in range(40):                                              # careers: cs and nb persist across runs
        pl = player(rng, ['habit', 'loose', 'random', 'habit'][c % 4])
        nb = hive6.new_nb(); cs = brain.new_state()
        for run in range(rng.randint(3, 6)):
            s = hive6.new_run(M)
            while s['status'] == ACTIVE:
                lg = X.legal(M, s)
                mv = pl(lg, s['turn'], s['last4']); sd = rng.getrandbits(256)
                r, s2, nb2, cs2 = record(brain, s, nb, cs, mv, sd, 'career')
                recs.append(r)
                if rng.random() < .25:                               # constructed state, same career counters
                    ms = X.mutate(M, s, rng)
                    recs.append(record(brain, ms, nb, cs, rng.choice(X.legal(M, ms)), rng.getrandbits(256),
                                       'constructed')[0])
                s, nb, cs = s2, nb2, cs2
    for i, r in enumerate(recs): r['id'] = i
    return recs


def selfcheck(recs, chip):
    brain = B.M3LBrain(guards=(G2,))
    for r in recs:
        i = r['id']
        st = X.dec_state(r['state_before']); nb = X.dec_nb(r['notebooks']); cs = tuple(int(x, 16) for x in r['cs'])
        base = hive6.briefing(M, st, nb, None, P, M0)
        feats = B.features(M, st, nb, cs, base, P)
        assert len(r['bits']) == NF, f'rec {i}: bits string length != 186'
        assert r['bits'] == ''.join(map(str, feats)), f'rec {i}: bits string != features()'
        assert unpack(r['bits_packed']) == feats, f'rec {i}: packed bits (LSB-first little-endian) != features()'
        assert B.eval_chip(chip, feats) == r['out'], f'rec {i}: eval_chip(bits) != out'
        assert r['m0'] == m0view(base), f'rec {i}: m0 base view mismatch'
        top, sec, conf, cf = brain.decide(r['out'], st['alert'], st['stun'][G2], P)
        ev = r['events']
        assert (ev[12], ev[15], ev[18], ev[22]) == (top, sec, conf, int(cf)), f'rec {i}: events G2 top/second/conf/confident != decide(out)'
        for g in (G1, G3):
            assert (ev[11 + g], ev[14 + g], ev[17 + g], ev[21 + g]) == (r['m0']['top'][g], r['m0']['second'][g], r['m0']['conf'][g], r['m0']['confident'][g]), f'rec {i}: G{g+1} view != M0'
        a, nb1, cs1, ev2 = hive6.resolve(M, st, nb, cs, r['move'], int(r['seed'], 16), P, brain, 'hive3')
        assert X.enc_state(a) == r['state_after'], f'rec {i}: state_after differs on re-resolve'
        assert X.enc_nb(nb1) == r['notebooks_after'] and enc_csx(cs1) == r['cs_after'], f'rec {i}: nb/cs after differs'
        assert X.enc_events(ev2) == ev, f'rec {i}: events differ on re-resolve'
    print(f'PASS selfcheck: {len(recs)} records: features==bits==packed, eval_chip==out, G2 events==decide, re-resolve identical')


def stats(recs):
    mx = [0, 0, 0]; bl = [0, 0, 0]; stat = {}; al = {}; c = dict(top_ill=0, sec_ill=0, eq1=0, eq2=0, outge64=0)
    conf = {}
    gt = [0, 0]
    for r in recs:
        for k in range(3):
            v = int(r['cs'][k], 16); bl[k] = max(bl[k], v.bit_length())
            for v2 in (v, int(r['cs_after'][k], 16)):
                bl[k] = max(bl[k], v2.bit_length())
        stt = X.dec_state(r['state_after']); stat[stt['status']] = stat.get(stt['status'], 0) + 1
        sb = X.dec_state(r['state_before']); al[sb['alert']] = al.get(sb['alert'], 0) + 1
        for k, ctx in enumerate(B.pctx_of(sb['room'], sb['hist'], sb['last4'])):
            mx[k] = max(mx[k], ctx)
        if ctx_gt := B.pctx_of(sb['room'], sb['hist'], sb['last4'])[1]:
            gt[0] += ctx_gt > 31; gt[1] += ctx_gt > 63
        o, mk = r['out'], r['m0']['mask']; top, sec, cf = o & 3, (o >> 2) & 3, o >> 4
        c['top_ill'] += not (mk >> top) & 1; c['sec_ill'] += not (mk >> sec) & 1
        if top == sec:
            c['eq1' if bin(mk).count('1') == 1 else 'eq2'] += 1
        conf[cf] = conf.get(cf, 0) + 1; c['outge64'] += o >= 64
    return dict(maxctx=mx, maxbits=bl, status=stat, alert_before=al, ctx1_gt31_gt63_decisions=gt, conf=conf, **c,
                stunG2=sum(X.dec_state(r['state_before'])['stun'][1] for r in recs),
                opening=sum(X.dec_state(r['state_before'])['opening'] for r in recs),
                cs_ctx_over31_recs=sum(max(B.pctx_of(X.dec_state(r['state_before'])['room'], X.dec_state(r['state_before'])['hist'], X.dec_state(r['state_before'])['last4'])[:2]) > 31 for r in recs))


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else OUT
    chip = B.load_chip()
    recs = build()
    assert len(recs) >= 400, 'fewer than 400 records'
    selfcheck(recs, chip)
    top = dict(encoding=__doc__, feature_names=chip['feature_names'], n_features=NF, conf_t=list(chip['conf_t']),
               state_fields=X.STATE_FIELDS, event_fields=X.EV_FIELDS,
               moves={'A': 0, 'R': 1, 'S': 2, 'H': 3}, status={'ACTIVE': 0, 'ESCAPED': 1, 'CAUGHT': 2, 'TIMEOUT': 3},
               notes='cs=[last3 notebook (ctx<64, 512 bit), room*16+hist (1024 bit), room (64 bit)]; counter(ctx,m)=(cs>>(8*ctx+2*m))&3; '
                     'out: top=out&3 second=(out>>2)&3 conf=out>>4; confident=conf>=max(1,P.thr-(alert>=2)) and not stun[G2]; '
                     'only G2 is chip-driven; T recomputed by briefing for G2 when top differs from M0',
               vectors=recs)
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, 'w') as f:
        json.dump(top, f, separators=(',', ':'))
    print(json.dumps(stats(recs)))
    print('sha256', hashlib.sha256(open(out, 'rb').read()).hexdigest()[:8], os.path.getsize(out), 'bytes')


if __name__ == '__main__':
    main()
