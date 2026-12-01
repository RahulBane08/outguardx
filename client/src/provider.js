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

export class LimitedProvider extends JsonRpcProvider {
  constructor(url, network, options, limiter, timeoutMs = RPC_TIMEOUT_MS) {
    super(fetchRequestNoRetry(url, timeoutMs), network, options);
    this.limiter = limiter;
  }
  async _send(payload) {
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
