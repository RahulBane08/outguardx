// C3b (Codex r44/r45): F2 injected provider needs the unlimitedProvider flag; F3 oversized batch rejected before reservation; F4 stateBlock on finishReveal.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Interface, Wallet, Network, JsonRpcProvider } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { LimitedProvider } from '../../src/provider.js';
import { ABI, ERRORS_ABI } from '../../src/abi.generated.js';
import { memoryStorage, TxLedger } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

// ------------------------------------------------------------------ F2
test('F2: an injected config.provider without unlimitedProvider === true is rejected (GameError wrong_chain, the existing config code)', () => {
  for (const flag of [undefined, false, 1, 'true']) {
    assert.throws(() => chainAdapter(cfg(mockChain(), { unlimitedProvider: flag })), (e) => e.name === 'GameError' && e.code === 'wrong_chain', `flag ${String(flag)}`);
  }
});
test('F2: unlimitedProvider === true accepts the injected provider', async () => {
  const p = mockChain({ head: 77 });
  const a = chainAdapter(cfg(p, { unlimitedProvider: true }));
  assert.equal((await a.career()).block, 77);
});

// ------------------------------------------------------------------ F3
test('F3: a batch of 6 is accepted (6 reservations); a batch of 7 is rejected with zero transport calls and zero reservations', async () => {
  const sent = []; const reservations = [];
  const limiter = { run: async (fn, cost) => { reservations.push(cost); return fn(); } };
  const lp = new LimitedProvider('http://mock.invalid', Network.from(196), { staticNetwork: Network.from(196), batchMaxCount: 1 }, limiter);
  lp.destroy();
  // stand in for the transport BELOW the limiter (JsonRpcProvider._send), restored afterwards
  const saved = JsonRpcProvider.prototype._send;
  JsonRpcProvider.prototype._send = async (payload) => { sent.push(payload); return (Array.isArray(payload) ? payload : [payload]).map((x) => ({ id: x.id, result: '0x1' })); };
  const mk = (n) => Array.from({ length: n }, (_, i) => ({ jsonrpc: '2.0', id: i + 1, method: 'eth_blockNumber', params: [] }));
  try {
    const ok = await lp._send(mk(6));
    assert.equal(ok.length, 6); assert.equal(sent.length, 1); assert.deepEqual(reservations, [6]);
    sent.length = 0; reservations.length = 0;
    await assert.rejects(lp._send(mk(7)), /batch of 7 exceeds the 6 requests\/s budget/);
    assert.equal(sent.length, 0, 'nothing dispatched'); assert.equal(reservations.length, 0, 'nothing reserved');
  } finally { JsonRpcProvider.prototype._send = saved; }
});

// ------------------------------------------------------------------ F4
const kIface = new Interface(ABI.Kernel);
function revealSetup({ playerStatus = 0, headBump = true, failAfter = null, offered = false, briefing = null } = {}) {
  const BLOCK = 1000;
  const storage = memoryStorage();
  const sk = Wallet.createRandom();
  let views = 0;
  const p = mockChain({
    head: BLOCK,
    handlers: {
      engine: () => [ADDR.engine],
      ...(briefing ? { briefing } : {}),
      playerView: (out) => {
        views++;                                   // 1 = pre (block-1), 2 = post (block), 3 = readState() at head, 4 = readState() after prep
        if (views === 3 && headBump) p.st.head = BLOCK + 1;
        if (failAfter && views >= failAfter) throw new Error('rpc down');
        out[0].run.runId = 1; out[0].run.status = playerStatus; out[0].pendingUntil = BLOCK + 50;
        if (offered) out[0].run.catches = views;   // a field that differs per read: shows WHICH read a returned view came from
        return out;
      },
    },
  });
  const log = kIface.encodeEventLog('TurnResolved', [ADDR.player, 1, 3, 0, playerStatus, 2, 0, 0, 123n]);
  const logs = [{ address: ADDR.kernel, topics: log.topics, data: log.data }];
  if (offered) { const ro = kIface.encodeEventLog('RescueOffered', kIface.getEvent('RescueOffered').inputs.map((i) => (i.type === 'address' ? ADDR.player : 1))); logs.unshift({ address: ADDR.kernel, topics: ro.topics, data: ro.data }); }
  p.getTransactionReceipt = async () => ({ blockNumber: BLOCK, status: 1, gasUsed: 1n, logs });
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage, sessionKeyPk: sk.privateKey, autoPrep: false }));
  const salt = '0x' + '5a'.repeat(32);
  new TxLedger(storage, 196, ADDR.kernel, sk.address).upsert({ seq: 1, nonce: 0, key: `reveal|${salt}`, kind: 'reveal', state: 'mined', hash: '0x' + 'ab'.repeat(32), hashes: [], receipt: { status: 1, blockNumber: BLOCK, gasUsed: '1' } });
  const viewBlocks = () => p.calls.filter((x) => x.name === 'playerView').map((x) => x.blockTag);
  return { a, p, salt, BLOCK, viewBlocks };
}

test('F4: head advances after prep -> stateBlock > tx.block and equals the block the returned run was read at', async () => {
  const { a, salt, BLOCK, viewBlocks } = revealSetup();
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.tx.block, BLOCK);
  assert.equal(out.stateBlock, BLOCK + 1);
  assert.ok(out.stateBlock > out.tx.block);
  assert.deepEqual(viewBlocks(), [BLOCK - 1, BLOCK, BLOCK, BLOCK + 1]);
  assert.equal(out.stateBlock, viewBlocks().at(-1), 'the last (returned) read is the pinned stateBlock');
  assert.equal(out.run.runId, 1);
});

test('prep (playtest 1 Dec): next-turn prep reports a failure but the guards ARE ready on chain -> the briefing is still returned (no "still preparing" stall)', async () => {
  const { a, salt } = revealSetup({ headBump: false });          // autoPrep off: prep returns ok:false (skipped), the Lens briefing is ready
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.prep.ok, false);
  assert.ok(out.briefing && typeof out.briefing === 'object', 'briefing read although prep failed');
  assert.equal(out.run.status, 'active');
});
test('prep: guards NOT ready on chain (Lens reverts NotReady) -> briefing null, the UI offers Prepare guards', async () => {
  const errs = new Interface(ERRORS_ABI);
  const { a, salt } = revealSetup({ headBump: false, briefing: () => { throw Object.assign(new Error('revert'), { data: errs.encodeErrorResult('NotReady', [3]) }); } });
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.briefing, null);
  assert.equal(out.run.status, 'active');
});
test('F4: no head movement -> stateBlock equals tx.block (it is the read block, not tx.block by construction)', async () => {
  const { a, salt, BLOCK } = revealSetup({ headBump: false });
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.stateBlock, BLOCK);
});

test('F4: rescue-pending path: the countdown uses the same stateBlock', async () => {
  const { a, p, salt, BLOCK, viewBlocks } = revealSetup({ playerStatus: 4, headBump: false });
  p.st.head = BLOCK + 7;                                 // head already past the reveal block when the state is read
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.run.status, 'rescue_pending');
  assert.equal(out.stateBlock, BLOCK + 7);
  assert.equal(viewBlocks().at(-1), BLOCK + 7);
  assert.equal(out.rescue.blocksLeft, (BLOCK + 50) - out.stateBlock);      // 1050 - 1007 = 43
  assert.equal(out.rescue.blocksLeft, 43);
});

test('F4: decode failure (state read fails) carries NO stateBlock: no state of that block is in the response', async () => {
  const { a, salt } = revealSetup({ failAfter: 3 });
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.ok(out.decodeError);
  assert.equal(out.run, null);
  assert.equal('stateBlock' in out, false);
});

test('F4 (Codex r50): an old rescue-offer reveal replayed after payment (run ACTIVE again, head moves during prep) -> rescue is built from the SAME final read as run + stateBlock', async () => {
  const { a, salt, BLOCK, viewBlocks } = revealSetup({ playerStatus: 0, headBump: true, offered: true });
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.run.status, 'active');
  assert.equal(out.stateBlock, BLOCK + 1);
  assert.equal(viewBlocks().at(-1), BLOCK + 1);
  assert.ok(out.rescue, 'the offer of this reveal is still reported');
  assert.equal(out.rescue.catches, out.run.catches, 'rescue and run come from one read');
  assert.equal(out.rescue.catches, 4, 'the 4th playerView = the final readState after prep');
});
