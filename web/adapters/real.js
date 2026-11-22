// Real chain adapter for web/chain.js createGame. Wraps client/src/index.js chainAdapter (session-key flows) and gives createGame the shape it calls:
// health / career / map / startRun / run / commitHash / commit / ensureReady / reveal (+ rescueOffer / declineRescue / payRescue stub / retry helpers).
// No wallet code yet (task 5): the player identity comes from a dev-only anvil key, otherwise the Start button shows "Connect wallet" (disabled).
import { GameError } from '../chain.js';

// anvil public test key #2 (index 2 of the default "test test ... junk" mnemonic). PUBLIC, local anvil only, never funded on a real network.
export const ANVIL_KEY_2 = '0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a';
export const READ_ONLY_PLAYER = '0x000000000000000000000000000000000000dEaD';
const LOOPBACK = new Set(['127.0.0.1', 'localhost', '[::1]', '::1']);

export function isLoopback(rpcUrl) {
  try { return LOOPBACK.has(new URL(rpcUrl).hostname); } catch (e) { return false; }
}
/** Dev identity: ONLY when the page asked for it (?dev=1) AND the rpc is loopback. Otherwise null = the wallet stub. */
export function devPlayerKey(search, rpcUrl, key = ANVIL_KEY_2) {
  const dev = new URLSearchParams(search || '').get('dev') === '1';
  return dev && isLoopback(rpcUrl) ? key : null;
}

const DEFAULT_CLIENT = '../../client/src/index.js';   // relative to this file; a deploy must serve client/src (see report)

/**
 * config: chainAdapter options (rpcUrl, kernel, brains, lens, bribes, editionId, chainId, deployBlock, storage, ...) plus
 *   playerKey (dev only) | player (read-only), search (location.search, for the dev gate), devPlayerKey (default ANVIL_KEY_2).
 * deps.chainAdapter: inject the client factory (tests); default = dynamic import of client/src/index.js.
 */
export async function realAdapter(config, deps = {}) {
  const factory = deps.chainAdapter || (await import(config.clientUrl || DEFAULT_CLIENT)).chainAdapter;
  const { search, devPlayerKey: dk, clientUrl, ...rest } = config;
  const key = rest.playerKey || devPlayerKey(search, rest.rpcUrl, dk);
  const wallet = key ? 'dev' : 'stub';
  const c = factory({ ...rest, ...(key ? { playerKey: key } : { player: rest.player || READ_ONLY_PLAYER }), GameError });
  const identity = c._identity();

  // The client already throws chain.js's GameError (config.GameError). Anything else becomes the generic network error in createGame's asErr.
  const call = (fn) => async (...a) => fn(...a);
  const adapter = {
    wallet,                       // 'dev' | 'stub' (stub = Start shows "Connect wallet", disabled)
    player: identity.player,
    sessionKey: identity.sessionKey,
    health: call(() => c.health()),
    map: call(() => c.map()),
    career: call((who) => c.career(who)),
    run: call((who) => c.run(who)),
    async startRun(who, mode, setId = 0) {
      const r = await c.startRun(who, mode, setId);
      let briefing = r.briefing;
      if (!briefing) {                         // prep did not finish inside startRun: finish it (idempotent) and read the briefing
        const p = await adapter.ensureReady(who);
        if (p.ok === false) throw new GameError('run_changed', 'The run changed in another tab. Reload the page.');
        briefing = (await c.run(who)).briefing;
      }
      return { runId: r.runId, briefing, run: r.run, playMode: r.playMode };
    },
    commitHash: call((who, runId, turn, move, salt) => c.commitHash(who, runId, turn, move, salt)),   // 8-word hash + durable seal
    commit: call((who, h) => c.commit(who, h)),
    // ONE call pipelines every missing think. A failure carries the client's readyMask so createGame can show "Guards n/3".
    async ensureReady(who) {
      try { return await c.ensureReady(who); } catch (e) {
        if (e && e.prep && e.prep.readyMask != null) e.readyMask = e.prep.readyMask;
        throw e;
      }
    },
    reveal: call((who, move, salt) => c.reveal(who, move, salt)),   // success may be {ok, revealed, decodeError, retryDecode}: createGame keeps it
    rescueOffer: call((who) => c.rescueOffer(who)),
    declineRescue: call((who) => c.declineRescue(who)),             // session key signs; never called automatically
    // WALLET STUB: the bribe is paid by the player's wallet (task 5). Never reachable from the UI yet (button disabled).
    async payRescue() { throw new GameError('user_rejected', 'Paying the bribe needs a wallet: coming soon.'); },
    reconcile: call(() => c.reconcile()),
    sealedMove: call((who) => c.sealedMove(who)),
    failNext: () => {},
  };
  return adapter;
}
