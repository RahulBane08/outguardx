// Config helpers (pure). `{ ...defaults, ...config }` lets an explicit `undefined` overwrite a default (pollMs: undefined -> no default).
export const MIN_POLL_MS = 1000;            // X Layer makes 1 block/s and the public RPC allows 7 req/s per IP: faster polls only burn the budget

/** copy of o without keys whose value is undefined (null is kept: it is a deliberate value) */
export function dropUndefined(o) {
  const out = {};
  for (const [k, v] of Object.entries(o || {})) if (v !== undefined) out[k] = v;
  return out;
}

/** poll interval: below MIN_POLL_MS (or not a number) -> MIN_POLL_MS, unless the explicit test-only flag allowFastPoll is set */
export function pollFloor(pollMs, allowFastPoll) {
  if (allowFastPoll) return pollMs;
  return Math.max(MIN_POLL_MS, Number(pollMs) || MIN_POLL_MS);
}

/** EIP-3085 wallet_addEthereumChain params for X Layer mainnet (chainId is filled in by the wallet module). Official OKX network info:
 *  name "X Layer mainnet", OKB 18 decimals, RPCs rpc.xlayer.tech + xlayerrpc.okx.com; explorer OKLink (okx.com/web3/explorer refuses non-browser checks). */
export const X_LAYER_ADD_CHAIN = Object.freeze({
  chainName: 'X Layer Mainnet',
  nativeCurrency: Object.freeze({ name: 'OKB', symbol: 'OKB', decimals: 18 }),
  rpcUrls: Object.freeze(['https://rpc.xlayer.tech', 'https://xlayerrpc.okx.com']),
  blockExplorerUrls: Object.freeze(['https://www.oklink.com/x-layer']),
});
