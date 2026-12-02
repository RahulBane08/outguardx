// Derived session key (scope s35 §5.1): known-answer vector, determinism, signature checks, HKDF retry, commit salts + seal recovery.
// The vector was cross-checked with independent tools on 2 Dec 2026: signature = `cast wallet sign --data`, HKDF/HMAC = Python
// hmac+hashlib, address = `cast wallet address`, salt preimage + commit hash = `cast abi-encode` + `cast keccak`.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet, getBytes } from 'ethers';
import { typedData, deriveFromSig, saltFor, commitHashOf, recoverSeal, hkdf, checkOf, HKDF_SALT, NOTICE } from '../../src/derive.js';

const KERNEL = '0x519C47Aa5ca85052669a45ac0b38DFa2122f141D';
const W = new Wallet('0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318');
const CTX = { chainId: 196, kernel: KERNEL, player: W.address };
const N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n;
const KAT = {
  player: '0x2c7536E3605D9C16a7a3D7b1898e529396a65c23',
  digest: '0xd5b7f84ec9d8abefbacc57ae54159a07e20536f9bae3b555a06600dc94ba55f6',
  sig: '0x7693680ad138c0464dc833630fcd6225d034acb3930908e77b50b22c6bcd07674e1389636bbdad4c8be148c8092bd1afb5754436513b4b0d958fc0cf68eea5061c',
  address: '0xc609050D845E5F7fC1Ea933FF04FbEf5502aA721',
  pk: '0x283e8d80a407e4ccb1b93e93836d30006e3ab96a6b4bb833de736e11e2dd8d10',
  saltSecret: '0x6bfce99bc33bd6d31f8ff22f1ffe4a18e1f7cb8a46d926ef8dc14a68b23fe15d',
  check: '0xa6e7e8773db559327460a3fe74e8ee80131ea3e9dac1fb6ba66cdb211312aa80',
  // run 7, turn 3, edition 2, move 1 (R)
  salt: '0xdb143aefdcebe0a1386543e3c70ee71101d71b223640c5c025c3ae791bc6ef6d',
  h: '0x881ffbd82f7c9d508ade195d34bec240933f2e7bbd065f7c6b844ac912716460',
};
const SC = { ...CTX, runId: 7, turn: 3, editionId: 2 };
const sign = (w, o = {}) => { const td = typedData({ ...CTX, player: w.address, ...o }); return w.signTypedData(td.domain, td.types, td.message); };
const code = (c) => (e) => { assert.equal(e.code, c); return true; };
const withV = (sig, v) => sig.slice(0, 130) + v.toString(16).padStart(2, '0');

test('HKDF matches RFC 5869 test case 1', () => {
  const okm = hkdf('0x' + '0b'.repeat(22), '0x000102030405060708090a0b0c', '0xf0f1f2f3f4f5f6f7f8f9', 42);
  assert.equal(okm, '0x3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865');
});

test('known-answer vector: typed data, signature, key, salt secret, check, salt and commit hash are pinned', async () => {
  const td = typedData(CTX);
  assert.equal(W.address, KAT.player);
  assert.equal(td.digest, KAT.digest);
  assert.equal(td.message.notice, NOTICE);
  assert.deepEqual(td.domain, { name: 'Outguard X', version: '1', chainId: 196, verifyingContract: KERNEL });
  assert.equal(td.wallet.primaryType, 'GameKey');
  assert.deepEqual(td.wallet.types.EIP712Domain.map((f) => f.name), ['name', 'version', 'chainId', 'verifyingContract']);
  assert.equal(await sign(W), KAT.sig);
  const d = deriveFromSig({ sig: KAT.sig, ...CTX });
  assert.deepEqual(d, { address: KAT.address, pk: KAT.pk, saltSecret: KAT.saltSecret, keyVersion: 1, check: KAT.check });
  assert.equal(new Wallet(d.pk).address, KAT.address);
  assert.equal(HKDF_SALT, 'outguardx/derive/v1');
  const salt = saltFor(d.saltSecret, { ...SC, move: 1 });
  assert.equal(salt, KAT.salt);
  assert.equal(commitHashOf({ ...SC, move: 1, salt }), KAT.h);
});

test('info strings are frozen: lowercase addresses, decimal chainId, version prefix (checksummed input gives the same key)', () => {
  const a = deriveFromSig({ sig: KAT.sig, chainId: 196n, kernel: KERNEL.toLowerCase(), player: KAT.player.toLowerCase() });
  assert.equal(a.pk, KAT.pk);
  const ikm = KAT.sig.slice(0, 130);
  const p = KAT.player.toLowerCase(); const k = KERNEL.toLowerCase();
  assert.equal(hkdf(ikm, HKDF_SALT, `v1|session-key|196|${k}|${p}`), KAT.pk);
  assert.equal(hkdf(ikm, HKDF_SALT, `v1|commit-salt|196|${k}|${p}`), KAT.saltSecret);
  // with a FIXED ikm, every info field changes the key
  const base = `v1|session-key|196|${k}|${p}`;
  const variants = [`v2|session-key|196|${k}|${p}`, `v1|session-key|195|${k}|${p}`, `v1|session-key|196|${'0x' + '11'.repeat(20)}|${p}`,
    `v1|session-key|196|${k}|${'0x' + '22'.repeat(20)}`];
  const outs = new Set([base, ...variants].map((i) => hkdf(ikm, HKDF_SALT, i)));
  assert.equal(outs.size, 5);
});

test('same signature -> same key (x3); other player / chain / kernel / keyVersion -> other key', async () => {
  const a = [0, 1, 2].map(() => deriveFromSig({ sig: KAT.sig, ...CTX }));
  assert.deepEqual(a[0], a[1]); assert.deepEqual(a[1], a[2]);
  const other = Wallet.createRandom();
  const keys = [
    KAT.address,
    deriveFromSig({ sig: await sign(other), ...CTX, player: other.address }).address,
    deriveFromSig({ sig: await sign(W, { chainId: 1952 }), ...CTX, chainId: 1952 }).address,
    deriveFromSig({ sig: await sign(W, { kernel: '0x' + '33'.repeat(20) }), ...CTX, kernel: '0x' + '33'.repeat(20) }).address,
    deriveFromSig({ sig: await sign(W, { keyVersion: 2 }), ...CTX, keyVersion: 2 }).address,
  ];
  assert.equal(new Set(keys.map((x) => x.toLowerCase())).size, 5);
});

test('v as 0/1 or 27/28 -> same key; the high-s twin of the same signature is REFUSED', () => {
  const v = parseInt(KAT.sig.slice(130), 16);
  assert.equal(deriveFromSig({ sig: withV(KAT.sig, v - 27), ...CTX }).pk, KAT.pk);
  // high-s twin: s' = n - s, v flipped; it recovers the same signer, so only the explicit check refuses it
  const s = BigInt('0x' + KAT.sig.slice(66, 130));
  const hi = KAT.sig.slice(0, 66) + (N - s).toString(16).padStart(64, '0') + (v === 27 ? '1c' : '1b');
  // ethers 6.17 also refuses high-s inside verifyTypedData; the message pins OUR explicit check (it must not depend on the library)
  assert.throws(() => deriveFromSig({ sig: hi, ...CTX }), (e) => e.code === 'key_unsupported_wallet' && /non-canonical/.test(e.message));
});

test('signer != player -> key_unsupported_wallet; malformed signatures throw', async () => {
  const other = Wallet.createRandom();
  const td = typedData(CTX); // typed data names W.address as player, but `other` signs it
  const sig = await other.signTypedData(td.domain, td.types, td.message);
  assert.throws(() => deriveFromSig({ sig, ...CTX }), code('key_unsupported_wallet'));
  // right wallet, but the derivation is asked for another player (e.g. the account changed)
  assert.throws(() => deriveFromSig({ sig: KAT.sig, ...CTX, player: other.address }), code('key_unsupported_wallet'));
  for (const bad of [null, '', '0x', KAT.sig.slice(0, 128), KAT.sig + '00', KAT.sig.replace(/.$/, 'z'), withV(KAT.sig, 29), withV(KAT.sig, 2)]) {
    assert.throws(() => deriveFromSig({ sig: bad, ...CTX }), code('key_unsupported_wallet'), String(bad));
  }
  // r = 0 cannot recover
  assert.throws(() => deriveFromSig({ sig: '0x' + '00'.repeat(32) + KAT.sig.slice(66), ...CTX }), code('key_unsupported_wallet'));
});

test('HKDF output rejected (0 or >= n) -> retry counter, valid and deterministic; 256 rejections -> key_derive_failed', () => {
  const seen = [];
  const hook = (k, c) => { seen.push(c); return c < 2; };
  const a = deriveFromSig({ sig: KAT.sig, ...CTX, _rejectScalar: hook });
  assert.deepEqual(seen, [0, 1, 2]);
  const b = deriveFromSig({ sig: KAT.sig, ...CTX, _rejectScalar: (k, c) => c < 2 });
  assert.equal(a.pk, b.pk);
  assert.notEqual(a.pk, KAT.pk);
  const base = `v1|session-key|196|${KERNEL.toLowerCase()}|${KAT.player.toLowerCase()}`;
  assert.equal(a.pk, hkdf(KAT.sig.slice(0, 130), HKDF_SALT, `${base}|2`));
  assert.equal(new Wallet(a.pk).address, a.address);
  assert.equal(a.saltSecret, KAT.saltSecret);
  assert.throws(() => deriveFromSig({ sig: KAT.sig, ...CTX, _rejectScalar: () => true }), code('key_derive_failed'));
});

test('check covers pk, salt secret, version and player', () => {
  const base = { pk: KAT.pk, saltSecret: KAT.saltSecret, player: KAT.player };
  assert.equal(checkOf(base), KAT.check);
  const outs = [checkOf({ ...base, saltSecret: '0x' + '00'.repeat(32) }), checkOf({ ...base, pk: '0x' + '01'.repeat(32) }),
    checkOf({ ...base, keyVersion: 2 }), checkOf({ ...base, player: '0x' + '44'.repeat(20) })];
  assert.equal(new Set([KAT.check, ...outs]).size, 5);
});

test('saltFor: deterministic, 32 bytes, differs per run / turn / edition / move / player / chain / kernel', () => {
  const ss = KAT.saltSecret;
  const one = saltFor(ss, { ...SC, move: 1 });
  assert.equal(saltFor(ss, { ...SC, move: 1 }), one);
  assert.equal(getBytes(one).length, 32);
  const v = [{ runId: 8 }, { turn: 4 }, { editionId: 3 }, { move: 2 }, { player: '0x' + '44'.repeat(20) }, { chainId: 1952 }, { kernel: '0x' + '33'.repeat(20) }, { keyVersion: 2 }];
  const outs = v.map((o) => saltFor(ss, { ...SC, move: 1, ...o }));
  assert.equal(new Set([one, ...outs]).size, v.length + 1);
  assert.notEqual(saltFor('0x' + '00'.repeat(32), { ...SC, move: 1 }), one);
});

test('recoverSeal: tries the 4 move ids, matches ONLY the live commit hash', () => {
  const ss = KAT.saltSecret;
  for (const move of [0, 1, 2, 3]) {
    const salt = saltFor(ss, { ...SC, move });
    const live = commitHashOf({ ...SC, move, salt });
    assert.deepEqual(recoverSeal(ss, SC, live.toUpperCase().replace('0X', '0x')), { move, salt, h: live });
  }
  // a commit for another run / turn / edition, a random hash, zero or malformed -> null (no guessing)
  const other = commitHashOf({ ...SC, runId: 8, move: 1, salt: saltFor(ss, { ...SC, runId: 8, move: 1 }) });
  assert.equal(recoverSeal(ss, SC, other), null);
  assert.equal(recoverSeal(ss, { ...SC, turn: 4 }, KAT.h), null);
  assert.equal(recoverSeal(ss, { ...SC, editionId: 3 }, KAT.h), null);
  assert.equal(recoverSeal('0x' + '01'.repeat(32), SC, KAT.h), null);
  for (const bad of ['0x' + '00'.repeat(32), '0x1234', null, undefined]) assert.equal(recoverSeal(ss, SC, bad), null);
  // a salt not from saltFor (legacy random salt) is never recovered
  const rnd = '0x' + 'ab'.repeat(32);
  assert.equal(recoverSeal(ss, SC, commitHashOf({ ...SC, move: 1, salt: rnd })), null);
});
