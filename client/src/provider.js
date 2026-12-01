// JsonRpcProvider whose every request goes through the shared limiter.
// ethers 6.17.0 retries HTTP 429 by itself (utils/fetch.js:29 MAX_ATTEMPTS 12, :474-480). The knob that turns it off is
// FetchRequest.retryFunc (fetch.js:361-367): `retryFunc == null || await retryFunc(...)` decides at :476, so a function returning false makes the 429
// come back as an error (assertOk -> SERVER_ERROR, e.response.statusCode 429) and the limiter owns the retries.
// JSON-RPC errors (-32014 ...) arrive INSIDE the array _send returns (provider-jsonrpc.js:911-926, rejected later at :302), so they are looked for here.
import { JsonRpcProvider, FetchRequest } from 'ethers';
import { isRateLimited, RATE_LIMIT_CODES, MAX_RPS } from './limiter.js';

// one RPC request may wait at most this long (ethers' default is 300 s): a request stalled on the way (playtest 1 Dec, gateway page: "Preparing next
// turn · 965s") fails fast instead, and the caller's retry takes over. A send is safe to repeat: the same signed bytes are rebroadcast by nonce.
export const RPC_TIMEOUT_MS = 20_000;
export function fetchRequestNoRetry(url, timeoutMs = RPC_TIMEOUT_MS) {
  const req = new FetchRequest(url);
  req.retryFunc = async () => false;
  req.timeout = timeoutMs;
  return req;
}

export const BLOCK_AHEAD = -32019;
export const AHEAD_RETRIES = 6, AHEAD_WAIT_MS = 300;        // up to ~1.8 s: about two X Layer blocks
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
/** "this node does not have the requested block yet" (-32019), wherever ethers put the server's answer (an HTTP 400 carries it in the body) */
export function isBlockAhead(e) {
  if (!e) return false;
  if ([e.code, e.error?.code, e.info?.error?.code].includes(BLOCK_AHEAD)) return true;
  const text = `${e.info?.responseBody ?? ''} ${e.error?.message ?? ''} ${e.shortMessage ?? ''} ${e.message ?? ''}`;
  return /-32019|block is out of range/i.test(text);
}

export class LimitedProvider extends JsonRpcProvider {
  constructor(url, network, options, limiter, timeoutMs = RPC_TIMEOUT_MS) {
    super(fetchRequestNoRetry(url, timeoutMs), network, options);
    this.limiter = limiter;
  }
  // X Layer's public RPC is load-balanced over nodes about one block apart (probed 1 Dec: block N+1 already served while eth_blockNumber said N in
  // 12% of probes). A read pinned to a block a slower node does not have yet answers -32019 "block is out of range" (HTTP 400): wait and ask again.
  async _send(payload) {
    for (let i = 0; ; i++) {
      try {
        const res = await this._sendLimited(payload);
        if (i < AHEAD_RETRIES && res.some((r) => r?.error?.code === BLOCK_AHEAD)) { await sleep(AHEAD_WAIT_MS); continue; }
        return res;
      } catch (e) {
        if (i < AHEAD_RETRIES && isBlockAhead(e)) { await sleep(AHEAD_WAIT_MS); continue; }
        throw e;
      }
    }
  }
  async _sendLimited(payload) {
    const cost = Array.isArray(payload) ? payload.length : 1;       // a batch is as many calls as it holds
    // a batch the budget can never hold is refused BEFORE any reservation or dispatch (the server counts each call: it would exceed 6/s in one go)
    if (cost > MAX_RPS) throw new Error(`rpc batch of ${cost} exceeds the ${MAX_RPS} requests/s budget`);
    let last = null;
    try {
      return await this.limiter.run(async () => {
        const res = await super._send(payload);
        const bad = res.find((r) => r?.error && RATE_LIMIT_CODES.includes(r.error.code));
        if (bad) { last = res; const e = new Error(`rpc rate limited ${bad.error.code}`); e.rpcCode = bad.error.code; throw e; }
        return res;
      }, cost);
    } catch (e) {
      if (last && isRateLimited(e) && e.rpcCode !== undefined) return last;    // out of attempts: let ethers build its usual error from the response
      throw e;
    }
  }
}
