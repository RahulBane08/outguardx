// shared rig for the adapter-level wallet tests (fake wallet + fake chain + mock Kernel/Lens reads)
import { Interface, ZeroAddress, Wallet } from 'ethers';
import { _chainAdapterForTests } from '../../src/index.js';
import { ABI, ERRORS_ABI } from '../../src/abi.generated.js';
import { memoryStorage } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';
import { checkOf } from '../../src/derive.js';

export const kIface = new Interface(ABI.Kernel), bribesIface = new Interface(ABI.Bribes), errIface = new Interface(ERRORS_ABI);
export const BRIBES = '0x' + '88'.repeat(20);
export const lc = (a) => String(a).toLowerCase();
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export const code = (c) => (e) => e.code === c;

/** a VALID derived-key cache entry for `player` (scope s35 §3.4) = "this device unlocked the game key before": the adapter uses it with zero prompts.
 *  The rig's player 0x55.. has no private key, so this is the only way to give it a derived key; the signature gate itself is tested in keys-derived.test.mjs. */
export const DERIVED_PK = '0x' + '5d'.repeat(32), DERIVED_SALT_SECRET = '0x' + '5e'.repeat(32);
export function seedDerived(storage, player = ADDR.player, pk = DERIVED_PK, saltSecret = DERIVED_SALT_SECRET) {
  const address = new Wallet(pk).address;
  const entry = { address, pk, saltSecret, check: checkOf({ pk, saltSecret, player: lc(player), keyVersion: 1 }), createdAt: 1, derived: true, keyVersion: 1 };
  const k = `ogx:sks:196:${lc(player)}`;
  const list = JSON.parse(storage.getItem(k) || '[]'); list.push(entry);
  storage.setItem(k, JSON.stringify(list));
  storage.setItem(`ogx:dk:196:${lc(player)}:v1`, address);
  return entry;
}

export function rig(o = {}) {
  const chain = fakeChain({ head: 1000, finalized: 900 });
  const eip = fakeWallet({ chain, account: o.account || ADDR.player });
  const st = { runId: 0, status: 0, started: false, rescueRunId: 0, rescuePrice: 0n, sessionKey: ZeroAddress, revertFrom: null, raw: [], catches: 0, committed: false };
  const p = mockChain({ head: 1000, handlers: {
    engine: () => [ADDR.engine],
    playerView: (out) => { out[0].run.runId = st.runId; out[0].run.status = st.status; out[0].run.started = st.started; out[0].rescueRunId = st.rescueRunId; out[0].rescuePrice = st.rescuePrice; out[0].sessionKey = st.sessionKey; out[0].keyExpiry = st.keyExpiry ?? 0; out[0].run.catches = st.catches; out[0].run.committed = st.committed; out[0].run.turn = st.turn ?? 0; out[0].run.commitBlock = st.commitBlock ?? 0; out[0].commitHash = st.commitHash ?? out[0].commitHash; out[0].editionId = st.editionId ?? 0; return out; },
    runEdition: () => [st.editionId ?? 0],
  } });
  const realCall = p.call;
  p.call = async (tx) => {
    if (st.revertFrom && lc(tx.from) === lc(st.revertFrom.from)) throw Object.assign(new Error('revert'), { data: errIface.encodeErrorResult(st.revertFrom.name, []) });
    if (st.revertAll) throw Object.assign(new Error('revert'), { data: errIface.encodeErrorResult(st.revertAll, []) });
    if (lc(tx.to) === lc(BRIBES)) return tx.data.startsWith(bribesIface.getFunction('basePrice').selector) ? bribesIface.encodeFunctionResult('basePrice', [st.basePrice ?? 100n]) : '0x';
    return realCall(tx);
  };
  p.getBlockNumber = async () => chain.head;
  p.send = async (m, params) => { if (m === 'eth_sendRawTransaction') { st.raw.push(params[0]); throw new Error('probe stops at broadcast'); } return chain.send(m, params); };
  eip.logs = (tx) => {
    if (lc(tx.to) !== lc(ADDR.kernel)) return [];
    if (tx.data.startsWith(kIface.getFunction('setSessionKey').selector)) {
      const [key, expiry, runId] = kIface.decodeFunctionData('setSessionKey', tx.data);
      st.sessionKey = key;
      st.keyExpiry = expiry;
      const event = kIface.encodeEventLog('SessionKeySet', [ADDR.player, key, expiry, runId]);
      return [{ address: ADDR.kernel, topics: event.topics, data: event.data }];
    }
    if (!tx.data.startsWith(kIface.getFunction('startRun(address,uint40,uint16,uint8,uint32)').selector)) return [];
    const args = kIface.decodeFunctionData('startRun(address,uint40,uint16,uint8,uint32)', tx.data);
    st.runId = 1; st.started = true; st.sessionKey = args[0];
    const a = kIface.encodeEventLog('RunStarted', [ADDR.player, 1, args[0], args[1]]); const b = kIface.encodeEventLog('RunMode', [ADDR.player, 1, args[3]]);
    return [{ address: ADDR.kernel, topics: a.topics, data: a.data }, { address: ADDR.kernel, topics: b.topics, data: b.data }];
  };
  const storage = o.storage || memoryStorage();
  if (o.derived !== false) seedDerived(storage);
  const a = _chainAdapterForTests(cfg(p, { player: undefined, walletProvider: eip, storage, bribes: BRIBES, autoPrep: false, receiptTimeoutMs: 100, pollMs: 5, allowFastPoll: true, walletTimeoutMs: 60, maxFeeCeilingWei: 10n ** 12n /* TEST-ONLY: these rigs price gas at 1-2 gwei to test fee logic; the 0.5 gwei ceiling has its own tests */, ...(o.cfg || {}) }), { allowVolatileStorage: true });
  return { chain, eip, st, p, a, storage };
}
export const keyOf = (r) => r.a._identity().sessionKey;
export const fundKey = (r, wei = 10n ** 18n) => r.chain.balances.set(lc(keyOf(r)), wei);

