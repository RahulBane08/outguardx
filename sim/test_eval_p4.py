"""Tests for brain_p4 / eval_p4.  Run: uv run --no-project --with numpy python3 -I test_eval_p4.py   (exit 1 on failure)
Env MUT = swap | memnoop | evalset applies one mutation (the suite must go RED)."""
import os, sys, random, time
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import numpy as np
import ref, hive3, hive6, maps
import data as D
import data_p4 as DP
import train as T
import train_p4 as TP
import brain_p4 as BP
import eval_p4 as E

MUT = os.environ.get('MUT', '')
M, P = maps.HOUSE, hive3.DEFAULT
FAILS = []
t0 = time.time()


def check(cond, msg):
    print(('ok   ' if cond else 'FAIL ') + msg, flush=True)
    if not cond:
        FAILS.append(msg)


PER, JNT = BP.load_chips(), BP.load_joint()
tch = lambda c: dict(n_in=c['n_in'], gates=c['gates'], outputs=c['outputs'])


def mk(chips=None, **kw):
    b = BP.ChipsP4(chips or PER, **kw)
    if MUT == 'swap' and chips is None:
        b.chips[0], b.chips[2] = b.chips[2], b.chips[0]          # G1 <-> G3 chips (same width, different roles)
    if MUT == 'memnoop' and not kw.get('memory', True):
        b.memory = True                                          # MEMoff does nothing
    return b


def replay(career, brain, observe):
    """Rebuild the career through hive6(M0) (the recorded moves are played); brain only observes."""
    seed = E.career_seed(career['id'])
    cs = brain.new_state(); nb = hive6.new_nb(); run = -1; st = None
    for rec in career['recs']:
        if rec['run'] != run:
            run = rec['run']; st = hive6.new_run(M); grng = random.Random(seed * 1000 + run)
        base = hive3.briefing(M, st, nb, P)
        assert (st['room'], st['opening'], st['turn'], st['catches'], st['alert'], tuple(st['pos']), tuple(st['stun']),
                st['hist']) == (rec['room'], rec['opening'], rec['turn'], rec['catches'], rec['alert'], rec['pos'],
                                rec['stun'], rec['hist']), 'replay diverged'
        v = brain.view(M, st, nb, cs, base, P)
        observe(st, base, v, cs)
        cs = brain.learn(M, st, cs, rec['label'])
        st, nb, _, ev = hive6.resolve(M, st, nb, None, rec['label'], grng.getrandbits(256), brain=hive6.M0)


# ---- test careers: from the test split, covering held-out families
test_ids = E.test_careers()
want_types = ['as_feint', 'table', 'mixture', 'aware', 'safe', 'noisy_habit', 'random', 'rusher']
pick = []
for t in want_types:
    c = [x for x in test_ids if x[1] == t and (t != 'mixture' or x[2] == 'mixture_heldT')]
    pick.append(c[3])
careers = [D.sim_career(t, cid, E.career_seed(cid)) for cid, t, _ in pick]

# ---- 2. PARITY: live bits == offline F_6 + PF_6 + R_g (per guard), outputs == simulate on offline rows
bad_bits = bad_out = bad_view = n = 0; outs_seen = set(); bad_joint = 0
for c in careers:
    off = DP.featurize_p4(c, depths=(6,))
    F, PF, R = off['F'][6], off['PF'][6], off['R']
    for brain, joint in ((mk(), False), (mk(JNT), True)):
        rows = []
        replay(c, brain, lambda st, base, v, cs, rows=rows, brain=brain: rows.append(
            ([list(brain.last_bits[g]) for g in range(3)], list(brain.last_out), v)))
        assert len(rows) == len(F)
        for i, (bits, outs, v) in enumerate(rows):
            for g in range(3):
                if joint:
                    blk = np.zeros(22, np.uint8); blk[:R[g].shape[1]] = R[g][i]; oh = np.zeros(3, np.uint8); oh[g] = 1
                    want = np.concatenate([F[i], PF[i], blk, oh])
                else:
                    want = np.concatenate([F[i], PF[i], R[g][i]])
                ok = len(bits[g]) == len(want) and (np.array(bits[g], np.uint8) == want).all()
                bad_bits += (not ok) and not joint; bad_joint += (not ok) and joint
                chip = (JNT if joint else PER)[g]
                so = int(T.simulate(tch(chip), want[None].astype(np.uint8))[0])
                bad_out += so != outs[g]
                outs_seen.add(so)
                n += 1
check(n > 1000, f'parity covers {n} (decision, guard) pairs over {len(careers)} test-split careers')
check(bad_bits == 0, f'2a. live bits == offline F_6+PF_6+R_g, per-role chips: {bad_bits} mismatching')
check(bad_joint == 0, f'2a. live bits == offline joint layout (22-bit block + role one-hot): {bad_joint} mismatching')
check(bad_out == 0, f'2b. chip outputs == train.simulate on offline rows: {bad_out} mismatching')
check(len(outs_seen) > 10, f'2c. outputs discriminate ({len(outs_seen)} distinct values)')

# ---- chip mapping: guard g <-> chip G{g+1} (role block names), joint in all 3 slots
for g in range(3):
    tail = list(PER[g]['feature_names'])[-len(DP.role_names(g)):]
    check(mk().chips[g]['feature_names'][-len(DP.role_names(g)):] == DP.role_names(g) == tail,
          f'3. slot G{g + 1} holds the G{g + 1} chip (role feature names)')
check(all(list(c['feature_names'])[-3:] == [f'joint_role=G{i + 1}' for i in range(3)] for i, c in enumerate(JNT)) and JNT[0] is JNT[1],
      '3. joint: same chip in all 3 slots, with the role one-hot block')

# ---- off reverts that guard to M0; other guards unchanged
c = careers[0]; full = mk(); diff = {g: 0 for g in range(3)}; revert_bad = 0; other_bad = 0; n_off = 0
offs = {g: mk(off={g}) for g in range(3)}
vf, vo = [], {g: [] for g in range(3)}; bases = []
replay(c, full, lambda st, base, v, cs: (vf.append(v), bases.append(base)))
for g in range(3):
    replay(c, offs[g], lambda st, base, v, cs, g=g: vo[g].append(v))
for g in range(3):
    for i in range(len(vf)):
        b, f, o = bases[i], vf[i], vo[g][i]
        keys = ('top', 'second', 'conf', 'confident', 'T')
        diff[g] += any(f[k][g] != b[k][g] for k in keys if k in b)
        revert_bad += any(o[k][g] != b[k][g] for k in ('top', 'second', 'conf', 'confident'))
        other_bad += any(o[k][h] != f[k][h] for h in range(3) if h != g for k in ('top', 'second', 'conf', 'confident'))
check(all(diff[g] > 0 for g in range(3)), f'4. FULL chip differs from M0 view for G1/G2/G3 on {diff[0]}/{diff[1]}/{diff[2]} decisions')
check(revert_bad == 0, f'4. off={{g}} gives the M0 base view for g: {revert_bad} deviations')
check(other_bad == 0, f'4. off={{g}} leaves the other guards identical to FULL: {other_bad} deviations')

# ---- MEMoff: notebooks stay zero and never learn; FULL notebooks do learn; behaviour differs
mem = mk(memory=False); cs_seen = []
vm = []
replay(c, mem, lambda st, base, v, cs: (cs_seen.append(cs[0]), vm.append(v)))
fcs = []
replay(c, mk(), lambda st, base, v, cs: fcs.append(cs[0]))
check(all(x == (0, 0, 0) for x in cs_seen), 'MEMoff: personal notebooks always zero')
check(any(x != (0, 0, 0) for x in fcs), 'FULL: personal notebooks learn')
check(sum(a != b for a, b in zip(vm, vf)) > 0, 'MEMoff outputs differ from FULL on some state')
check(all(cs_seen[i] == (0, 0, 0) for i in range(len(cs_seen))) and len(cs_seen) == len(fcs), 'MEMoff notebooks never learn across runs')

# ---- last6 state: resets per run, carries 6
b6 = mk(); cs = b6.new_state(); st = hive6.new_run(M)
for mv in (0, 1, 2, 3, 0, 1, 2):
    cs = b6.learn(M, st, cs, mv); st = dict(st, turn=st['turn'] + 1)
check(cs[1] == (2, 3, 0, 1, 2, 1) or cs[1] == (1, 2, 3, 0, 1, 2), f'last6 keeps the last 6 moves {cs[1]}')
check(b6._l6(hive6.new_run(M), cs) == (), 'last6 resets at run start (turn 0)')

# ---- eval set: closed loop mirrors sim_career (M0 reproduces recorded moves), subset of test split
for c in careers[:3]:
    mv = []; E.play_career(c['id'], c['type'], hive6.M0, moves=mv)
    check(mv == [r['label'] for r in c['recs']], f"5. M0 closed loop reproduces recorded {c['id']} moves ({len(mv)})")
sp, fam = DP.split_p4([dict(id=f'{t}#{i}', type=t) for t in D.TYPES for i in range(300)])
test_set = {x['id'] for x in sp['test']}
ev = E.test_careers()
if MUT == 'evalset':
    ev = ev + [(sp['train'][0]['id'], sp['train'][0]['type'], 'x')]
check(len(ev) == len({e[0] for e in ev}) and {e[0] for e in ev} <= test_set,
      f'6. eval careers ({len(ev)}) are a subset of the test split ({len(test_set)})')
check(len(test_set) == 1130 and {e[0] for e in ev} == test_set, '6. eval set == test split (1130)')
b = mk(); e1 = E.play_career(*pick[0][:2], b); e2 = E.play_career(*pick[0][:2], b, goff=E.AA_OFFSET)
check(e1[1] == e2[1] and 3 <= e1[1] <= 6, f'7. FULL closed loop runs; AA same #runs ({e1}, {e2})')

print(f'{len(FAILS)} failures, {time.time() - t0:.0f}s', flush=True)
sys.exit(1 if FAILS else 0)
