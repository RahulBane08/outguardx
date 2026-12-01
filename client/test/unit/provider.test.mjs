// C3 item 4 vs ethers: a local HTTP server (127.0.0.1, no internet) proves ethers does NOT retry 429 by itself any more and the limiter does.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { Network } from 'ethers';
import { LimitedProvider } from '../../src/provider.js';
import { createLimiter } from '../../src/limiter.js';

async function server(handler) {
  const hits = { n: 0 };
  const srv = http.createServer((req, res) => {
    let body = ''; req.on('data', (d) => (body += d)); req.on('end', () => { hits.n++; handler(hits.n, JSON.parse(body), res); });
  });
  await new Promise((r) => srv.listen(0, '127.0.0.1', r));
  return { hits, url: `http://127.0.0.1:${srv.address().port}`, close: () => new Promise((r) => { srv.closeAllConnections?.(); srv.close(r); }) };
}
const mkProvider = (url, lim) => new LimitedProvider(url, Network.from(196), { staticNetwork: Network.from(196), batchMaxCount: 1, cacheTimeout: -1, polling: false }, lim);
const fast = (o = {}) => createLimiter({ baseMs: 2, capMs: 4, maxAttempts: 3, ...o });
const ok = (res, id, result) => { res.setHeader('content-type', 'application/json'); res.end(JSON.stringify({ jsonrpc: '2.0', id, result })); };

test('HTTP 429 x2 then 200: the limiter retries (3 requests), ethers did not add its own retries', async () => {
  const s = await server((n, body, res) => { if (n <= 2) { res.statusCode = 429; res.end('slow down'); } else ok(res, body.id, '0x10'); });
  const p = mkProvider(s.url, fast());
  assert.equal(await p.send('eth_blockNumber', []), '0x10');
  assert.equal(s.hits.n, 3);
  p.destroy(); await s.close();
});

test('HTTP 429 forever: exactly maxAttempts (3) requests, then the error surfaces (ethers alone would send 12)', async () => {
  const s = await server((n, body, res) => { res.statusCode = 429; res.end('slow down'); });
  const p = mkProvider(s.url, fast());
  await assert.rejects(p.send('eth_blockNumber', []));
  assert.equal(s.hits.n, 3);
  p.destroy(); await s.close();
});

test('JSON-RPC -32014 x2 then result: retried by the limiter', async () => {
  const s = await server((n, body, res) => { if (n <= 2) { res.setHeader('content-type', 'application/json'); res.end(JSON.stringify({ jsonrpc: '2.0', id: body.id, error: { code: -32014, message: 'rate limit' } })); } else ok(res, body.id, '0x2a'); });
  const p = mkProvider(s.url, fast());
  assert.equal(await p.send('eth_blockNumber', []), '0x2a');
  assert.equal(s.hits.n, 3);
  p.destroy(); await s.close();
});

test('JSON-RPC -32014 forever: maxAttempts requests, then ethers raises its normal error from the last response', async () => {
  const s = await server((n, body, res) => { res.setHeader('content-type', 'application/json'); res.end(JSON.stringify({ jsonrpc: '2.0', id: body.id, error: { code: -32014, message: 'rate limit' } })); });
  const p = mkProvider(s.url, fast());
  await assert.rejects(p.send('eth_blockNumber', []), (e) => e.error?.code === -32014 || /rate limit/.test(String(e.message)));
  assert.equal(s.hits.n, 3);
  p.destroy(); await s.close();
});

test('a different JSON-RPC error (-32000) is not retried', async () => {
  const s = await server((n, body, res) => { res.setHeader('content-type', 'application/json'); res.end(JSON.stringify({ jsonrpc: '2.0', id: body.id, error: { code: -32000, message: 'nope' } })); });
  const p = mkProvider(s.url, fast());
  await assert.rejects(p.send('eth_blockNumber', []));
  assert.equal(s.hits.n, 1);
  p.destroy(); await s.close();
});

// ---------------------------------------------------------------- RPC timeout (playtest 1 Dec: "Preparing next turn · 965s")
test('a stalled RPC request fails after the per-request timeout instead of ethers\' 300 s default', { timeout: 10_000 }, async () => {
  const { createServer } = await import('node:http');
  const { Network } = await import('ethers');
  const { LimitedProvider, RPC_TIMEOUT_MS } = await import('../../src/provider.js');
  assert.equal(RPC_TIMEOUT_MS, 20_000);
  const held = [];
  const srv = createServer((req, res) => { held.push(res); });           // accepts, never answers
  await new Promise((r) => srv.listen(0, '127.0.0.1', r));
  const url = `http://127.0.0.1:${srv.address().port}`;
  const lp = new LimitedProvider(url, Network.from(196), { staticNetwork: Network.from(196), batchMaxCount: 1, cacheTimeout: -1, polling: false }, { run: (fn) => fn() }, 400);
  const t0 = Date.now();
  try {
    await assert.rejects(() => lp.send('eth_blockNumber', []));
    assert.ok(Date.now() - t0 < 3000, `failed after ${Date.now() - t0} ms`);
  } finally { lp.destroy(); for (const r of held) r.destroy(); srv.close(); }
});

// ---------------------------------------------------------------- -32019 (playtest 1 Dec: prep "not_ready" with all thinks mined)
test('a node one block behind (-32019 "block is out of range", HTTP 400) is asked again; the answer then arrives', { timeout: 10_000 }, async () => {
  const { createServer } = await import('node:http');
  const { Network } = await import('ethers');
  const { LimitedProvider } = await import('../../src/provider.js');
  let calls = 0;
  const srv = createServer((req, res) => {
    let body = ''; req.on('data', (d) => { body += d; }); req.on('end', () => {
      const { id } = JSON.parse(body); calls++;
      if (calls <= 2) { res.writeHead(400, { 'content-type': 'application/json' }); res.end(JSON.stringify({ jsonrpc: '2.0', id, error: { code: -32019, message: 'block is out of range' } })); return; }
      res.writeHead(200, { 'content-type': 'application/json' }); res.end(JSON.stringify({ jsonrpc: '2.0', id, result: '0x2a' }));
    });
  });
  await new Promise((r) => srv.listen(0, '127.0.0.1', r));
  const lp = new LimitedProvider(`http://127.0.0.1:${srv.address().port}`, Network.from(196), { staticNetwork: Network.from(196), batchMaxCount: 1, cacheTimeout: -1, polling: false }, { run: (fn) => fn() });
  try {
    assert.equal(await lp.send('eth_call', [{ to: '0x' + '11'.repeat(20), data: '0x' }, '0x10']), '0x2a');
    assert.equal(calls, 3, 'two out-of-range answers, then the result');
  } finally { lp.destroy(); srv.close(); }
});
test('a block no node has: -32019 is retried a bounded number of times, then the error surfaces', { timeout: 10_000 }, async () => {
  const { createServer } = await import('node:http');
  const { Network } = await import('ethers');
  const { LimitedProvider, AHEAD_RETRIES } = await import('../../src/provider.js');
  let calls = 0;
  const srv = createServer((req, res) => {
    let body = ''; req.on('data', (d) => { body += d; }); req.on('end', () => {
      calls++; const { id } = JSON.parse(body);
      res.writeHead(400, { 'content-type': 'application/json' }); res.end(JSON.stringify({ jsonrpc: '2.0', id, error: { code: -32019, message: 'block is out of range' } }));
    });
  });
  await new Promise((r) => srv.listen(0, '127.0.0.1', r));
  const lp = new LimitedProvider(`http://127.0.0.1:${srv.address().port}`, Network.from(196), { staticNetwork: Network.from(196), batchMaxCount: 1, cacheTimeout: -1, polling: false }, { run: (fn) => fn() });
  try {
    await assert.rejects(() => lp.send('eth_call', [{ to: '0x' + '11'.repeat(20), data: '0x' }, '0x10']));
    assert.equal(calls, AHEAD_RETRIES + 1);
  } finally { lp.destroy(); srv.close(); }
});
