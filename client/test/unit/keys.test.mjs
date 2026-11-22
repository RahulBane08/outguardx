// W1 V3/X2: session-key list (ogx:sks:*), migration from ogx:sk:*, durable write + read-back, serialised creation.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet } from 'ethers';
import { createKeyStore } from '../../src/keys.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';

const PLAYER = '0x' + '55'.repeat(20);
const E = (code, msg) => new GameError(code, msg || code);
const mk = (o = {}) => createKeyStore({ storage: memoryStorage(), chainId: 196, player: PLAYER, locks: null, E, now: () => 1000, ...o });

/** a Web Locks fake: exclusive, queued, records the names asked for */
function fakeLocks() {
  const names = []; const tails = new Map();
  return { names, request: (name, opts, cb) => {
    names.push(name);
    const prev = tails.get(name) || Promise.resolve();
    const run = prev.then(() => cb({ name }));
    tails.set(name, run.catch(() => {}));
    return run;
  } };
}

test('ensure() creates one key, writes the list and READS IT BACK before returning', async () => {
  const k = mk();
  const list = await k.ensure();
  assert.equal(list.length, 1);
  const raw = JSON.parse(k.storage.getItem(`ogx:sks:196:${PLAYER}`));
  assert.equal(raw[0].address, list[0].address);
  assert.equal(new Wallet(raw[0].pk).address, raw[0].address);
});

test('ensure() twice keeps the same key (never overwritten)', async () => {
  const k = mk();
  const a = await k.ensure(); const b = await k.ensure();
  assert.equal(b.length, 1); assert.equal(a[0].address, b[0].address);
});

test('V3: a storage whose write is lost (setItem swallows) -> storage_unavailable, no key handed out', async () => {
  const st = memoryStorage(); st.setItem = () => {};
  await assert.rejects(() => mk({ storage: st }).ensure(), (e) => e.code === 'storage_unavailable');
});

test('V3: a storage whose write throws -> storage_unavailable', async () => {
  const st = memoryStorage(); st.setItem = () => { throw new Error('quota'); };
  await assert.rejects(() => mk({ storage: st }).ensure(), (e) => e.code === 'storage_unavailable');
});

test('V3: a storage that reads back something else than it was given -> storage_unavailable', async () => {
  const st = memoryStorage(); const real = st.getItem; let written = false;
  st.setItem = () => { written = true; };                                          // the write is accepted but a stale value comes back
  st.getItem = (k) => (k.startsWith('ogx:sks:') ? (written ? '[{"address":"0x0","pk":"0x1"}]' : null) : real(k));
  await assert.rejects(() => mk({ storage: st }).ensure(), (e) => e.code === 'storage_unavailable');
});

test('X2: an existing ogx:sk:* key is imported into the list (same address, same pk), the old item stays', async () => {
  const st = memoryStorage(); const old = Wallet.createRandom();
  st.setItem(`ogx:sk:196:${PLAYER}`, old.privateKey);
  const k = mk({ storage: st });
  const list = await k.ensure();
  assert.equal(list.length, 1);
  assert.equal(list[0].address, old.address);
  assert.equal(list[0].pk, old.privateKey);
  assert.equal(st.getItem(`ogx:sk:196:${PLAYER}`), old.privateKey);
});

test('X2: migration is idempotent (second ensure does not duplicate)', async () => {
  const st = memoryStorage(); const old = Wallet.createRandom();
  st.setItem(`ogx:sk:196:${PLAYER}`, old.privateKey);
  const k = mk({ storage: st });
  await k.ensure(); const list = await k.ensure();
  assert.equal(list.length, 1);
});

test('two tabs creating keys at once under one Web Lock -> ONE key', async () => {
  const st = memoryStorage(); const locks = fakeLocks();
  const a = mk({ storage: st, locks }); const b = mk({ storage: st, locks });
  const [la, lb] = await Promise.all([a.ensure(), b.ensure()]);
  assert.equal(la[0].address, lb[0].address);
  assert.equal(a.list().length, 1);
  assert.deepEqual([...new Set(locks.names)], [`ogx:196:${PLAYER}:key`]);
});

test('a browser without Web Locks cannot create keys safely -> storage_unavailable', async () => {
  await assert.rejects(() => mk({ browser: true, locks: null }).ensure(), (e) => e.code === 'storage_unavailable');
});

test('current(): the key bound on chain to the ACTIVE run wins; else the newest', async () => {
  const k = mk(); await k.ensure();
  const second = await k.addKey();
  const first = k.list()[0];
  assert.equal(k.current().address, second.address);
  assert.equal(k.current(first.address).address, first.address);
  assert.equal(k.current('0x' + '99'.repeat(20)).address, second.address, 'an unknown on-chain key is ignored');
});

test('bind(): records the run id for a key and keeps the others', async () => {
  const k = mk(); await k.ensure(); const second = await k.addKey();
  await k.bind(second.address, 7);
  assert.equal(k.list().find((x) => x.address === second.address).boundRunId, 7);
  assert.equal(k.list().length, 2);
});
