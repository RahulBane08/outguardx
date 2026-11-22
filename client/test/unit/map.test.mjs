import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { mapInfo, dest, dest3, legalMask, legalList, MOVE_ID } from '../../src/map.js';

const here = path.dirname(fileURLToPath(import.meta.url));
const golden = JSON.parse(readFileSync(path.join(here, '../legal.golden.json'), 'utf8'));
const contracts = process.env.CONTRACTS_DIR || path.resolve(here, '../../../contracts');
const MOVES_HEX = /MOVES = 0x([0-9a-f]+);/.exec(readFileSync(path.join(contracts, 'src/OutguardRules.sol'), 'utf8'))[1];

test('map() deepEqual the fake server /map (golden dumped from ui_fake_server.py)', () => {
  assert.deepEqual(mapInfo(), golden.map);
});

test('door table equals the MOVES nibbles of OutguardRules.sol (A,R,S; 0xF = none; H stays, illegal on stairs)', () => {
  const big = BigInt('0x' + MOVES_HEX);
  for (let room = 0; room < 8; room++) {
    for (const [l, m] of [['A', 0], ['R', 1], ['S', 2]]) {
      const n = Number((big >> BigInt(4 * (room * 3 + m))) & 0xfn);
      assert.equal(dest(room, l), n === 0xf ? null : n, `room ${room} ${l}`);
    }
    assert.equal(dest(room, 'H'), room === 6 || room === 7 ? null : room);
  }
  for (const m of ['A', 'R', 'S', 'H']) assert.equal(dest(8, m), null);
});

test('legal list: dest and order equal the fake server for every room x opening', () => {
  for (const [k, want] of Object.entries(golden.legal)) {
    const [room, opening] = k.split(':').map(Number);
    assert.deepEqual(legalList(room, opening, legalMask(room)), want, `room ${room} opening ${opening}`);
  }
});

test('dest3: first A on the stairs stays put until the gate opens', () => {
  assert.equal(dest3(6, 'A', 0), 6);
  assert.equal(dest3(6, 'A', 1), 8);
  assert.equal(dest3(7, 'A', 0), 7);
  assert.equal(dest3(7, 'A', 1), 9);
  assert.equal(dest3(3, 'A', 0), 6);
});

test('legalList respects the contract mask', () => {
  assert.deepEqual(legalList(0, 0, 0b0101).map((x) => x.move), ['A', 'S']);
  assert.deepEqual(legalList(0, 0, 0).length, 0);
  assert.equal(MOVE_ID.A, 0); assert.equal(MOVE_ID.R, 1); assert.equal(MOVE_ID.S, 2); assert.equal(MOVE_ID.H, 3);
});
