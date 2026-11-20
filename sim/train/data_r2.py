"""P4 round 2 W1: leak-free corpus. Depth k=6 only, base seed 20261120, SEPARATE train/val/test pickles.
Reuses data.py / data_p4.py / bots_r2.py. Deterministic. LOCAL ONLY.

usage: python -I data_r2.py [per_type=300]  -> data_r2/{train,val,test}.pkl, manifest.json, test_manifest.json,
                                               long_manifest.json
The trainer path must use load_r2(split): it refuses 'test'.
"""
import os, sys, json, random, pickle, hashlib, time
from collections import defaultdict
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import data as D                                              # noqa: E402
import data_p4 as DP                                          # noqa: E402
import bots_r2 as B                                           # noqa: E402
from bots_r2 import TYPES_R2, NEW_TYPES                       # noqa: E402

K = 6
CORPUS_SEED = 20261120
SPLIT_SEED = 7
OUTDIR = os.path.join(HERE, 'data_r2')
LONG_OFFSET = 50_000_000            # distinct seed block for the long-career set
LONG_I0 = 100_000                   # long career ids are f'{type}#{LONG_I0 + j}': never collide with the corpus
LONG_RUNS = 12
LONG_PER = 60
SPLITS = ('train', 'val', 'test')
LOADABLE = ('train', 'val')
READ_LOG = []

new_params, act = B.new_params, B.act


def career_seed(cid, offset=0, corpus_seed=CORPUS_SEED):
    t, i = cid.rsplit('#', 1)
    return corpus_seed + offset + 7919 * TYPES_R2.index(t) + int(i)


def family_of(c, corpus_seed=CORPUS_SEED):
    if c['type'] in NEW_TYPES:
        return c['type'], 'test'
    return DP.family_of(c, corpus_seed)


def split_r2(careers, seed=SPLIT_SEED, corpus_seed=CORPUS_SEED):
    """-> {split: [careers]}, {cid: family}. contrarian/humanlike forced to test; the rest as data_p4.split_p4."""
    new = [c for c in careers if c['type'] in NEW_TYPES]
    sp, fam = DP.split_p4([c for c in careers if c['type'] not in NEW_TYPES], seed, corpus_seed=corpus_seed)
    sp['test'] += new
    fam.update({c['id']: c['type'] for c in new})
    return sp, fam


# ---------------------------------------------------------------- corpus
def _job(args):
    return [D.sim_career(t, cid, seed, pol=B, nruns=n) for t, cid, seed, n in args]


def sim_jobs(jobs, procs=8):
    chunks = [jobs[i::procs] for i in range(procs)]
    if procs > 1:
        from multiprocessing import Pool
        with Pool(procs) as pool:
            parts = pool.map(_job, chunks)
    else:
        parts = [_job(ch) for ch in chunks]
    out = {c['id']: c for part in parts for c in part}
    return [out[j[1]] for j in jobs]


def sim_corpus_r2(per_type, seed=CORPUS_SEED, procs=8):
    return sim_jobs([(t, f'{t}#{i}', seed + 7919 * k + i, None)
                     for k, t in enumerate(TYPES_R2) for i in range(per_type)], procs)


def long_jobs(per=LONG_PER, corpus_seed=CORPUS_SEED):
    """per careers each of as_feint, table, mixture_heldT-style mixtures, contrarian, humanlike; 12 runs each."""
    jobs = []
    for t in ('as_feint', 'table', 'mixture', 'contrarian', 'humanlike'):
        j = 0; n = 0
        while n < per:
            cid = f'{t}#{LONG_I0 + j}'; j += 1
            if t == 'mixture':
                subs = DP.subtypes(cid, corpus_seed + LONG_OFFSET)
                if not any(s in DP.TEST_FAM for s in subs):
                    continue
            jobs.append((t, cid, career_seed(cid, LONG_OFFSET, corpus_seed), LONG_RUNS)); n += 1
    return jobs


def long_manifest(per=LONG_PER, corpus_seed=CORPUS_SEED):
    return dict(corpus_seed=corpus_seed, offset=LONG_OFFSET, nruns=LONG_RUNS, per_type=per,
                careers=[dict(id=cid, type=t, seed=seed, nruns=n) for t, cid, seed, n in long_jobs(per, corpus_seed)])


# ---------------------------------------------------------------- build + write
def build_r2(per_type=300, corpus_seed=CORPUS_SEED, split_seed=SPLIT_SEED, procs=8):
    """-> {split: table}, {split: [careers]} (careers dropped of recs by the caller if it wants)."""
    B.ngram()                                                 # fit once before forking workers
    careers = sim_corpus_r2(per_type, corpus_seed, procs)
    sp, fam = split_r2(careers, split_seed, corpus_seed)
    tables = {}
    for s in SPLITS:
        shared, per = DP.stack_p4(sp[s], fam, s, (K,), procs)
        tables[s] = dict(shared, F=per[K]['F'], PF=per[K]['PF'])
    return tables, sp


def _sha_file(path):
    return hashlib.sha256(open(path, 'rb').read()).hexdigest()


def write_r2(per_type=300, outdir=OUTDIR, procs=8, with_long=True):
    t0 = time.time()
    tables, sp = build_r2(per_type, procs=procs)
    os.makedirs(outdir, exist_ok=True)
    man = dict(per_type=per_type, corpus_seed=CORPUS_SEED, split_seed=SPLIT_SEED, depth=K, splits={})
    for s in SPLITS:
        t = tables[s]; path = os.path.join(outdir, f'{s}.pkl')
        with open(path, 'wb') as fh:
            pickle.dump(dict(table=t, feature_names=DP.feature_names(K), split=s), fh)
        summ = DP.summarize(t, {s: sp[s]})
        man['splits'][s] = dict(sha256=DP.table_hash(t), file_sha256=_sha_file(path), rows=summ['rows'][s],
                                rows_by_family=summ['rows_by_family'][s], careers=summ['careers'][s],
                                careers_by_family=dict(_count(t, sp[s])))
        if s != 'test':
            man['splits'][s]['career_ids'] = [c['id'] for c in sp[s]]
    with open(os.path.join(outdir, 'test_manifest.json'), 'w') as fh:
        json.dump(dict(career_ids=[c['id'] for c in sp['test']]), fh)
    if with_long:
        with open(os.path.join(outdir, 'long_manifest.json'), 'w') as fh:
            json.dump(long_manifest(), fh, indent=1)
    man['wall_time_s'] = round(time.time() - t0, 1)
    with open(os.path.join(outdir, 'manifest.json'), 'w') as fh:
        json.dump(man, fh, indent=1)
    return man


def _count(t, cs):
    fam = {}
    for cid, f in zip(t['cid'], t['family']):
        fam[str(cid)] = str(f)
    out = defaultdict(int)
    for f in fam.values():
        out[f] += 1
    return out


def load_r2(split, outdir=OUTDIR):
    """The trainer-side loader: train/val ONLY. Opens nothing but <split>.pkl."""
    if split not in LOADABLE:
        raise ValueError(f'split {split!r} refused: only {LOADABLE} may be loaded on the trainer path')
    with open(os.path.join(outdir, f'{split}.pkl'), 'rb') as fh:
        d = pickle.load(fh)
    READ_LOG.append(split)
    return d


if __name__ == '__main__':
    m = write_r2(int(sys.argv[1]) if len(sys.argv) > 1 else 300)
    for s, d in m['splits'].items():
        print(s, d['sha256'][:16], 'careers', d['careers']['total'], 'rows', d['rows']['total'], flush=True)
        print('  rows_by_family', d['rows_by_family'], flush=True)
        print('  careers_by_family', d['careers_by_family'], flush=True)
    print('wall', m['wall_time_s'], flush=True)
