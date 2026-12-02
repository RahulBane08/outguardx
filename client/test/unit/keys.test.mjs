// W1 V3/X2: session-key list (ogx:sks:*), migration from ogx:sk:*, durable write + read-back, serialised creation.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet } from 'ethers';
import { createKeyStore } from '../../src/keys.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { checkOf } from '../../src/derive.js';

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

/** a derived key for PLAYER as derive.js would produce it (pk, saltSecret, check); the signature gate is tested in keys-derived.test.mjs */
const dk = (pk = '0x' + '5d'.repeat(32), saltSecret = '0x' + '5e'.repeat(32)) => ({ address: new Wallet(pk).address, pk, saltSecret, keyVersion: 1, check: checkOf({ pk, saltSecret, player: PLAYER, keyVersion: 1 }) });

test('ensure() never creates a key (scope s35: no random keys); putDerived() writes the entry + anchor and READS BOTH BACK', async () => {
  const k = mk();
  assert.deepEqual(await k.ensure(), []);
  assert.equal(k.storage.getItem(`ogx:sks:196:${PLAYER}`), null);
  const d = dk();
  const e = await k.putDerived(d);
  const raw = JSON.parse(k.storage.getItem(`ogx:sks:196:${PLAYER}`));
  assert.equal(raw.length, 1);
  assert.deepEqual({ ...raw[0], createdAt: 0 }, { address: d.address, pk: d.pk, saltSecret: d.saltSecret, check: d.check, createdAt: 0, derived: true, keyVersion: 1 });
  assert.equal(k.storage.getItem(`ogx:dk:196:${PLAYER}:v1`), d.address);
  assert.equal(e.address, d.address);
});

test('putDerived() twice keeps ONE entry for the address (same address = same pk, nothing is lost)', async () => {
  const k = mk();
  await k.putDerived(dk()); await k.putDerived(dk());
  assert.equal(k.list().length, 1);
});

test('V3: a storage whose write is lost (setItem swallows) -> storage_unavailable, no key handed out', async () => {
  const st = memoryStorage(); st.setItem = () => {};
  const k = mk({ storage: st });
  await assert.rejects(() => k.putDerived(dk()), (e) => e.code === 'storage_unavailable');
  assert.equal(k.derived(), null);
});

test('V3: a storage whose write throws -> storage_unavailable', async () => {
  const st = memoryStorage(); st.setItem = () => { throw new Error('quota'); };
  await assert.rejects(() => mk({ storage: st }).putDerived(dk()), (e) => e.code === 'storage_unavailable');
});

test('V3: a storage that reads back something else than it was given -> storage_unavailable', async () => {
  const st = memoryStorage(); const real = st.getItem; let written = false;
  st.setItem = () => { written = true; };                                          // the write is accepted but a stale value comes back
  st.getItem = (k) => (k.startsWith('ogx:sks:') ? (written ? '[{"address":"0x0","pk":"0x1"}]' : null) : real(k));
  await assert.rejects(() => mk({ storage: st }).putDerived(dk()), (e) => e.code === 'storage_unavailable');
});

test('V3: the anchor write is lost -> storage_unavailable', async () => {
  const st = memoryStorage(); const real = st.setItem.bind(st);
  st.setItem = (k, v) => { if (!k.startsWith('ogx:dk:')) real(k, v); };
  await assert.rejects(() => mk({ storage: st }).putDerived(dk()), (e) => e.code === 'storage_unavailable');
});

test('putDerived() refuses an entry that does not validate (wrong check / pk not matching the address)', async () => {
  const k = mk();
  await assert.rejects(() => k.putDerived({ ...dk(), check: '0x' + '00'.repeat(32) }), (e) => e.code === 'storage_unavailable');
  await assert.rejects(() => k.putDerived({ ...dk(), address: '0x' + '99'.repeat(20) }), (e) => e.code === 'storage_unavailable');
  assert.equal(k.list().length, 0);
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

test('two tabs storing the derived key at once under one Web Lock -> ONE entry', async () => {
  const st = memoryStorage(); const locks = fakeLocks();
  const a = mk({ storage: st, locks }); const b = mk({ storage: st, locks });
  await Promise.all([a.putDerived(dk()), b.putDerived(dk())]);
  assert.equal(a.list().length, 1);
  assert.deepEqual([...new Set(locks.names)], [`ogx:196:${PLAYER}:key`]);
});

test('a browser without Web Locks cannot store keys safely -> storage_unavailable', async () => {
  await assert.rejects(() => mk({ browser: true, locks: null }).ensure(), (e) => e.code === 'storage_unavailable');
  await assert.rejects(() => mk({ browser: true, locks: null }).putDerived(dk()), (e) => e.code === 'storage_unavailable');
});

test('current(): the key bound on chain to the ACTIVE run wins (derived or legacy); else the DERIVED key, never a legacy one', async () => {
  const st = memoryStorage(); const old = Wallet.createRandom();
  st.setItem(`ogx:sk:196:${PLAYER}`, old.privateKey);
  const k = mk({ storage: st }); await k.ensure();
  assert.equal(k.current(), null, 'a legacy key alone is never the key for a new run');
  assert.equal(k.current(old.address).address, old.address, 'the legacy key bound to the active run is used until the run ends');
  const d = dk(); await k.putDerived(d);
  assert.equal(k.current().address, d.address);
  assert.equal(k.current(old.address).address, old.address);
  assert.equal(k.current('0x' + '99'.repeat(20)).address, d.address, 'an unknown on-chain key is ignored here (the adapter refuses it)');
  assert.equal(k.isDerived(d.address), true); assert.equal(k.isDerived(old.address), false);
});

test('a derived entry whose check fails (corrupted salt secret) is IGNORED, not deleted, and the gate re-runs', async () => {
  const k = mk(); const d = dk(); await k.putDerived(d);
  const key = `ogx:sks:196:${PLAYER}`;
  const list = JSON.parse(k.storage.getItem(key)); list[0].saltSecret = '0x' + '00'.repeat(32); k.storage.setItem(key, JSON.stringify(list));
  assert.equal(k.derived(), null); assert.equal(k.current(), null); assert.equal(k.isDerived(d.address), false);
  assert.equal(k.list().length, 1, 'kept: it may hold OKB (sweep still sees it)');
  await k.putDerived(d);                                    // a passed gate refreshes it in place
  assert.equal(k.derived().address, d.address); assert.equal(k.list().length, 1);
});

test('a keyVersion 2 lookup ignores a v1 entry (a version bump makes the old key legacy)', async () => {
  const k = mk(); await k.putDerived(dk());
  assert.equal(k.derived(2), null);
  assert.equal(k.derived(1).address, dk().address);
});

test('bind(): records the run id for a key and keeps the others', async () => {
  const st = memoryStorage(); const old = Wallet.createRandom();
  st.setItem(`ogx:sk:196:${PLAYER}`, old.privateKey);
  const k = mk({ storage: st }); await k.ensure(); const d = dk(); await k.putDerived(d);
  await k.bind(d.address, 7);
  assert.equal(k.list().find((x) => x.address === d.address).boundRunId, 7);
  assert.equal(k.list().length, 2);
  assert.equal(k.derived().address, d.address, 'bind keeps the entry valid');
});
