"""Tests for the play_career_mode extensions + eval_modes.py.  Run (from sim/):
uv run --no-project --with numpy --with pycryptodome python3 -I test_eval_modes.py     Plain asserts; prints ok per section, then PASS."""
import os, sys, random, time, subprocess
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.path.insert(0, os.path.join(HERE, 'train'))
import ref, hive, hive6, maps, modes
import data as D
import data_r2 as D2
import brain_p4 as BP
import eval_r2 as R
import eval_modes as EM
import bots_modes as B

T0 = time.time()
M, P = maps.HOUSE, B.P0
CH = R.chipset('C3', 2)
brain = lambda: BP.ChipsP4(CH)
CS = [('aware#1', 'aware'), ('habitual#2', 'habitual'), ('safe#3', 'safe'), ('table#4', 'table'),
      ('strong#5', 'strong'), ('mode_feinter#6', 'mode_feinter')]
SEED = lambda cid, t: 1234 + len(cid) * 7 + sum(map(ord, cid))   # deterministic, no hash randomisation


def play(cid, t, mode, **kw):
    kind = kw.pop('kind', 'casual')
    return B.play_career_mode(cid, t, brain(), mode, kind, D2, seed=SEED(cid, t), nruns=12, **kw)


# ---- 1. constant list == str (incl forfeit)
for cid, t in CS:
    for m in ('easy', 'medium', 'hard'):
        for ff in (False, True):
            a = play(cid, t, m, forfeit=ff); b = play(cid, t, [m] * 12, forfeit=ff)
            assert a == b, (cid, m, ff, a, b)
for cid, t in CS[:3]:
    assert play(cid, t, 'medium', kind='scripter') == play(cid, t, ['medium'] * 12, kind='scripter')
print('ok 1 constant mode list == str (6 types x 3 modes x forfeit on/off, scripter)')

# ---- 2. nbmode='mode' == 'shared' when all runs same mode; and differs on mixed lists
for cid, t in CS:
    for m in ('easy', 'medium', 'hard'):
        for ff in (False, True):
            assert play(cid, t, [m] * 12, nbmode='mode', forfeit=ff, detail=True) == \
                   play(cid, t, [m] * 12, nbmode='shared', forfeit=ff, detail=True)
diff = 0
for i in range(0, 60, 7):
    for ty in ('aware', 'habitual', 'timer'):
        cid = f'{ty}#{i}'; ml = EM.mode_list(i)
        r = play(cid, ty, ml, nbmode='mode', detail=True)
        assert [m for m, _ in r[3]] == ml                      # run r used mode[r]
        diff += r != play(cid, ty, ml, nbmode='shared', detail=True)
assert diff >= 1, diff
print('ok 2 nbmode mode==shared on constant lists; differs on', diff, 'mixed careers')

# ---- 3. order counterbalance exact
assert len(set(EM.ORDERS)) == 6
cnt = {}
for cid, t, i in EM.all_careers():
    ml = EM.mode_list(i); assert len(ml) == 12 and all(ml.count(m) == 4 for m in EM.MODES3), ml
    assert ml[:3] in [list(o) for o in EM.ORDERS] and len(set(ml[:3])) == 3
    cnt[(t, tuple(ml[:3]))] = cnt.get((t, tuple(ml[:3])), 0) + 1
assert len(cnt) == 10 * 6 and set(cnt.values()) == {10}, cnt
assert len(EM.all_careers()) == 600
sc = EM.smoke_careers(20); assert len({c[0] for c in sc}) == 20 and {c[1] for c in sc} == set(EM.TYPES10)
print('ok 3 each type has exactly 10 careers per order; each career 4 runs per mode')

# ---- 4. forget off == fresh nb each run (independent loop); fast differs from on
def indep(cid, t, ml, seed, goff):
    """Re-implementation for non-special types: fresh notebooks every run, cs persists."""
    rng = random.Random(seed); p = D2.new_params(t, rng); br = brain(); cs = br.new_state(); esc = []
    player = seed % 2 ** 160
    for run, m in enumerate(ml):
        nb = hive6.new_nb()
        grng = random.Random(seed * 1000 + run + goff)
        st = hive6.new_run(M); mem = {'k': 0}; pmem = {}; prev = None
        if p['type'] == 'mixture' and p['per'] == 'run':
            pmem['cur'] = rng.choices(range(len(p['subs'])), p['w'])[0]
        while st['status'] == ref.ACTIVE:
            sh = modes.shown_guard(st, m, player, run, prev)
            lk = B.look('casual', M, st, nb, cs, P, br, m, sh)
            mv = D2.act(p, st, lk, nb, mem, pmem, rng)
            sd = grng.getrandbits(256)
            st, nb, cs, ev = modes.resolve(M, st, nb, cs, mv, sd, P, br, m, sh); prev = sd
            mem = {'k': 0} if ev['caught'] else dict(mem, k=mem['k'] + 1)
        esc.append((m, st['status'] == ref.ESCAPED))
    return esc
nd = 0
for i, (ty, goff) in enumerate([('aware', 0), ('habitual', 0), ('safe', R.REP_STEP), ('table', 0), ('timer', 2 * R.REP_STEP), ('as_feint', 0)]):
    cid = f'{ty}#{i}'; ml = EM.mode_list(i * 10); sd = EM.career_seed(ty, i)
    r = B.play_career_mode(cid, ty, brain(), ml, 'casual', D2, seed=sd, nruns=12, goff=goff, forget='off', detail=True)
    assert r[3] == indep(cid, ty, ml, sd, goff), cid
    on = B.play_career_mode(cid, ty, brain(), ml, 'casual', D2, seed=sd, nruns=12, goff=goff, detail=True)
    nd += on[3] != r[3]
assert nd >= 1, 'forget=off never differs from on'
fd = 0
for i in range(0, 60, 3):
    for ty in ('aware', 'habitual', 'safe'):
        cid = f'{ty}#{i}'; ml = EM.mode_list(i); sd = EM.career_seed(ty, i)
        a = B.play_career_mode(cid, ty, brain(), ml, 'casual', D2, seed=sd, nruns=12, detail=True)
        b = B.play_career_mode(cid, ty, brain(), ml, 'casual', D2, seed=sd, nruns=12, forget='fast', detail=True)
        fd += a != b
assert fd >= 1, 'fast never differs from on'
print('ok 4 forget=off == independent fresh-nb loop (6 careers); off differs from on in', nd, '; fast differs from on in', fd)

# ---- 4b. stats are observational only and well formed
st = {}
a = play('aware#9', 'aware', EM.mode_list(0), stats=st, detail=True); b = play('aware#9', 'aware', EM.mode_list(0), detail=True)
assert a == b and sum(v[1] for v in st.values()) % 3 == 0 and sum(v[1] for v in st.values()) > 0
assert all(0 <= h <= n for h, n in st.values()) and {k[1] for k in st} <= {'same', 'other', 'never'}
assert any(k[1] == 'other' for k in st)
print('ok 4b stats do not change play; categories present:', sorted(st))

# ---- 5. seeds
seen = {}
for cid, t, i in EM.all_careers():
    s = EM.career_seed(t, i)
    assert s != 20261121 and s not in seen, (cid, s, seen.get(s)); seen[s] = cid
    if t != 'mode_feinter':
        assert s == D2.career_seed(cid, corpus_seed=20261122)
assert EM.career_seed('mode_feinter', 0) == 20261122 + 7919 * len(D2.TYPES_R2)
assert len(seen) == 600
print('ok 5 600 seeds distinct, no 20261121')

# ---- 7. fastown: == fast under shared notebooks; differs from fast under per-mode sets (per-mode fast == OFF: 3 decays wipe 2-bit counters)
import brain_p4 as BP7, eval_r2 as R7
_b7 = BP7.ChipsP4(R7.chipset('C3', 2)); _ml7 = ['easy', 'medium', 'hard'] * 4; _d7 = 0
for _t in ('habitual', 'safe', 'aware', 'noisy_habit'):
    for _i in range(4):
        _cid = f'{_t}#{_i}'; _sd = D2.career_seed(_cid, corpus_seed=20261122)
        run7 = lambda nbm, fg: B.play_career_mode(_cid, _t, _b7, _ml7, 'casual', seed=_sd, nruns=12, nbmode=nbm, forget=fg, detail=True)
        assert run7('shared', 'fast') == run7('shared', 'fastown'), ('shared fast != fastown', _cid)
        _d7 += run7('mode', 'fast') != run7('mode', 'fastown')
assert _d7 > 0, 'mode fast == mode fastown everywhere'
print('ok 7 fastown (shared == fast; per-mode differs on', _d7, 'of 16)')

# ---- 8. pforget: chips' personal notebooks cs[0]; decay rule per 2-bit field; off wipes at run start; fast keeps some memory
_c = (3 << 2000) | (2 << 1000) | (1 << 8)
assert hive.decay_n(_c, B.PNB_BITS) == (2 << 2000) | (1 << 1000)
class _Spy(BP7.ChipsP4):
    def learn(self, M, st, cs, move):
        if st['turn'] == 0: self.seen.append(cs[0])
        return super().learn(M, st, cs, move)
_d8 = 0
for _t in ('habitual', 'safe', 'aware', 'noisy_habit'):
    for _i in range(4):
        _cid = f'{_t}#{_i}'; _sd = D2.career_seed(_cid, corpus_seed=20261122); _o = {}
        for _pf in ('on', 'fast', 'off'):
            _b = _Spy(R7.chipset('C3', 2)); _b.seen = []
            _o[_pf] = B.play_career_mode(_cid, _t, _b, _ml7, 'casual', seed=_sd, nruns=12, forget='fast', pforget=_pf, detail=True)
            if _pf == 'off': assert all(x == (0, 0, 0) for x in _b.seen), 'pforget off not wiped'
            if _pf == 'fast': assert any(x != (0, 0, 0) for x in _b.seen), 'pforget fast wiped everything'
        _d8 += _o['on'] != _o['fast']
assert _d8 > 0, 'pforget fast == on everywhere'
print('ok 8 pforget (fast differs from on on', _d8, 'of 16)')

# ---- 9. exact fade state: model EVERY notebook set, log EVERY decay_all call (run, input, output)
import copy, pickle
def _capture(cid, t, ml, **kw):
    """-> (runs, dlog): runs[r] = dict(nb0, nb1, p0, p1) from first/last modes.resolve of run r;
    dlog = [(r, input, output)] for every hive6.decay_all call, r = number of runs finished before the call."""
    runs = []; dlog = []
    o_nr, o_res, o_dec = B.hive6.new_run, B.modes.resolve, B.hive6.decay_all
    def nr(*a, **k):
        runs.append({}); return o_nr(*a, **k)
    def res(M_, st, nb, cs, *a, **k):
        r = runs[-1]
        if 'nb0' not in r: r['nb0'] = copy.deepcopy(nb); r['p0'] = copy.deepcopy(cs[0])
        out = o_res(M_, st, nb, cs, *a, **k)
        r['nb1'] = copy.deepcopy(out[1]); r['p1'] = copy.deepcopy(out[2][0])
        return out
    def dec(nb):
        out = o_dec(nb); dlog.append((len(runs), copy.deepcopy(nb), copy.deepcopy(out))); return out
    B.hive6.new_run, B.modes.resolve, B.hive6.decay_all = nr, res, dec
    try:
        B.play_career_mode(cid, t, brain(), ml, 'casual', D2, seed=D2.career_seed(cid, corpus_seed=20261122), nruns=12, **kw)
    finally:
        B.hive6.new_run, B.modes.resolve, B.hive6.decay_all = o_nr, o_res, o_dec
    return runs, dlog

_ML9 = ['easy', 'medium', 'hard'] * 4
_C9 = [('aware#1', 'aware'), ('habitual#2', 'habitual'), ('safe#3', 'safe'), ('noisy_habit#4', 'noisy_habit')]
_fresh = hive6.new_nb()
_wit = {'shared fast': 0, 'mode fast': 0, 'mode fastown': 0, 'pforget fast': 0}
def _model_check(tag, cid, runs, dlog, keys, sets, forget):
    """Independent model of EVERY notebook set (sets = dict order of NB). At boundary r the sets that must decay are all
    of them (fast, r>0) or only the one about to be played, if played before (fastown). Asserts, state first, count last:
    start(r) == model[key]; each decay_all call's input == model state of that set, in dict order, output == decay(input).
    Returns number of boundaries where a call had input != fresh and output != input (non-trivial decay)."""
    assert len(runs) == 12
    model = {k: _fresh for k in sets}; played = set(); w = 0
    for r in range(12):
        key = keys[r]; calls = [c for c in dlog if c[0] == r]
        due = (list(model) if r > 0 else []) if forget == 'fast' else ([key] if key in played else [])
        pre = {k: model[k] for k in due}
        for k in due: model[k] = hive6.decay_all(pre[k])
        assert runs[r]['nb0'] == model[key], (tag, 'start state', cid, r, key)
        for (_, cin, cout), k in zip(calls, due):
            assert cin == pre[k], (tag, 'decay input is not that set\'s state', cid, r, k)
            assert cout == model[k], (tag, 'decay output wrong', cid, r, k)
            w += cin != _fresh and cout != cin
        assert len(calls) == len(due), (tag, 'decay calls', cid, r, len(calls), len(due))
        played.add(key); model[key] = runs[r]['nb1']
    return w
for _cid, _t in _C9:
    # a) shared + fast
    runs, dl = _capture(_cid, _t, _ML9, nbmode='shared', forget='fast')
    assert runs[0]['nb0'] == _fresh
    _wit['shared fast'] += _model_check('shared fast', _cid, runs, dl, ['all'] * 12, ['all'], 'fast')
    # b) per-mode sets, fast: every set decays at every boundary, played or not
    runs, dl = _capture(_cid, _t, _ML9, nbmode='mode', forget='fast')
    _wit['mode fast'] += _model_check('mode fast', _cid, runs, dl, _ML9, list(modes.MODES), 'fast')
    assert len(dl) == 11 * 3
    # c) per-mode sets, fastown: only the set about to be re-played decays
    runs, dl = _capture(_cid, _t, _ML9, nbmode='mode', forget='fastown')
    _wit['mode fastown'] += _model_check('mode fastown', _cid, runs, dl, _ML9, list(modes.MODES), 'fastown')
    assert len(dl) == 9, (_cid, len(dl))
    # d) pforget
    for pf in ('fast', 'off', 'on'):
        runs, _ = _capture(_cid, _t, _ML9, nbmode='shared', forget='on', pforget=pf)
        for r in range(1, 12):
            e = runs[r - 1]['p1']
            want = {'fast': tuple(hive.decay_n(c, B.PNB_BITS) for c in e), 'off': tuple(0 for _ in e), 'on': e}[pf]
            assert runs[r]['p0'] == want, ('c', pf, _cid, r)
            if pf == 'fast': _wit['pforget fast'] += want != e and e != tuple(0 for _ in e)
assert all(v > 0 for v in _wit.values()), _wit               # every variant needs a witness where fade really changed a non-fresh state
print('ok 9 exact fade state: every set modelled + every decay_all call checked; witnesses', _wit, flush=True)

# ---- 10. wants_forfeit is pure: no mutation of st/nb/cs/brain, and extra calls do not change play
_o_wf = B.wants_forfeit; _calls = [0]; _forf = [0]
def _chk(M_, st, nb, cs, move, seed, P_, br, mode, shown):
    before = (copy.deepcopy(st), copy.deepcopy(nb), copy.deepcopy(cs), pickle.dumps(br.__dict__))
    out = _o_wf(M_, st, nb, cs, move, seed, P_, br, mode, shown)
    after = (st, nb, cs, pickle.dumps(br.__dict__))
    assert before[0] == after[0] and before[1] == after[1] and before[2] == after[2], 'wants_forfeit mutated st/nb/cs'
    assert before[3] == after[3], 'wants_forfeit mutated brain'
    _calls[0] += 1; _forf[0] += bool(out)
    return out
def _extra(*a):
    r = _o_wf(*a); _o_wf(*a); _o_wf(*a); return r
res10 = {}
for _cid, _t in _C9:
    for _nm, _fn in (('plain', _o_wf), ('chk', _chk), ('extra', _extra)):
        B.wants_forfeit = _fn
        try:
            res10[_nm, _cid] = B.play_career_mode(_cid, _t, brain(), _ML9, 'casual', D2, seed=D2.career_seed(_cid, corpus_seed=20261122),
                                                  nruns=12, forfeit=True, nbmode='shared', detail=True)
        finally:
            B.wants_forfeit = _o_wf
    assert res10['plain', _cid] == res10['chk', _cid] == res10['extra', _cid], _cid
assert _calls[0] >= 50, _calls
print('ok 10 wants_forfeit pure over', _calls[0], 'calls (', _forf[0], 'True); extra calls do not change play', flush=True)

# ---- 6. existing tests
for f in ('test_bots_modes.py', 'test_modes.py'):
    r = subprocess.run([sys.executable, '-I', os.path.join(HERE, f)], capture_output=True, text=True, cwd=HERE)
    assert r.returncode == 0 and 'PASS' in r.stdout, (f, r.stdout[-500:], r.stderr[-500:])
print('ok 6 test_bots_modes.py, test_modes.py PASS')
print(f'PASS ({time.time() - T0:.1f}s)')
