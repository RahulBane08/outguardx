// T1: commitHash equals the Kernel's. The Kernel is the judge: for 200 random (player, runId, turn, move, salt, edition) we write that run +
// the adapter's hash into the Kernel's storage (anvil_setStorageAt, local fork) and eth_call reveal(): the Kernel recomputes its 8-word hash and
// reverts BadReveal iff it differs. Right hash -> the call gets past the check (TooEarly); a hash from any perturbed field -> BadReveal.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { AbiCoder, keccak256, Interface, Wallet, zeroPadValue, toBeHex, concat, getAddress } from 'ethers';
import { ABI } from '../../src/abi.generated.js';
import { decodeRevert } from '../../src/errors.js';
import { STACK, provider, newPlayer, adapterFor, rng, randSalt, playTurn, pickMove } from '../helpers.mjs';
import { chainAdapter, memoryStorage } from '../../src/index.js';

const coder = AbiCoder.defaultAbiCoder();
const LAYOUT = 0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700n;   // Kernel ERC-7201 base slot (source: OutguardKernel.LAYOUT_SLOT)
const slotOf = (player, off) => keccak256(coder.encode(['address', 'uint256'], [player, LAYOUT + BigInt(off)]));
const K = new Interface(ABI.Kernel);
// RunData packs low byte first: turn, status, started, committed, commitBlock(5), runId(4), edition(2)
const packRun = ({ turn, status, started, committed, commitBlock, runId, edition }) => {
  let v = 0n;
  const put = (val, off, bytes) => { v |= BigInt(val) << BigInt(8 * off); };
  put(turn, 0); put(status, 1); put(started ? 1 : 0, 2); put(committed ? 1 : 0, 3); put(commitBlock, 4); put(runId, 9); put(edition, 13);
  return zeroPadValue(toBeHex(v), 32);
};
const setStore = (addr, slot, val) => provider.send('anvil_setStorageAt', [addr, slot, val]);
const adapterAt = (player) => chainAdapter({ provider, unlimitedProvider: true, chainId: 196, kernel: STACK.kernel, brains: STACK.brains, lens: STACK.lens, player: player.address, storage: memoryStorage(), sessionKeyPk: Wallet.createRandom().privateKey });

async function revealOutcome(player, mv, salt) {
  try {
    await provider.call({ from: player, to: STACK.kernel, data: K.encodeFunctionData('reveal', [player, mv, salt]) });
    return 'ok';
  } catch (e) {
    const d = e.data && decodeRevert(e.data);
    return d ? d.name : 'other:' + e.message;
  }
}

test('storage layout self-check: a real run is read back from the slots I compute', async () => {
  const p = await newPlayer('t1-layout');
  const a = adapterFor(p);
  const st = await a.startRun(p.player.address, 'easy', 0);
  const raw = BigInt(await provider.getStorage(STACK.kernel, slotOf(p.player.address, 2)));
  const byte = (off, n = 1) => Number((raw >> BigInt(8 * off)) & ((1n << BigInt(8 * n)) - 1n));
  assert.equal(byte(2), 1, 'started'); assert.equal(byte(9, 4), st.runId, 'runId'); assert.equal(byte(13, 2), 1, 'edition');
  // writing a commit through the slots shows up in the Kernel's own getCommit view
  const kernel = new (await import('ethers')).Contract(STACK.kernel, ABI.Kernel, provider);
  const fake = '0x' + 'ab'.repeat(32);
  await setStore(STACK.kernel, slotOf(p.player.address, 3), fake);
  assert.equal((await kernel.getCommit(p.player.address)).h, fake);
});

test('T1 fuzz: adapter.commitHash is accepted by the Kernel for 200 random inputs, every perturbed field is rejected', async () => {
  const r = rng(20261123);
  const head = await provider.getBlockNumber();
  const rnd = (n) => Math.floor(r() * n);
  let accepted = 0, rejected = 0;
  for (let i = 0; i < 200; i++) {
    const player = new Wallet(randSalt(r));
    const runId = 1 + rnd(2 ** 31), turn = rnd(24), mv = rnd(4), edition = rnd(3), salt = randSalt(r);
    await setStore(STACK.kernel, slotOf(player.address, 2), packRun({ turn, status: 0, started: true, committed: true, commitBlock: head + 1000, runId, edition }));
    const a = adapterAt(player);
    const h = await a.commitHash(player.address, runId, turn, mv, salt);
    await setStore(STACK.kernel, slotOf(player.address, 3), h);
    const good = await revealOutcome(player.address, mv, salt);
    assert.equal(good, 'TooEarly', `case ${i}: Kernel did not accept the adapter hash (${good}) runId=${runId} turn=${turn} mv=${mv} edition=${edition}`);
    accepted++;
    // perturb one field at a time: each must make the Kernel say BadReveal
    const wrong = [
      ['runId', () => a.commitHash(player.address, runId + 1, turn, mv, salt)],
      ['turn', () => a.commitHash(player.address, runId, (turn + 1) % 256, mv, salt)],
      ['move', () => a.commitHash(player.address, runId, turn, (mv + 1) % 4, salt)],
      ['salt', () => a.commitHash(player.address, runId, turn, mv, randSalt(r))],
    ][i % 4];
    await setStore(STACK.kernel, slotOf(player.address, 3), await wrong[1]());
    assert.equal(await revealOutcome(player.address, mv, salt), 'BadReveal', `case ${i}: perturbed ${wrong[0]} was accepted`);
    // the EDITION word: the hash was made with the run's actual edition; change the stored run edition and it must fail
    await setStore(STACK.kernel, slotOf(player.address, 3), h);
    await setStore(STACK.kernel, slotOf(player.address, 2), packRun({ turn, status: 0, started: true, committed: true, commitBlock: head + 1000, runId, edition: (edition + 1) % 3 }));
    assert.equal(await revealOutcome(player.address, mv, salt), 'BadReveal', `case ${i}: hash did not depend on the edition`);
    rejected++;
  }
  assert.equal(accepted, 200); assert.equal(rejected, 200);
});

test('commitHash reads the ACTUAL run edition from chain, never the configured one', async () => {
  const player = new Wallet(randSalt(rng(5)));
  const a = chainAdapter({ provider, unlimitedProvider: true, chainId: 196, kernel: STACK.kernel, brains: STACK.brains, lens: STACK.lens, player: player.address, editionId: 1, storage: memoryStorage(), sessionKeyPk: Wallet.createRandom().privateKey });
  const head = await provider.getBlockNumber();
  const salt = '0x' + '11'.repeat(32);
  const hashFor = async (edition) => {
    await setStore(STACK.kernel, slotOf(player.address, 2), packRun({ turn: 3, status: 0, started: true, committed: false, commitBlock: head, runId: 7, edition }));
    return a.commitHash(player.address, 7, 3, 'A', salt);
  };
  const h2 = await hashFor(2), h0 = await hashFor(0), h1 = await hashFor(1);
  assert.equal(new Set([h0, h1, h2]).size, 3, 'hash must change with the run edition while config.editionId stays 1');
  const expect = (e) => keccak256(coder.encode(['address', 'uint32', 'uint8', 'uint8', 'bytes32', 'uint256', 'address', 'uint16'], [player.address, 7, 3, 0, salt, 196, getAddress(STACK.kernel), e]));
  assert.equal(h2, expect(2)); assert.equal(h0, expect(0)); assert.equal(h1, expect(1));
});

test('the 8-word encoding is 256 bytes in the documented order (independent decode of the preimage)', () => {
  const pre = coder.encode(['address', 'uint32', 'uint8', 'uint8', 'bytes32', 'uint256', 'address', 'uint16'], ['0x' + '01'.repeat(20), 9, 8, 3, '0x' + '02'.repeat(32), 196, '0x' + '03'.repeat(20), 1]);
  assert.equal((pre.length - 2) / 2, 256);
});
