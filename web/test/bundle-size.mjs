// bundle-size: every file the page loads (index.html + stylesheet + importmap targets + the ES-module graph), bytes, gzip bytes, top 5, and a DeWEB storage-gas estimate.
// Static analysis only (no network, no DeWEB contract is run).   node web/test/bundle-size.mjs
import { readFileSync, existsSync } from 'node:fs';
import { gzipSync } from 'node:zlib';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');   // web/
const CONFIG_ESTIMATE = 600;   // bytes of a typical config.json (rpcUrl + 4-5 addresses + edition/chain ids)
const rd = (f) => (f.endsWith(path.join('web', 'config.json')) && !existsSync(f) ? Buffer.alloc(CONFIG_ESTIMATE, 32) : readFileSync(f));
const html = rd(path.join(root, 'index.html')).toString();
const map = JSON.parse(/<script type="importmap">(.*?)<\/script>/s.exec(html)[1]).imports;
const mapResolve = (spec) => {
  if (map[spec]) return path.join(root, map[spec]);
  for (const k of Object.keys(map)) if (k.endsWith('/') && spec.startsWith(k)) return path.join(root, map[k] + spec.slice(k.length));
  return null;
};
const IMPORT = /(?:\bfrom\s*|\bimport\s*\(?\s*)["']([^"']+)["']/g;
const LITERAL_JS = /["'](\.\.?\/[^"']+\.js)["']/g;   // a relative .js path held in a string (real.js DEFAULT_CLIENT, loaded by dynamic import)

function graph(entries, { literals = false } = {}) {
  const seen = new Set(), todo = [...entries];
  while (todo.length) {
    const f = todo.pop();
    if (seen.has(f)) continue;
    if (!existsSync(f) && !f.endsWith(path.join('web', 'config.json'))) { console.error('MISSING', f); process.exitCode = 1; continue; }
    seen.add(f);
    if (!f.endsWith('.js')) continue;
    const src = rd(f).toString();
    const specs = [...src.matchAll(IMPORT)].map((m) => m[1]);
    if (literals) specs.push(...[...src.matchAll(LITERAL_JS)].map((m) => m[1]));
    for (const sp of specs) {
      if (sp.startsWith('.')) todo.push(path.resolve(path.dirname(f), sp));
      else { const r = mapResolve(sp); if (r) todo.push(r); }
    }
  }
  return seen;
}
const css = [...html.matchAll(/<link rel="stylesheet" href="([^"]+)"/g)].map((m) => path.join(root, m[1]));
const app = path.join(root, 'app.js');
const scenarios = {
  // what a browser fetches on the default (fake-server) page: three comes from the importmap target of scene.js
  'default page (fake adapter)': new Set([path.join(root, 'index.html'), ...css, ...graph([app])]),
  // ?adapter=real also loads adapters/real.js, ethers (importmap) and client/src/*.js (outside web/: a DeWEB deploy has to copy it next to web/)
  // ?adapter=real also FETCHES ./config.json (rpcUrl, contract addresses). It is written at deploy time: counted from web/config.json when present, else CONFIG_ESTIMATE bytes.
  'real adapter page (+ client/src + ethers + config.json)': new Set([path.join(root, 'index.html'), ...css, ...graph([app, path.join(root, 'adapters/real.js')], { literals: true }), mapResolve('ethers'), path.join(root, 'config.json')]),
};
// --list: print the real-adapter page's files (paths relative to the repo root, config.json last) and exit; the DeWEB publisher reads this
if (process.argv.includes('--list')) { for (const f of scenarios['real adapter page (+ client/src + ethers + config.json)']) console.log(path.relative(path.dirname(root), f)); process.exit(0); }
const CALLDATA = 16, SSTORE_WORD = 20000, TX_GAS = 14_000_000, TX_BASE = 21000, GWEI = 0.02;
console.log('storage gas model: per tx = 21000 + 16*bytes (calldata) + 20000*ceil(bytes/32) (one SSTORE per 32-byte word); txs of <= 14,000,000 gas; price 0.02 gwei. DeWEB contract unknown here: an estimate, not a quote.');
for (const [name, set] of Object.entries(scenarios)) {
  const rows = [...set].map((f) => { const b = rd(f); return { f: path.relative(path.dirname(root), f), bytes: b.length, gz: gzipSync(b, { level: 9 }).length }; }).sort((a, b) => b.bytes - a.bytes);
  const tot = rows.reduce((t, r) => ({ bytes: t.bytes + r.bytes, gz: t.gz + r.gz }), { bytes: 0, gz: 0 });
  console.log(`\n== ${name}: ${rows.length} files, ${tot.bytes} bytes, ${tot.gz} gzip bytes`);
  rows.slice(0, 5).forEach((r, i) => console.log(`  top${i + 1} ${r.f}  ${r.bytes} B  (gzip ${r.gz})`));
  for (const [label, key] of [['raw', 'bytes'], ['gzip', 'gz']]) {
    const bytes = tot[key];
    const gas = bytes * CALLDATA + Math.ceil(bytes / 32) * SSTORE_WORD;   // payload gas only
    const txs = Math.ceil((gas + TX_BASE * Math.ceil(gas / TX_GAS)) / TX_GAS);
    const total = gas + txs * TX_BASE;
    console.log(`  ${label}: ${bytes} B -> ${gas} gas payload, ${total} gas with tx base, ${txs} txs, ~${(total * GWEI * 1e-9).toFixed(6)} OKB at ${GWEI} gwei`);
  }
  console.log('  all files:'); rows.forEach((r) => console.log(`    ${r.f}  ${r.bytes} B  (gzip ${r.gz})${r.f.endsWith('config.json') && !existsSync(path.join(root, 'config.json')) ? '  [estimate: written at deploy time]' : ''}`));
}
