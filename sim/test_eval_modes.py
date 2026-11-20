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

# ---- 6. existing tests
for f in ('test_bots_modes.py', 'test_modes.py'):
    r = subprocess.run([sys.executable, '-I', os.path.join(HERE, f)], capture_output=True, text=True, cwd=HERE)
    assert r.returncode == 0 and 'PASS' in r.stdout, (f, r.stdout[-500:], r.stderr[-500:])
print('ok 6 test_bots_modes.py, test_modes.py PASS')
print(f'PASS ({time.time() - T0:.1f}s)')
