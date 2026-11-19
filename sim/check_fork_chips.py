"""Check the X Layer fork export (OutguardChipsFork.t.sol -> chips_fork_turns.jsonl) against the Python M3-L reference.

Per turn and per guard: chip top/second/conf == eval_chip(features(...)) and personalAfter == learn(personalBefore).
Packing reused from contracts/test/BrainM3L.t.sol _load: notebook k = its words little-endian (low word first):
nb0 = w0|w1<<256, nb1 = w2..w5, nb2 = w6 (== export_m3l_vectors cs[k] big ints).  The encoder takes no guard index,
so every guard slot is checked against the same reference with its own personal notebooks.
Run: uv run --no-project --with numpy python check_fork_chips.py ../contracts/test/fork/out/chips_fork_turns.jsonl
"""
import json, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_rules_vectors as X
import hive6, brain_m3l as B
from hive6 import M0
from maps import HOUSE

M, P = HOUSE, hive6.DEFAULT
NW = ((0, 2), (2, 4), (6, 1))       # (first word, word count) of notebook 0 / 1 / 2


def words_to_cs(w):
    return tuple(sum(w[b + i] << (256 * i) for i in range(n)) for b, n in NW)


def cs_to_words(cs):
    mask = (1 << 256) - 1
    return [(cs[k] >> (256 * i)) & mask for k in range(3) for i in range(NW[k][1])]


def state_of(s):
    st = s['stun']
    l4 = s['last4']
    last = [(l4 >> (2 * i)) & 3 for i in range(4)][:s['last4Len']]
    a = [s['room'], s['hist'], s['turn'], s['catches'], s['alert'], s['lock'],
         st & 1, (st >> 1) & 1, (st >> 2) & 1, s['pos1'], s['pos2'], s['pos3'], s['w1'], s['w3'],
         s['status'], s['opening'], s['last4Len'], *(last + [0] * (4 - len(last)))]
    return X.dec_state(a)


def load_rows(path):
    """Return the turn rows. The export must end with exactly one {"end":true,"rows":N} marker
    as its last non-empty line, where N is the number of turn rows; otherwise the file is truncated."""
    lines = [s for s in (ln.strip() for ln in open(path)) if s]
    if not lines:
        print('FORK-PY EMPTY n_turns=0 n_checks=0')
        sys.exit(1)
    parsed = []
    for s in lines:
        try:
            parsed.append(json.loads(s))
        except json.JSONDecodeError:
            print(f'FORK-PY TRUNCATED unparseable line (partial write?) n_lines={len(lines)}')
            sys.exit(1)
    ends = [i for i, r in enumerate(parsed) if 'end' in r]
    if not ends:
        print(f'FORK-PY TRUNCATED missing end marker n_turns={len(parsed)}')
        sys.exit(1)
    if len(ends) > 1 or ends[0] != len(parsed) - 1:
        print(f'FORK-PY TRUNCATED end marker must appear once, as last line (found {len(ends)} at {ends})')
        sys.exit(1)
    rows = parsed[:-1]
    if parsed[-1].get('rows') != len(rows):
        print(f'FORK-PY TRUNCATED end rows={parsed[-1].get("rows")} turn_rows_read={len(rows)}')
        sys.exit(1)
    return rows


def check_gaps(rows):
    """Per runId, turnNo must be 0,1,2,... with no holes (duplicates are reported by main)."""
    by_run = {}
    for r in rows:
        by_run.setdefault(r['runId'], set()).add(r['turnNo'])
    for run, nos in by_run.items():
        if nos != set(range(len(nos))):
            print(f'FORK-PY DIFFER n_turns={len(rows)} turn gap runId={run} turns={sorted(nos)}')
            sys.exit(1)


# Trusts the export's state, nb and personalBefore; proves export-consistent with the Python reference, not independent correctness.
def main(path):
    chip = B.load_chip()
    brain = B.M3LBrain()
    bad = checks = n = 0
    rows = load_rows(path)
    check_gaps(rows)

    def cmp(t, g, field, exp, got):
        nonlocal bad, checks
        checks += 1
        if exp != got:
            bad += 1
            print(f'MISMATCH {t} {g} {field} {exp} {got}')

    seen = set()
    for r in rows:
        t = r['turnNo']
        if (r['runId'], t) in seen:
            print(f'MISMATCH {t} - duplicate_line {"once"} {"twice"}')
            bad += 1
        seen.add((r['runId'], t))
        n += 1
        st = state_of(r['state'])
        nb = tuple(r['nb'])
        for g in range(3):
            cs = words_to_cs(r['personalBefore'][g])
            base = hive6.briefing(M, st, nb, None, P, M0)
            out = B.eval_chip(chip, B.features(M, st, nb, cs, base, P))
            exp = (out & 3, (out >> 2) & 3, (out >> 4) & 3)
            for f, e, gt in zip(('top', 'second', 'conf'), exp, (r['top'][g], r['second'][g], r['conf'][g])):
                cmp(t, g, f, e, gt)
            after = cs_to_words(brain.learn(M, st, cs, r['move']))
            for w in range(7):
                cmp(t, g, f'personalAfter[{w}]', after[w], r['personalAfter'][g][w])
    if n == 0 or checks == 0:
        print(f'FORK-PY EMPTY n_turns={n} n_checks={checks}')
        sys.exit(1)
    if checks != 30 * n:  # 3 guards x (3 chip fields + 7 personal words) per turn
        print(f'FORK-PY DIFFER n_turns={n} n_checks={checks} expected={30 * n}')
        sys.exit(1)
    if bad:
        print(f'FORK-PY DIFFER n_turns={n} n_checks={checks} mismatches={bad}')
        sys.exit(1)
    print(f'FORK-PY EQUAL n_turns={n} n_checks={checks} (export-consistent with Python)')


main(sys.argv[1])
