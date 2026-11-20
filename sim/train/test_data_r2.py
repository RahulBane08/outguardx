"""Tests for data_r2 / bots_r2.  Run: uv run --no-project --with numpy python3 -I test_data_r2.py [per_type=20]
Exit 1 on failure. Plain asserts, each named."""
import os, sys, json, random, tempfile, builtins, shutil
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.dirname(HERE))
import data as D
import data_r2 as R
import bots_r2 as B
from data import X, M, legal


def check(cond, msg):
    print(('ok   ' if cond else 'FAIL ') + msg, flush=True)
    if not cond:
        FAILS.append(msg)


FAILS = []


def main(per=20):
    tmp = tempfile.mkdtemp(); a, b = os.path.join(tmp, 'a'), os.path.join(tmp, 'b')
    m1 = R.write_r2(per, a, procs=4)
    m2 = R.write_r2(per, b, procs=4)

    # 1. no career id in two splits (ids in manifest lists + in the tables)
    ids = {s: set(map(str, __import__('pickle').load(open(os.path.join(a, f'{s}.pkl'), 'rb'))['table']['cid']))
           for s in R.SPLITS}
    pairs = [(x, y) for i, x in enumerate(R.SPLITS) for y in R.SPLITS[i + 1:]]
    check(all(not (ids[x] & ids[y]) for x, y in pairs), 'no career id in two splits')
    check(sum(len(v) for v in ids.values()) == per * len(R.TYPES_R2), 'every career lands in exactly one split')
    check(set(m1['splits']['train']['career_ids']) == ids['train'] and set(m1['splits']['val']['career_ids']) == ids['val'],
          'manifest id lists match the pickles')
    check('career_ids' not in m1['splits']['test'], 'test ids not in manifest.json')

    # 2. forced splits (by family, over rows)
    where = {}
    for s in R.SPLITS:
        t = __import__('pickle').load(open(os.path.join(a, f'{s}.pkl'), 'rb'))['table']
        for ty, fa in zip(t['ctype'], t['family']):
            where.setdefault(str(fa), set()).add(s); where.setdefault('T:' + str(ty), set()).add(s)
    for f in ('contrarian', 'humanlike', 'as_feint', 'table', 'mixture_heldT'):
        check(where.get(f) == {'test'}, f'{f} appears only in test (got {where.get(f)})')
    check(where.get('timer') == {'val'} and where.get('mixture_heldV') == {'val'}, 'timer and mixture_heldV appear only in val')
    check(not any(f in where and 'train' in where[f] for f in ('contrarian', 'humanlike', 'as_feint', 'table', 'timer')),
          'no held-out family in train')
    check(all(where['T:' + t] >= {'train', 'val', 'test'} for t in ('random', 'habitual', 'safe')), 'ordinary types appear in all 3 splits')

    # 3. determinism
    check(all(m1['splits'][s]['sha256'] == m2['splits'][s]['sha256'] for s in R.SPLITS), 'two builds give the same table sha per split')
    check(all(m1['splits'][s]['file_sha256'] == m2['splits'][s]['file_sha256'] for s in R.SPLITS), 'two builds give the same file sha per split')
    check(open(os.path.join(a, 'long_manifest.json')).read() == open(os.path.join(b, 'long_manifest.json')).read(), 'long manifest deterministic')

    # 4. trainer path never opens test.pkl
    opened = []; real_open = builtins.open
    builtins.open = lambda f, *x, **k: (opened.append(str(f)), real_open(f, *x, **k))[1]
    try:
        for s in R.LOADABLE:
            R.load_r2(s, a)
    finally:
        builtins.open = real_open
    check(opened and not any(os.path.basename(p) == 'test.pkl' for p in opened) and
          sorted(os.path.basename(p) for p in opened) == ['train.pkl', 'val.pkl'], f'train-side loader opens only train.pkl/val.pkl ({[os.path.basename(p) for p in opened]})')
    try:
        R.load_r2('test', a); refused = False
    except ValueError:
        refused = True
    check(refused, "load_r2('test') refused")

    # 5. bots appended after TYPES, never in BASE / mixtures
    check(R.TYPES_R2[:len(D.TYPES)] == D.TYPES and all(R.TYPES_R2.index(t) == D.TYPES.index(t) for t in D.TYPES), 'TYPES indices unchanged')
    check(B.BASE9 == D.BASE and not set(B.NEW_TYPES) & set(D.BASE), 'new bots not in BASE')
    rng = random.Random(1)
    subs = {s['type'] for _ in range(300) for s in D.new_params('mixture', rng).get('subs', [])}
    check(not subs & set(B.NEW_TYPES), 'mixture sampling never yields new bots')

    # 6. contrarian never enters a guard's room when an alternative exists; humanlike legal only
    nalt = nviol = nlegal = nbad = 0
    for seed in range(8):
        rng = random.Random(seed); p = B.new_params('contrarian', rng); p['eps'] = 0.0
        hp = B.new_params('humanlike', rng); pm = {}
        nb = X.new_nb(); st = X.new_run(); mem = {'k': 0}; pmem = {}
        while st['status'] == 0 and st['turn'] < 60:
            lk = X.look(st, nb); v = lk[0]
            mv = B.act(p, st, lk, nb, mem, pmem, rng)
            L = legal(v); free = [m for m in L if X.dest(st, m) not in set(st['pos'])]
            if free:
                nalt += 1; nviol += X.dest(st, mv) in set(st['pos'])
            h = B.act(hp, st, lk, nb, mem, pm, rng)
            nlegal += 1; nbad += h not in L
            st, nb, ev = X.resolve(st, nb, mv, rng.getrandbits(256))
            if ev['caught']:
                mem = {'k': 0}; pm.clear()
    check(nalt > 50 and nviol == 0, f'contrarian never enters a guard room when an alternative exists ({nalt} states, {nviol} violations)')
    check(nlegal > 50 and nbad == 0, f'humanlike plays only legal moves ({nlegal} states, {nbad} illegal)')
    cs = [D.sim_career('humanlike', f'humanlike#{i}', 500 + i, pol=B) for i in range(5)]
    check(all((r['mask'] >> r['label']) & 1 for c in cs for r in c['recs']), 'humanlike careers: every logged move legal under its mask')
    c1 = D.sim_career('contrarian', 'contrarian#0', 9, pol=B); c2 = D.sim_career('contrarian', 'contrarian#0', 9, pol=B)
    check([r['label'] for r in c1['recs']] == [r['label'] for r in c2['recs']], 'bots deterministic in seed')

    # 7. long set: shape + 12 runs, and one long career really has 12 runs
    lm = json.load(open(os.path.join(a, 'long_manifest.json')))
    from collections import Counter
    cnt = Counter(c['type'] for c in lm['careers'])
    check(len(lm['careers']) == 5 * R.LONG_PER and set(cnt.values()) == {R.LONG_PER} and all(c['nruns'] == 12 for c in lm['careers']), 'long set: 5 x 60 careers, 12 runs')
    check(not {c['id'] for c in lm['careers']} & set().union(*ids.values()), 'long ids disjoint from corpus ids')
    c = lm['careers'][0]; lc = D.sim_career(c['type'], c['id'], c['seed'], pol=B, nruns=c['nruns'])
    check(len({r['run'] for r in lc['recs']}) == 12, 'sim_career nruns override gives 12 runs')
    # 8. both new bots also play in the closed loop (eval_p4.play_career, brain M0), incl. the 12-run override
    import hive6, eval_p4 as E
    for t in B.NEW_TYPES:
        e, n = E.play_career(f'{t}#3', t, hive6.M0, pol=R, seed=R.career_seed(f'{t}#3'))
        e12, n12 = E.play_career(f'{t}#3', t, hive6.M0, pol=R, seed=R.career_seed(f'{t}#3'), nruns=12)
        check(3 <= n <= 6 and n12 == 12 and 0 <= e <= n and 0 <= e12 <= 12, f'{t} plays in eval_p4.play_career ({e}/{n}, 12-run {e12}/{n12})')
    shutil.rmtree(tmp)
    print('FAILS:', FAILS, flush=True)
    return 1 if FAILS else 0


if __name__ == '__main__':
    sys.exit(main(int(sys.argv[1]) if len(sys.argv) > 1 else 20))
