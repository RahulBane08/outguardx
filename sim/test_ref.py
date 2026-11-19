"""Reference model tests. Run: python3 -I test_ref.py <this folder>   (exits 1 on failure)

Unit tests pin the chosen rules with exact values; the fuzz walks random careers and
checks invariants on every turn.
"""
import random, sys
sys.path.insert(0, sys.argv[1] if len(sys.argv) > 1 else '.')
import ref
from ref import A, R, S, H

fails = []
def check(cond, msg):
    if not cond: fails.append(msg)

# ---- unit: counters
c = 0
c = ref.learn(c, 5, S)                       # context 5, play S
check([ref.ctr(c, 5, m) for m in range(4)] == [0, 0, 1, 0], 'learn up from 0')
for _ in range(5): c = ref.learn(c, 5, S)
check([ref.ctr(c, 5, m) for m in range(4)] == [0, 0, 3, 0], 'learn saturates at 3')
c = ref.learn(c, 5, A)
check([ref.ctr(c, 5, m) for m in range(4)] == [1, 0, 2, 0], 'wrong move: others -1, played +1')
check(all(ref.ctr(c, h, m) == 0 for h in range(16) if h != 5 for m in range(4)), 'other contexts untouched')
# decay (v3): saturating -1: 3->2, 2->1, 1->0, 0->0, and no bit leaks into the neighbouring counter
d = sum(v << (2 * k) for k, v in enumerate([3, 2, 1, 0] * 16))
dd = ref.decay(d)
check([(dd >> (2 * k)) & 3 for k in range(64)] == [2, 1, 0, 0] * 16, 'decay = saturating minus 1')
check(ref.decay((1 << 128) - 1) == ref.LOW_BITS << 1, 'decay of all-3 is all-2')
check(ref.decay(0) == 0, 'decay of 0 is 0')
# v3: a trained habit (3) is still confident (conf 2 >= thr 2) at the next run's start
_h = 0
for _ in range(3): _h = ref.learn(_h, ref.HIST0, A)
check(ref.predict(ref.decay(_h), ref.HIST0, 0b1111)[2] == 2, 'trained habit survives decay as conf 2')
# ---- unit: v3 no Hide on the stairs; Hide legal elsewhere
check(ref.dest(ref.SLUICE, H) is None and ref.dest(ref.LADDER, H) is None, 'no Hide on the stairs')
check(ref.legal_mask(ref.SLUICE) == 0b0111 and ref.legal_mask(ref.LADDER) == 0b0111, 'stairs mask = A,R,S')
check(all(ref.dest(r, H) == r for r in ref.MAP if r not in ref.NO_HIDE), 'Hide legal off the stairs')
check(all(bin(ref.legal_mask(r)).count('1') >= 3 for r in ref.MAP), 'every room keeps >= 3 legal moves')

# ---- unit: predict honours the legal mask
c = 0
for _ in range(3): c = ref.learn(c, ref.HIST0, R)     # brain is sure you Retreat
check(ref.predict(c, ref.HIST0, 0b1111) == (R, A, 3), 'predicts R when legal')
check(ref.predict(c, ref.HIST0, ref.legal_mask(ref.BUNK))[0] != R, 'never predicts illegal R in Bunkhold')

# ---- unit: v2 warden rules (seed with every roll = 0xFFFF, so every guard follows its plan)
PLANNED = sum(0xFFFF << (32 * g) for g in range(4))
sure_hide = 0
for _ in range(3): sure_hide = ref.learn(sure_hide, ref.HIST0, H)   # brain sure you Hide in Bunkhold
st0 = ref.new_run()
check(ref.briefing(st0, sure_hide, ref.DEFAULT)['confident'], 'setup: brain confident')
# Quell stunned (off the board), you do exactly what the brain predicted: no near miss
st, _, ev = ref.resolve(dict(st0, stun=True), sure_hide, H, PLANNED)
check(not ev['caught'] and not ev['near'] and st['alert'] == 0, 'no near miss while Quell is stunned')
# same move with Quell on the board: she waits in Bunkhold and catches you
st, _, ev = ref.resolve(st0, sure_hide, H, PLANNED)
check(ev['caught'] and st['alert'] == 1, 'setup: Quell catches the predicted move')
# lockdown: stunning Quell does not lower alert; the timer ticks
st, _, ev = ref.resolve(dict(st0, alert=3, lock=4), sure_hide, S, PLANNED)
check(ev['stunned'] and not ev['caught'], 'setup: stun during lockdown')
check(st['alert'] == 3 and st['lock'] == 3, 'stun cannot end lockdown')
# outside lockdown a stun still lowers alert
st, _, ev = ref.resolve(dict(st0, alert=2), sure_hide, S, PLANNED)
check(ev['stunned'] and st['alert'] == 1, 'stun lowers alert outside lockdown')

def report_and_exit_if_failed(stage):
    if fails:
        from collections import Counter
        for msg, k in Counter(fails).most_common(): print(f"FAIL x{k}: {msg}")
        sys.exit(f"FAIL in {stage}")

report_and_exit_if_failed('unit tests')

# ---- fuzz: random careers
P = dict(ref.DEFAULT)
rng = random.Random(11)
lock_hits = 0; near_hits = 0; stuns = 0; ends = {ref.ESCAPED: 0, ref.CAUGHT: 0, ref.TIMEOUT: 0}
for career in range(3000):
    counters = 0
    for run in range(3):
        if run: counters = ref.decay(counters)
        st = ref.new_run()
        for t in range(ref.DEFAULT['turns'] + 1):
            if st['status'] != ref.ACTIVE: break
            view = ref.briefing(st, counters, P)
            check((view['mask'] >> view['top']) & 1, 'top prediction is legal')
            check((view['mask'] >> view['second']) & 1, 'second prediction is legal')
            check(0 <= view['conf'] <= 3, 'conf range')
            # habit-ish random player so the brain gets confident sometimes
            legal = [m for m in range(4) if (view['mask'] >> m) & 1]
            mv = legal[0] if rng.random() < 0.6 else rng.choice(legal)
            old = st
            st, counters, ev = ref.resolve(st, counters, mv, rng.getrandbits(256), P)
            for g, (room, _) in ev['pos'].items():
                if g == ref.PELL:
                    check(room in ref.REACH[old['pat']], f"Pell teleported {old['pat']}->{room}")
                if g == ref.HOB:
                    check(room in ref.REACH[old['chaser']], 'Hob teleported')
            check(0 <= st['alert'] <= 3, 'alert range')
            check(st['alert'] == 3 or st['lock'] == 0, 'lock only during alert 3')
            check(0 <= st['lock'] <= P['lock_turns'], 'lock range')
            check(counters >> 128 == 0, 'counters fit 128 bits')
            check(not (ev['near'] and ev['stunned']), 'near miss and stun are exclusive')
            lock_hits += ev['lockdown_started'] and st['status'] == ref.ACTIVE
            near_hits += ev['near']; stuns += ev['stunned']
        check(st['status'] != ref.ACTIVE, 'run ended within the turn limit')
        check(st['turn'] <= P['turns'], 'turn limit')
        ends[st['status']] += 1

check(lock_hits > 0, 'lockdown reached and survived at least once')
print(f"fuzz: 9000 runs  escaped/caught/timeout={ends[ref.ESCAPED]}/{ends[ref.CAUGHT]}/{ends[ref.TIMEOUT]}  "
      f"lockdowns(survived)={lock_hits} near={near_hits} stuns={stuns}")
report_and_exit_if_failed("fuzz")
print("PASS")
