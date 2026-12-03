// Fake EIP-1193 wallet + fake chain RPC for the wallet unit tests. No network, no real keys. Scriptable accounts, chain, answers, errors,
// delayed / never-answered prompts, events, a hash that is never broadcast, a hash for a different tx.
const lc = (a) => String(a ?? '').toLowerCase();
const hx = (n) => '0x' + BigInt(n).toString(16);

/** a chain: blocks hold txs; counts, blocks, tx-by-hash, receipts are derived from them. `calls` counts RPC methods. */
export function fakeChain({ head = 100, finalized = 0 } = {}) {
  const c = { head, finalized, calls: {}, salts: new Map(), blocks: new Map(), pool: new Map(), balances: new Map(), failReceipt: new Set(), txSeq: 0, gasPrice: 1n };
  const bump = (m) => { c.calls[m] = (c.calls[m] || 0) + 1; };
  const hashOf = (n) => '0x' + 'b'.repeat(8) + (c.salts.get(n) ?? c.salts.get('all') ?? 0).toString(16).padStart(8, '0') + n.toString(16).padStart(48, '0');
  c.hashOf = hashOf;
  const blk = (n) => c.blocks.get(n) || (c.blocks.set(n, { txs: [] }), c.blocks.get(n));
  c.countOf = (addr, upTo) => { let k = 0; for (const [n, b] of c.blocks) if (n <= upTo) for (const t of b.txs) if (lc(t.from) === lc(addr)) k = Math.max(k, Number(BigInt(t.nonce)) + 1); return k; };
  /** mine a tx into block `block` (default: a new block at head+1). status 1/0 for its receipt. */
  c.addTx = ({ from, to, data = '0x', value = 0n, nonce, block, status = 1, hash } = {}) => {
    const n = block ?? c.head + 1;
    if (n > c.head) c.head = n;
    const t = {
      hash: hash || '0x' + 'aa'.repeat(4) + (++c.txSeq).toString(16).padStart(56, '0'), from, to, input: data, value: hx(value),
      nonce: hx(nonce ?? c.countOf(from, Infinity)), chainId: '0xc4', blockNumber: hx(n), blockHash: hashOf(n), _status: status,
    };
    blk(n).txs.push(t);
    return t;
  };
  /** a tx in the pool only (never mined) */
  c.addPending = (o) => { const t = c.addTx({ ...o, block: c.head + 10_000 }); blk(c.head + 10_000).txs.pop(); c.blocks.delete(c.head + 10_000); c.head -= 10_000; t.blockNumber = null; t.blockHash = null; c.pool.set(t.hash, t); return t; };
  /** history under `from` changes: every block >= from gets a new hash; the txs of block `from` are replaced by `txs` (test-only: also used under the finalized block) */
  c.reorg = (from, txs = []) => {
    for (let n = from; n <= c.head; n++) c.salts.set(n, (c.salts.get(n) || 0) + 1);
    const b = blk(from); b.txs = [];
    for (const t of txs) c.addTx({ ...t, block: from });
    for (const [n, bb] of c.blocks) if (n > from) for (const t of bb.txs) { t.blockHash = hashOf(n); }
    for (const [n, bb] of c.blocks) if (n === from) for (const t of bb.txs) t.blockHash = hashOf(n);
  };
  const find = (h) => { for (const b of c.blocks.values()) for (const t of b.txs) if (lc(t.hash) === lc(h)) return t; return c.pool.get(h) || null; };
  // 'safe' follows c.safe when a test sets it, else the finalized block (so tests written for `finalized` behave the same)
  const tagNum = (tag) => (tag === 'latest' || tag === 'pending' ? c.head : tag === 'finalized' ? c.finalized : tag === 'safe' ? (c.safe === undefined ? c.finalized : c.safe) : Number(BigInt(tag)));
  const shape = (n, full) => {
    if (n > c.head) return null;
    const b = c.blocks.get(n) || { txs: [] };
    return { number: hx(n), hash: hashOf(n), parentHash: hashOf(n - 1), transactions: full ? b.txs.map((t) => ({ ...t })) : b.txs.map((t) => t.hash) };
  };
  c.send = async (m, params = []) => {
    bump(m);
    if (c.onSend) await c.onSend(m, params);
    switch (m) {
      case 'eth_blockNumber': return hx(c.head);
      case 'eth_chainId': return '0xc4';
      case 'eth_gasPrice': return hx(c.gasPrice);
      case 'eth_getBalance': return hx(c.balances.get(lc(params[0])) ?? 0n);
      case 'eth_getTransactionCount': {
        // EIP-1898: the second parameter may name a block by hash
        if (params[1] && typeof params[1] === 'object') {
          const h = lc(params[1].blockHash); let n = null;
          for (let i = 0; i <= c.head; i++) if (lc(hashOf(i)) === h) n = i;
          if (n === null && c.countByHash) return hx(c.countByHash(h, null));       // a test may answer for a hash this chain no longer knows
          if (n === null) throw new Error('unknown block hash');
          if (c.countByHash) return hx(c.countByHash(h, n));
          return hx(c.countOf(params[0], n));
        }
        return hx(c.countOf(params[0], tagNum(params[1])));
      }
      case 'eth_getBlockByNumber': { if ((params[0] === 'finalized' || params[0] === 'safe') && tagNum(params[0]) === null) return null; return shape(tagNum(params[0]), params[1]); }
      case 'eth_getBlockByHash': {
        const h = lc(params[0]);
        if (c.extraBlocks && c.extraBlocks.has(h)) return c.extraBlocks.get(h);            // test-made fork blocks
        for (let i = 0; i <= c.head; i++) if (lc(hashOf(i)) === h) { const b = shape(i, params[1]); if (c.parentOverride && c.parentOverride.has(h)) b.parentHash = c.parentOverride.get(h); return b; }
        return null;
      }
      case 'eth_getTransactionByHash': { const t = find(params[0]); return t ? { ...t } : null; }
      case 'eth_getTransactionReceipt': {
        const t = find(params[0]);
        if (!t || t.blockNumber === null || c.failReceipt.has(lc(params[0]))) return null;
        const r = { transactionHash: t.hash, blockNumber: t.blockNumber, blockHash: t.blockHash, status: t._status === 1 ? '0x1' : '0x0', gasUsed: '0x5208', logs: t._logs || [] };
        return c.receiptMut ? c.receiptMut(r, t) : r;
      }
      default: throw new Error('fake chain: unexpected ' + m);
    }
  };
  return c;
}

/**
 * The wallet. script: queue of answers for eth_sendTransaction, each 'approve' | 'reject' | 'error' | 'never' | 'noBroadcast' | 'wrongTx' |
 * {delay: ms} | {hash: '0x..'} | 'dropReply' (the tx is mined, the answer never comes). Default 'approve'.
 */
export function fakeWallet({ chain, account, chainId = 196, accounts } = {}) {
  const w = { account, accounts: accounts || [account], chainId, script: [], sendCalls: [], requests: [], held: [], handlers: {}, refuseSwitch: false, minedBy: [], addCalls: [], known: null, refuseAdd: false, addWithoutSwitch: false, nested4902: false };
  w.on = (ev, fn) => { (w.handlers[ev] ||= []).push(fn); };
  w.removeListener = (ev, fn) => { w.handlers[ev] = (w.handlers[ev] || []).filter((x) => x !== fn); };
  w.emit = (ev, arg) => { for (const fn of w.handlers[ev] || []) fn(arg); };
  const mineFrom = (p, extra = {}) => { const t = chain.addTx({ from: p.from, to: p.to, data: p.data, value: BigInt(p.value || 0), ...extra }); if (w.logs) t._logs = w.logs(p, t); return t; };
  w.request = async ({ method, params = [] }) => {
    w.requests.push(method);
    switch (method) {
      case 'eth_chainId': return hx(w.chainId);
      case 'eth_accounts': return w.accounts;
      case 'eth_requestAccounts': return w.accounts;
      case 'wallet_switchEthereumChain': {
        if (w.refuseSwitch) throw Object.assign(new Error('rejected'), { code: 4001 });
        const to = Number(BigInt(params[0].chainId));
        // a wallet that does not know the chain: EIP-3085 4902 (w.nested4902: the mobile shape, code nested in data.originalError)
        if (w.known && !w.known.has(to)) throw w.nested4902 ? Object.assign(new Error('Internal'), { code: -32603, data: { originalError: { code: 4902 } } }) : Object.assign(new Error('Unrecognized chain'), { code: 4902 });
        w.chainId = to; w.emit('chainChanged', hx(w.chainId)); return null;
      }
      case 'wallet_addEthereumChain': {
        w.addCalls.push(params[0]);
        if (w.refuseAdd) throw Object.assign(new Error('rejected'), { code: 4001 });
        const to = Number(BigInt(params[0].chainId)); w.known?.add(to);
        if (!w.addWithoutSwitch) { w.chainId = to; w.emit('chainChanged', hx(w.chainId)); }
        return null;
      }
      // derived game key (s35): w.signer = an ethers Wallet; w.sigScript = queue of 'approve' | 'reject' | 'random' (valid signature, fresh random k:
      // a non-deterministic wallet) | 'error' (no v4 support) | {before: fn} (runs while the prompt is open, then approves). Default 'approve'.
      case 'eth_signTypedData_v4': {
        w.sigCalls = (w.sigCalls || 0) + 1;
        const step = (w.sigScript || []).length ? w.sigScript.shift() : 'approve';
        if (step === 'reject') throw Object.assign(new Error('User rejected'), { code: 4001 });
        if (step === 'error') throw Object.assign(new Error('Method not found'), { code: -32601 });
        if (!w.signer || lc(params[0]) !== lc(w.signer.address)) throw Object.assign(new Error('unknown account'), { code: 4100 });
        const td = JSON.parse(params[1]); const { EIP712Domain, ...types } = td.types;
        if (step && step.before) await step.before();
        if (step === 'random') {
          const { TypedDataEncoder } = await import('ethers'); const { secp256k1 } = await import('@noble/curves/secp256k1');
          const sg = secp256k1.sign(TypedDataEncoder.hash(td.domain, types, td.message).slice(2), w.signer.privateKey.slice(2), { extraEntropy: true });
          return '0x' + sg.r.toString(16).padStart(64, '0') + sg.s.toString(16).padStart(64, '0') + (27 + sg.recovery).toString(16);
        }
        return w.signer.signTypedData(td.domain, types, td.message);
      }
      case 'eth_sendTransaction': {
        const p = params[0]; w.sendCalls.push(p);
        const step = w.script.length ? w.script.shift() : 'approve';
        const kind = typeof step === 'string' ? step : step.delay !== undefined ? 'delay' : 'hash';
        if (kind === 'reject') throw Object.assign(new Error('User rejected'), { code: 4001 });
        if (kind === 'unauthorized') throw Object.assign(new Error('Unauthorized'), { code: 4100 });
        if (kind === 'error') throw Object.assign(new Error('Internal error'), { code: -32603 });
        if (kind === 'never') return new Promise((resolve) => { w.held.push({ p, approve: () => resolve(mineFrom(p).hash) }); });
        if (kind === 'dropReply') { mineFrom(p); return new Promise(() => {}); }
        if (kind === 'noBroadcast') return '0x' + 'cd'.repeat(32);
        if (kind === 'wrongTx') return mineFrom({ ...p, data: '0xdeadbeef' }).hash;
        if (kind === 'hash') return step.hash;
        if (kind === 'delay') { await new Promise((r) => setTimeout(r, step.delay)); return mineFrom(p).hash; }
        return mineFrom(p, step === 'approveRevert' ? { status: 0 } : {}).hash;
      }
      default: throw new Error('fake wallet: unexpected ' + method);
    }
  };
  return w;
}
