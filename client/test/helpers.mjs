// Shared helpers for the stack tests (anvil fork, PUBLIC anvil test keys / throwaway keys only, no funds).
import { readFileSync } from 'node:fs';
import { JsonRpcProvider, Wallet, keccak256, toUtf8Bytes, parseEther } from 'ethers';
import { chainAdapter, memoryStorage, GameError } from '../src/index.js';
import { createLimiter, memoryCoordinator } from '../src/limiter.js';
import { MOVE_ID, dest3, ROOMS } from '../src/map.js';

export const RPC = process.env.RPC || 'http://127.0.0.1:8545';
export const STACK = JSON.parse(readFileSync(process.env.STACK_JSON, 'utf8'));
export const FORK_BLOCK = 76447400;
export const provider = new JsonRpcProvider(RPC, 196, { staticNetwork: true, batchMaxCount: 1, cacheTimeout: -1, polling: false });
export const mine = async (n = 1) => { for (let i = 0; i < n; i++) await provider.send('evm_mine', []); };
export const setBalance = (addr, wei) => provider.send('anvil_setBalance', [addr, '0x' + BigInt(wei).toString(16)]);

let counter = 0;
const seedBase = process.env.TEST_SEED || 'ogx-ca1';
/** deterministic throwaway test key (local fork only) */
export const testKey = (label) => keccak256(toUtf8Bytes(`${seedBase}:${label}:${++counter}`));

export async function newPlayer(label, { fund = true, sessionFund = false } = {}) {
  const player = new Wallet(testKey('player-' + label));
  const session = new Wallet(testKey('session-' + label));
  if (fund) await setBalance(player.address, parseEther('1000'));
  if (sessionFund) await setBalance(session.address, parseEther('10'));
  return { player, session };
}

export function adapterFor(p, extra = {}) {
  const storage = extra.storage || memoryStorage();
  return chainAdapter({
    rpcUrl: RPC, chainId: 196, kernel: STACK.kernel, brains: STACK.brains, lens: STACK.lens, bribes: STACK.bribes,
    editionId: 1, playerKey: p.player.privateKey, sessionKeyPk: p.session.privateKey, storage, deployBlock: FORK_BLOCK,
    // TEST-ONLY: anvil's eth_gasPrice includes its 1 gwei default tip (~50x live X Layer), which trips the 0.5 OKB production top-up cap
    maxFundWei: 10n ** 20n,
    devMine: mine, pollMs: 50, allowFastPoll: true /* TEST-ONLY: local anvil; real configs are floored to 1000 ms */, receiptTimeoutMs: 20_000, owner: 'tab-' + Math.random().toString(36).slice(2), ...(extra.provider ? { unlimitedProvider: true } : {}),
    // TEST-ONLY: local anvil, the public RPC cap does not apply (without this the adapter shares the production 6 req/s limiter)
    limiter: createLimiter({ coordinator: memoryCoordinator({ rate: 10_000 }) }), ...extra,
  });
}

// seeded PRNG (mulberry32) so runs are repeatable
export function rng(seed) { let a = seed >>> 0; return () => { a |= 0; a = (a + 0x6d2b79f5) | 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
export const randSalt = (r) => '0x' + Array.from({ length: 32 }, () => Math.floor(r() * 256).toString(16).padStart(2, '0')).join('');

// DIST table parsed from the contract source (same one smoke.sh uses): distance between rooms over the guard graph
import { readFileSync as rf } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const here = path.dirname(fileURLToPath(import.meta.url));
const rulesSrc = rf(path.join(process.env.CONTRACTS_DIR || path.resolve(here, '../../contracts'), 'src/OutguardRules.sol'), 'utf8');
export const DIST_HEX = /DIST =\s*hex"([0-9a-f]+)"/.exec(rulesSrc)[1];
export const MOVES_HEX = /MOVES = 0x([0-9a-f]+);/.exec(rulesSrc)[1];
export const dist = (target, x) => parseInt(DIST_HEX.substr(2 * (target * 10 + x), 2), 16);

// player distance (directed, moves A R S H) to the nearest exit, from the adapter's door table
import { dest as doorDest } from '../src/map.js';
const PDIST = (() => { const d = Array(10).fill(99); d[8] = d[9] = 0; for (let k = 0; k < 12; k++) for (let r = 0; r < 8; r++) for (const m of ['A', 'R', 'S']) { const x = doorDest(r, m); if (x !== null) d[r] = Math.min(d[r], 1 + d[x]); } return d; })();

/** policy: aggressive = walk toward the nearest guard (gets caught); cautious = keep away from guards, then progress to the exit; random = seeded random legal move */
export function pickMove(B, r, policy = 'random') {
  if (policy === 'random') return B.legal[Math.floor(r() * B.legal.length)].move;
  if (policy === 'cautious') {
    let best = null;
    for (const m of B.legal) {
      const gd = Math.min(...B.pos.map((p) => dist(p, m.dest)));
      const score = [gd >= 2 ? 1 : gd, -PDIST[m.dest]];
      if (!best || score[0] > best.s[0] || (score[0] === best.s[0] && score[1] > best.s[1])) best = { s: score, m: m.move };
    }
    return best.m;
  }
  let best = 99, bm = B.legal[0].move;
  for (const m of B.legal) {
    let sc = 99;
    for (const p of B.pos) if (p <= 9) sc = Math.min(sc, dist(p, m.dest));
    if (sc < best) { best = sc; bm = m.move; }
  }
  return bm;
}

export async function playTurn(adapter, who, B, mv, r) {
  const salt = randSalt(r);
  const h = await adapter.commitHash(who, B.runId, B.turn, mv, salt);
  const c = await adapter.commit(who, h);
  const thinks = [];
  for (const g of [0, 1, 2]) thinks.push(await adapter.think(who, g));          // the UI calls these; the adapter makes them idempotent
  const res = await adapter.reveal(who, mv, salt);
  return { salt, h, c, thinks, res };
}

export { GameError, Wallet, ROOMS, MOVE_ID, dest3, parseEther };

// ---------------------------------------------------------------- schema check against the golden shapes captured from ui_fake_server.py
export const GOLDEN = JSON.parse(readFileSync(path.join(here, 'shapes.golden.json'), 'utf8'));
// the fake keeps career.best = the final turn count of the best escape (ui_fake_server.career); the golden capture had no escape yet
GOLDEN['career.best'] = ['null', 'number'];
const typeOf = (x) => (x === null ? 'null' : Array.isArray(x) ? 'array' : typeof x === 'object' ? 'object' : typeof x);
/**
 * Compare `value` (a chain-adapter response) with GOLDEN[rootName] (the fake server's shape, union of types per path, captured from real fake runs).
 *  - every path of value must be known to the golden, with an allowed type (no invented fields);
 *  - every fixed golden path (no array element / digit key in it) must be present, unless it sits under a null;
 *  - a path may be null where the golden says non-null ONLY if it is listed in `unavailable` (paths relative to the root, e.g. 'event.swap').
 * Returns a list of problems (empty = match).
 */
export function checkShape(rootName, value, { unavailable = [], allowExtra = false } = {}) {
  const errs = [];
  const gold = new Map(Object.entries(GOLDEN).filter(([k]) => k === rootName || k.startsWith(rootName + '.') || k.startsWith(rootName + '[')));
  const rel = (p) => p.slice(rootName.length + 1);
  const listed = (p) => unavailable.some((u) => rel(p) === u || rel(p).startsWith(u + '.') || rel(p).startsWith(u + '['));
  const present = new Set(), nulls = new Set();
  const walk = (x, p) => {
    const t = typeOf(x);
    present.add(p);
    const g = gold.get(p);
    if (!g) { if (!allowExtra) errs.push(`extra path ${p} (${t})`); return; }
    if (x === 'unavailable' || x === 'not_applicable') { nulls.add(p); if (!listed(p)) errs.push(`path ${p}: marker ${x} but not listed`); return; }   // C5 explicit markers: listed in unavailable (callers add notApplicable too)
    if (t === 'null') { nulls.add(p); if (!g.includes('null') && !listed(p)) errs.push(`path ${p}: null but not listed unavailable`); return; }
    if (!g.includes(t)) { errs.push(`path ${p}: type ${t} not in [${g}]`); return; }
    if (t === 'array') x.forEach((v) => walk(v, p + '[]'));
    else if (t === 'object') for (const [k, v] of Object.entries(x)) walk(v, p + '.' + (/^\d+$/.test(k) ? '*' : k));
  };
  walk(value, rootName);
  for (const k of gold.keys()) {
    if (present.has(k) || k.includes('[]') || k.includes('.*')) continue;
    let under = false;
    for (const n of nulls) if (k.startsWith(n + '.') || k.startsWith(n + '[')) under = true;
    if (!under) errs.push(`missing path ${k}`);
  }
  return errs;
}
