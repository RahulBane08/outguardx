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
