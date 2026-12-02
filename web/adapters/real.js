// Real chain adapter for web/chain.js createGame. Wraps client/src/index.js chainAdapter (session-key flows) and gives createGame the shape it calls:
// health / career / map / startRun / run / commitHash / commit / ensureReady / reveal (+ rescueOffer / declineRescue / payRescue / retry helpers).
// Browser wallets use the client intent flow. Raw player keys are limited to the loopback dev path.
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

async function forkStorage(rpcUrl, storage, fetchRpc) {
  const response = await fetchRpc(rpcUrl, {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'anvil_metadata', params: [] }),
    signal: AbortSignal.timeout(5000),
  });
  const instance = (await response.json()).result?.instanceId;
  if (!response.ok || typeof instance !== 'string' || !instance) {
    throw new GameError('network', 'Could not identify the local Anvil fork.');
  }
  const prefix = `ogx:fork:${instance}:`;
  return {
    processLocal: storage.processLocal,
    getItem: key => storage.getItem(prefix + key),
    setItem: (key, value) => storage.setItem(prefix + key, value),
    removeItem: key => storage.removeItem(prefix + key),
  };
}

const DEFAULT_CLIENT = '../../client/src/index.js';   // relative to this file; a deploy must serve client/src (see report)

/**
 * config: chainAdapter options (rpcUrl, kernel, brains, lens, bribes, editionId, chainId, deployBlock, storage, ...) plus
 *   playerKey (honoured ONLY with ?dev=1 + loopback rpc) | player (read-only), search (location.search, for the dev gate), devPlayerKey (default ANVIL_KEY_2).
 * deps.chainAdapter: inject the client factory (tests); default = dynamic import of client/src/index.js.
 */
export async function realAdapter(config, deps = {}) {
  const factory = deps.chainAdapter || (await import(config.clientUrl || DEFAULT_CLIENT)).chainAdapter;
  const { search, devPlayerKey: dk, clientUrl, injectedWallet, ...rest0 } = config;
  // ANY browser-supplied key (config.playerKey included) needs ?dev=1 AND a loopback rpc. Tests inject an identity through deps.testPlayerKey only.
  const { playerKey: cfgKey, player: configuredPlayer, ...rest } = rest0;
  const key = deps.testPlayerKey || devPlayerKey(search, rest.rpcUrl, cfgKey || dk);
  const wallet = key ? 'dev' : typeof injectedWallet?.request === 'function' ? 'injected' : 'stub';
  const auth = key ? { playerKey: key } : wallet === 'injected'
    ? { walletProvider: injectedWallet } : { player: configuredPlayer || READ_ONLY_PLAYER };
  if (wallet === 'dev' && isLoopback(rest.rpcUrl) && rest.storage) {
    rest.storage = await forkStorage(rest.rpcUrl, rest.storage, deps.fetchRpc || globalThis.fetch);
  }
  const c = factory({ ...rest, ...auth, showForecastHint: true, requireDurableSeal: !deps.testPlayerKey, GameError });
  let identity = wallet === 'injected' ? null : c._identity();

  // The client already throws chain.js's GameError (config.GameError). Anything else becomes the generic network error in createGame's asErr.
  const call = (fn) => async (...a) => fn(...a);
  const adapter = {
    get canPayRescue() { return Boolean(identity && rest.bribes && wallet !== 'stub'); },
    wallet,
    get player() { return identity?.player ?? null; },
    get sessionKey() { return identity?.sessionKey ?? null; },
    async connect() {
      identity = await c.connect(c.gesture());
      return identity;
    },
    fund: (mode, opts = {}) => c.fund(c.gesture(), { mode, expectSponsored: opts.expectSponsored === true }),
    sponsorOffer: (mode) => (c.sponsorOffer ? c.sponsorOffer({ mode }) : Promise.resolve(null)),   // the free first run, if this wallet still has one
    switchChain: () => c.switchChain(c.gesture()),
    unlockKey: () => c.unlockKey(c.gesture()),             // its own click (each of the two signatures is one click)
    moveRun: (runId) => c.moveRun(c.gesture(), runId, { ack: true }),   // app.js shows the forfeit warning (confirm) before this click goes on
    moveSalt: call((runId, turn, move) => c.moveSalt(runId, turn, move)),   // the derived commit salt, or null (legacy / dev run: a random salt)   // its own click: switch the wallet to X Layer (adds the network if the wallet lacks it)
    sweepKeys: () => c.sweepKeys(),
    resolveWallet: () => c.resolveWallet(),
    dismissWallet: (id) => c.dismissWallet(id, { gesture: c.gesture(), confirm: true }),   // user click + window.confirm in app.js
    health: call(() => c.health()),
    map: call(() => c.map()),
    career: call((who) => c.career(who)),
    streaks: call((who) => c.streaks(who)),
    leaderboard: call((mode) => c.leaderboard(mode)),
    run: call((who) => c.run(who)),
    async startRun(who, mode, setId = 0) {
      const r = await c.startRun(who, mode, setId, wallet === 'injected' ? { gesture: c.gesture() } : undefined);
      let briefing = r.briefing;
      if (!briefing) {   // the run is MINED but prep did not finish: try once more; if that fails return briefing null (createGame.prepare retries). Never throw: the run exists.
        try {
          const p = await adapter.ensureReady(who);
          if (p.ok !== false) briefing = (await c.run(who)).briefing;
        } catch (e) { briefing = null; }
      }
      return { runId: r.runId, briefing, run: r.run, playMode: r.playMode };
    },
    sessionInfo: () => c.sessionInfo(adapter.player),
    renewSession: (runId) => c.renewSession(adapter.player, runId, wallet === 'injected' ? { gesture: c.gesture() } : undefined),
    commitHash: call((who, runId, turn, move, salt) => c.commitHash(who, runId, turn, move, salt)),   // 8-word hash + durable seal
    commit: call((who, h) => c.commit(who, h)),
    // ONE call pipelines every missing think. A failure carries the client's readyMask so createGame can show "Guards n/3".
    async ensureReady(who, expectedRunId) {
      try { return await c.ensureReady(who, expectedRunId); } catch (e) {
        if (e && e.prep && e.prep.readyMask != null) e.readyMask = e.prep.readyMask;
        throw e;
      }
    },
    reveal: call((who, move, salt) => c.reveal(who, move, salt)),   // success may be {ok, revealed, decodeError, retryDecode}: createGame keeps it
    rescueOffer: call((who) => c.rescueOffer(who)),
    declineRescue: call((who, expectedRunId, offer) => c.declineRescue(who, expectedRunId, offer ? { expectedOffer: offer } : undefined)),   // the client re-checks the displayed run id at the signing boundary             // session key signs; never called automatically
    async payRescue(who, offer) {
      if (!adapter.canPayRescue) throw new GameError('user_rejected', 'Connect a wallet to pay the bribe.');
      return c.payRescue(who, offer.runId, { expectedOffer: offer, gesture: wallet === 'injected' ? c.gesture() : undefined });
    },
    forfeit: call((who, runId, turn) => c.forfeit(who, runId, turn, wallet === 'injected' ? { gesture: c.gesture() } : undefined)),   // user click only, after a committed turn lost its seal (seal_missing)
    reconcile: call(() => c.reconcile()),
    sealedMove: call((who) => c.sealedMove(who)),
    failNext: () => {},
  };
  return adapter;
}
