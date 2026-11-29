import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import { createHash } from 'node:crypto';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { Interface } from 'ethers';
import { ABI, SOURCES, ERRORS_ABI } from '../../src/abi.generated.js';
import { REVERT_CODE, decodeRevert, MESSAGES, NEW_CODES, FATAL_NEW } from '../../src/errors.js';

const here = path.dirname(fileURLToPath(import.meta.url));
const out = path.join(process.env.CONTRACTS_DIR || path.resolve(here, '../../../contracts'), 'out');
const artifact = (rel) => JSON.parse(readFileSync(path.join(out, rel), 'utf8'));

test('generated ABI is current: sha256 of every ABI equals the forge artifact in contracts/out', { skip: !existsSync(out) }, () => {
  for (const [name, s] of Object.entries(SOURCES)) {
    const abi = artifact(s.artifact).abi;
    assert.equal(createHash('sha256').update(JSON.stringify(abi)).digest('hex'), s.abiSha256, name);
    assert.equal(createHash('sha256').update(JSON.stringify(ABI[name])).digest('hex'), s.abiSha256, name + ' (embedded)');
  }
});

test('every function the adapter calls has the selector forge computed (methodIdentifiers)', { skip: !existsSync(out) }, () => {
  const want = {
    Kernel: ['startRun(address,uint40,uint16,uint8,uint32)', 'commit(address,bytes32,uint32,uint8)', 'reveal(address,uint8,bytes32)', 'declineRescue(address,uint32,uint40)', 'board(uint8)', 'career(address)', 'runEdition(address)', 'isOpen()', 'getEdition(uint16)', 'engine()'],
    Brains: ['think(address,uint8,uint32,uint8)', 'isSetOpen(uint16)', 'isRetired(uint16)', 'gasFloor(uint16,uint8)'],
    Lens: ['playerView(address)', 'briefing(address)', 'careerView(address)', 'streakView(address)', 'leaderboard(uint8)'],
    Engine: ['playMode(address)', 'shownGuard(address)'],
    Bribes: ['pay(address,uint32,uint8)', 'price(address)'],
  };
  const art = { Kernel: 'OutguardKernel.sol/OutguardKernel.json', Brains: 'OutguardBrains.sol/OutguardBrains.json', Lens: 'OutguardLens.sol/OutguardLens.json', Engine: 'OutguardEngine.sol/OutguardEngine.json', Bribes: 'OutguardBribes.sol/OutguardBribes.json' };
  for (const [name, sigs] of Object.entries(want)) {
    const mi = artifact(art[name]).methodIdentifiers;
    const iface = new Interface(ABI[name]);
    for (const sig of sigs) assert.equal(iface.getFunction(sig).selector.slice(2), mi[sig], `${name}.${sig}`);
  }
});

test('events the adapter decodes exist with the exact signatures', () => {
  const k = new Interface(ABI.Kernel);
  assert.equal(k.getEvent('TurnResolved').format('sighash'), 'TurnResolved(address,uint32,uint8,uint8,uint8,uint8,uint8,uint8,uint256)');
  for (const n of ['RunStarted', 'RunMode', 'Committed', 'RescueOffered', 'RescueDeclined', 'RescueAccepted']) assert.ok(k.getEvent(n), n);
  assert.equal(new Interface(ABI.Engine).getEvent('TurnDetail').format('sighash'), 'TurnDetail(address,uint32,uint256)');
  assert.equal(new Interface(ABI.Brains).getEvent('Thought').format('sighash'), 'Thought(address,uint32,uint8,uint8,uint8,uint8,uint8)');
});

test('every contract error that has a mapping is a real error of the ABI (no stale names)', () => {
  const names = new Set(ERRORS_ABI.map((e) => e.name));
  for (const n of Object.keys(REVERT_CODE)) assert.ok(names.has(n), `REVERT_CODE names an error the contracts do not have: ${n}`);
  for (const code of Object.values(REVERT_CODE)) assert.ok(code in MESSAGES, code);
  for (const code of NEW_CODES) assert.ok(code in MESSAGES, code);
  for (const code of FATAL_NEW) assert.ok(NEW_CODES.includes(code), code);
});

test('decodeRevert names every real revert payload of the ABI', () => {
  const i = new Interface(ERRORS_ABI);
  const zero = (t) => (t === 'address' ? '0x' + '00'.repeat(20) : t.startsWith('bytes') ? '0x' + '00'.repeat(Number(t.slice(5)) || 0) : t === 'bool' ? false : 0n);
  for (const e of ERRORS_ABI) {
    const data = i.encodeErrorResult(`${e.name}(${e.inputs.map((x) => x.type).join(',')})`, e.inputs.map((x) => zero(x.type)));
    assert.equal(decodeRevert(data).name, e.name);
  }
  assert.equal(decodeRevert('0x4e487b710000000000000000000000000000000000000000000000000000000000000011').name, 'Panic');
});
