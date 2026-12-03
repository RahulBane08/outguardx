// Derived session key (option A, scope runs/s35/derived-key-scope.md §3). Pure functions, no I/O.
//   The wallet signs fixed EIP-712 typed data; r || s of that signature is the input key material. HKDF-SHA256 turns it into the
//   session key and a commit-salt secret. Same wallet + same typed data = same key on any browser (for wallets that sign deterministically).
//   The signature is a CREDENTIAL (it rebuilds the key): never store, log or send it.
import { verifyTypedData, TypedDataEncoder, computeHmac, keccak256, concat, getBytes, toUtf8Bytes, hexlify, AbiCoder, Wallet } from 'ethers';

export const KEY_VERSION = 1;
export const NOTICE = 'Create my Outguard X game key. Sign only on 5-2-423.tapekit.org. This key plays my moves and holds a little gas. It cannot move funds from this wallet.';
export const HKDF_SALT = 'outguardx/derive/v1';
export const MOVE_IDS = [0, 1, 2, 3];
const N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n;
const HALF_N = N >> 1n;
const MAX_COUNTER = 255;
const coder = AbiCoder.defaultAbiCoder();
const lc = (a) => String(a).toLowerCase();
const defaultE = (code, message) => Object.assign(new Error(message || code), { code });

const TYPES = { GameKey: [{ name: 'notice', type: 'string' }, { name: 'player', type: 'address' }, { name: 'keyVersion', type: 'uint32' }] };
const DOMAIN_TYPE = [{ name: 'name', type: 'string' }, { name: 'version', type: 'string' }, { name: 'chainId', type: 'uint256' }, { name: 'verifyingContract', type: 'address' }];

/** the typed data the wallet signs. `wallet` is the eth_signTypedData_v4 payload (with EIP712Domain); domain/types/message feed ethers. */
export function typedData({ chainId, kernel, player, keyVersion = KEY_VERSION }) {
  const domain = { name: 'Outguard X', version: '1', chainId: Number(chainId), verifyingContract: kernel };
  const message = { notice: NOTICE, player, keyVersion: Number(keyVersion) };
  const wallet = { types: { EIP712Domain: DOMAIN_TYPE, ...TYPES }, primaryType: 'GameKey', domain, message };
  return { domain, types: TYPES, primaryType: 'GameKey', message, wallet, digest: TypedDataEncoder.hash(domain, TYPES, message) };
}

/** RFC 5869 HKDF-SHA256 (extract + expand), L <= 255 * 32 bytes. salt/ikm/info: bytes or hex; returns 0x-hex. */
export function hkdf(ikm, salt, info, length = 32) {
  const b = (x) => (typeof x === 'string' && !x.startsWith('0x') ? toUtf8Bytes(x) : getBytes(x));
  const prk = computeHmac('sha256', b(salt), b(ikm));
  const out = []; let t = new Uint8Array(0); let got = 0;
  for (let i = 1; got < length; i++) {
    t = getBytes(computeHmac('sha256', prk, concat([t, b(info), new Uint8Array([i])])));
    out.push(t); got += t.length;
  }
  return hexlify(concat(out)).slice(0, 2 + length * 2);
}

const infoOf = (label, { chainId, kernel, player, keyVersion }) => `v${Number(keyVersion)}|${label}|${BigInt(chainId).toString(10)}|${lc(kernel)}|${lc(player)}`;

/** split a 65-byte signature; refuses anything else. v 0/1 or 27/28 accepted (normalised to 27/28). */
function splitSig(sig, E) {
  if (typeof sig !== 'string' || !/^0x[0-9a-fA-F]{130}$/.test(sig)) throw E('key_unsupported_wallet', 'The wallet returned a signature we cannot use.');
  const r = '0x' + sig.slice(2, 66); const s = '0x' + sig.slice(66, 130); let v = parseInt(sig.slice(130, 132), 16);
  if (v === 0 || v === 1) v += 27;
  if (v !== 27 && v !== 28) throw E('key_unsupported_wallet', 'The wallet returned a signature we cannot use.');
  return { r, s, v };
}

/** check = keccak256(pk ‖ saltSecret ‖ "v<keyVersion>" ‖ player(20 bytes)); proves a cached entry was written whole for this player */
export function checkOf({ pk, saltSecret, player, keyVersion = KEY_VERSION }) {
  return keccak256(concat([getBytes(pk), getBytes(saltSecret), toUtf8Bytes(`v${Number(keyVersion)}`), getBytes(lc(player))]));
}

/**
 * Signature -> { address, pk, saltSecret, keyVersion, check }. Throws key_unsupported_wallet when the signer is not `player`
 * (also ERC-1271 wallets), the signature is malformed or high-s; key_derive_failed after 255 rejected scalars (never expected).
 * `_rejectScalar(k, counter)` is a TEST HOOK only (forces the retry path).
 */
export function deriveFromSig({ sig, chainId, kernel, player, keyVersion = KEY_VERSION, E = defaultE, _rejectScalar = null }) {
  const { r, s, v } = splitSig(sig, E);
  // "s is in the upper half of the curve order" -> a malleable twin of some signature: refuse, never derive from it
  if (BigInt(s) > HALF_N) throw E('key_unsupported_wallet', 'The wallet returned a non-canonical signature.');
  const td = typedData({ chainId, kernel, player, keyVersion });
  let signer;
  try { signer = verifyTypedData(td.domain, td.types, td.message, { r, s, v }); } catch { throw E('key_unsupported_wallet', 'The wallet signature could not be checked.'); }
  // "the recovered signer is not the player" -> not an EOA signature of this player (smart wallet, wrong account): refuse
  if (lc(signer) !== lc(player)) throw E('key_unsupported_wallet', 'The signature does not come from this wallet account.');
  const ikm = concat([r, s]);
  const p = { chainId, kernel, player, keyVersion };
  const base = infoOf('session-key', p);
  let pk = null;
  for (let c = 0; c <= MAX_COUNTER; c++) {
    const k = hkdf(ikm, HKDF_SALT, c === 0 ? base : `${base}|${c}`);
    const kn = BigInt(k);
    // "the scalar is a valid secp256k1 private key (0 < k < n)" -> use it; else try the next counter
    if (kn > 0n && kn < N && !(_rejectScalar && _rejectScalar(k, c))) { pk = k; break; }
  }
  if (!pk) throw E('key_derive_failed', 'The game key could not be derived.');
  const saltSecret = hkdf(ikm, HKDF_SALT, infoOf('commit-salt', p));
  const address = new Wallet(pk).address;
  return { address, pk, saltSecret, keyVersion: Number(keyVersion), check: checkOf({ pk, saltSecret, player, keyVersion }) };
}

/** commit salt = HMAC-SHA256(saltSecret, abi.encode("v<ver>", chainId, kernel, player, runId, turn, editionId, move)) */
export function saltFor(saltSecret, { chainId, kernel, player, runId, turn, editionId, move, keyVersion = KEY_VERSION }) {
  const pre = coder.encode(['string', 'uint256', 'address', 'address', 'uint32', 'uint8', 'uint16', 'uint8'],
    [`v${Number(keyVersion)}`, chainId, kernel, player, runId, turn, editionId, move]);
  return computeHmac('sha256', getBytes(saltSecret), pre);
}

/** the Kernel's commit hash: keccak256(abi.encode(player, runId, turn, move, salt, chainid, kernel, editionId)) */
export function commitHashOf({ player, runId, turn, move, salt, chainId, kernel, editionId }) {
  return keccak256(coder.encode(['address', 'uint32', 'uint8', 'uint8', 'bytes32', 'uint256', 'address', 'uint16'],
    [player, runId, turn, move, salt, chainId, kernel, editionId]));
}

/** lost seal: try the 4 move ids; only an EXACT match with the live on-chain commit hash counts. -> { move, salt, h } or null */
export function recoverSeal(saltSecret, ctx, liveHash) {
  if (typeof liveHash !== 'string' || !/^0x[0-9a-fA-F]{64}$/.test(liveHash) || /^0x0{64}$/.test(liveHash)) return null;
  for (const move of MOVE_IDS) {
    const salt = saltFor(saltSecret, { ...ctx, move });
    const h = commitHashOf({ ...ctx, move, salt });
    if (lc(h) === lc(liveHash)) return { move, salt, h: lc(h) };
  }
  return null;
}
