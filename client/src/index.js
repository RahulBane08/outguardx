// OutguardX chain adapter: same method names as the UI's fakeAdapter (health career map run startRun commit think reveal)
// plus commitHash, ensureReady, rescueOffer, payRescue, declineRescue, reconcile.
// Never fabricates: fields the chain cannot provide exactly are null and listed in the response's `unavailable` array.
import { Network, Contract, Interface, Wallet, AbiCoder, keccak256, zeroPadValue, ZeroAddress, getAddress, isHexString } from 'ethers';
import { ABI } from './abi.generated.js';
import { GameError, MESSAGES, REVERT_CODE, decodeRevert, revertData, isNetworkError, isRejected } from './errors.js';
import { mapInfo, MOVE_ID, LETTER } from './map.js';
import { normView, runInfo, shapeBriefing, unpackDetail, buildEvent, STATUS, PENDING, MODES, lives, UNAVAILABLE } from './decode.js';
import { TxManager } from './tx.js';
import { memoryStorage } from './store.js';
import { dropUndefined, pollFloor, MIN_POLL_MS, X_LAYER_ADD_CHAIN } from './config.js';
import { LimitedProvider } from './provider.js';
import { sharedLimiter } from './limiter.js';
import { createKeyStore } from './keys.js';
import { OPEN, createWallet, createGestures } from './wallet.js';
import { typedData, deriveFromSig, saltFor as saltOf, recoverSeal, KEY_VERSION } from './derive.js';

export { GameError } from './errors.js';
export { memoryStorage } from './store.js';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const B32 = /^0x[0-9a-fA-F]{64}$/;
const coder = AbiCoder.defaultAbiCoder();

// Gas (results-s6f.txt item 1 (b), re-pinned in s30 after H7: smallest complete think tx limit per mode, max over FULL/JOINT x all guards; README gas section)
export const GAS = {
  THINK_MEASURED_MAX: { 0: 11_646_526n, 1: 11_647_940n, 2: 11_647_478n },   // 29 Nov re-pin after rules v3 (+~2,276; H7 was + ~440) (JOINT g0 worst per mode: B + 21,012)
  THINK_MARGIN_OVER_FLOOR: 700_000n,   // smoke.sh THINK_MARGIN
  THINK_EXTRA: 100_000n,
  THINK_CAP: 15_999_999n,              // < 16,000,000 (EIP-7825 cap is 16,777,216)
  REVEAL: 500_000n,                    // deploy/stack-config.json clientRevealGasLimit (worst measured 422,364)
  COMMIT: 500_000n,
  START: 1_500_000n,
  DECLINE: 200_000n,
  PAY: 1_000_000n,
  FORFEIT: 500_000n,                   // UNMEASURED: forfeit/abandonRetired end the run via engine.end (measured on the fork in CA3 tests)
  SPONSOR_CLAIM: 160_000n,            // OutguardSponsor.claim: 21k base + 2 fresh SSTOREs + value to a NEW account (+25k) ~110k, plus margin
  THINKS_PER_TURN: 3,                  // think txs the key pays per turn in the funding need (M0 stage API may raise it to 5)
};

/** wei the session key should hold to start a run: half the worst case upfront + 3 thinks reserved (v1 sec 5; thinksPerTurn is a parameter) */
/** The top-up for a session key that holds `bal` and needs `need`. The RPC's gas price drives `need`, so the amount is capped at maxFundWei:
 *  an inflated eth_gasPrice (faulty or hostile RPC) refuses with fee_spike before any wallet prompt or send. */
export function fundTop({ need, bal, fundWei, maxFundWei, E }) {   // E = the client's error factory (config.GameError), so fee_spike keeps its code in the page
  // target = max(fundWei, 1.5 x need) (1 Dec: 0.03 OKB at 0.02 gwei, about 2 runs; was max(0.1 OKB, 2 x need), ~$8 parked in a browser key)
  const want = need * 3n / 2n;
  const top = fundWei > want ? fundWei : want;
  if (top - bal > BigInt(maxFundWei)) throw E('fee_spike', MESSAGES.fee_spike);
  return top;
}

// the start gate reserves START_TURNS worst-case turns (1 Dec: was 12 = half a run). Every commit now checks it can pay its WHOLE turn before the
// move is sealed (commit needGas), so a bigger upfront reserve buys no safety: it only made a 0.03 OKB key ask for a top-up after ~17 turns.
export const START_TURNS = 8n;
export function fundingNeed({ pm, maxFeePerGas, thinksPerTurn = GAS.THINKS_PER_TURN }) {
  const perTurn = (BigInt(thinksPerTurn) * GAS.THINK_MEASURED_MAX[pm] + GAS.REVEAL + GAS.COMMIT) * maxFeePerGas;
  return START_TURNS * perTurn + GAS.THINK_CAP * maxFeePerGas * 3n;
}
const WINDOW = 200;
// OutguardSponsor (1 Dec): the free first run. Only the three calls the client makes.
const SPONSOR_ABI = ['function claim(address key)', 'function claimable(address player) view returns (bool)', 'function amount() view returns (uint256)'];

/** the effective config (exported for tests) */
export function resolveConfig(config) {
  const c = {
    editionId: 1, keyBlocks: 5000, fundWei: 30_000_000_000_000_000n, maxFundWei: 100_000_000_000_000_000n, deployBlock: 0, logChunk: 100, strictPlayer: true, devMine: null,
    storage: null, pollMs: MIN_POLL_MS, receiptTimeoutMs: 90_000,
    devLogScan: false,          // true = career() scans Kernel logs (slow, many getLogs); default = one Lens.careerView call
    unlimitedProvider: false,   // TEST-ONLY / already-limited transport: required to inject config.provider (it bypasses the shared limiter)
    allowFastPoll: false,       // TEST-ONLY: lets pollMs go below MIN_POLL_MS (the fork suite polls every 50 ms against a local anvil)
    ...dropUndefined(config),   // an explicit undefined must not overwrite a default
  };
  c.pollMs = pollFloor(c.pollMs, c.allowFastPoll);
  return c;
}

export function chainAdapter(config) { return buildAdapter(config, {}); }
/** TEST-ONLY seam (imported by test/unit only; the browser entry imports chainAdapter): `internal` is never read from config, so no page option can reach it. */
export function _chainAdapterForTests(config, internal = {}) { return buildAdapter(config, internal); }

function buildAdapter(config, internal) {
  const c = resolveConfig(config);
  const GE = c.GameError || GameError;
  const timingStart = () => typeof c.onTiming === "function" ? performance.now() : undefined;
  function timingEnd(stage, start) {
    if (start === undefined) return;
    try { c.onTiming(stage, start); } catch { /* diagnostics cannot affect settlement */ }
  }
  const E = (code, message, retry) => new GE(code, message || MESSAGES[code] || code, retry);
  const storage = c.storage || memoryStorage();
  const chainId = c.chainId ?? 196;
  // an injected provider skips the shared RPC limiter (Codex r44/r45 F2): only for tests / a transport that is already limited, and it must say so.
  // No dedicated CONFIG code exists in errors.js; 'wrong_chain' is the code the other config rejection (walletProvider) already uses.
  if (c.provider && c.unlimitedProvider !== true) throw E('wrong_chain', 'config.provider bypasses the RPC rate limiter: set config.unlimitedProvider = true (tests / already-limited transports only).');
  const limiter = c.limiter || sharedLimiter();
  const mkProvider = (lim) => new LimitedProvider(c.rpcUrl, Network.from(chainId), { staticNetwork: Network.from(chainId), batchMaxCount: 1, cacheTimeout: -1, polling: false }, lim);
  const provider = c.provider || mkProvider(limiter);
  // wallet resolution reads use the BACKGROUND lane of the shared limiter (<= 2 of 6 req/s, foreground first); an injected provider may bring its own
  const bgProvider = c.bgProvider || (c.provider ? provider : mkProvider(typeof limiter.lane === 'function' ? limiter.lane('bg') : limiter));
  const kernelAddr = getAddress(c.kernel);
  const kernel = new Contract(kernelAddr, ABI.Kernel, provider);
  const brains = new Contract(c.brains, ABI.Brains, provider);
  const lens = new Contract(c.lens, ABI.Lens, provider);
  const bribes = c.bribes ? new Contract(c.bribes, ABI.Bribes, provider) : null;
  const sponsor = c.sponsor ? new Contract(c.sponsor, SPONSOR_ABI, provider) : null;
  let engineAddr = null;
  const kIface = new Interface(ABI.Kernel);
  const bIface = new Interface(ABI.Brains);
  const eIface = new Interface(ABI.Engine);
  const bribesIface = new Interface(ABI.Bribes);
  // OutguardSponsor (1 Dec): pays a new wallet's first run once (claim sends `amount` to the session key the wallet names); config.sponsor
  const sponsorIface = new Interface(SPONSOR_ABI);

  // ---------------------------------------------------------------- identities
  const playerWallet = c.playerKey ? new Wallet(c.playerKey) : null;
  const walletMode = !!c.walletProvider;
  // "the on-chain identity guards were switched on" -> config error: the client still encodes the legacy calldata (contract batch not wired)
  if (c.identityGuards === true) throw E('bad_config', 'identityGuards needs the guarded contract ABI, which is not wired yet.');
  // "both a wallet provider and a player key were given" -> config error (one signer for the player, not two)
  if (walletMode && c.playerKey) throw E('bad_config', 'config.walletProvider and config.playerKey are mutually exclusive.');
  // wallet mode: the player is eth_accounts[0], known only after connect() (a user gesture); config.player, if given, must equal it
  let player = walletMode ? (c.player ? getAddress(c.player) : null) : getAddress(c.player || playerWallet?.address || (() => { throw new Error('config.player or config.playerKey required'); })());
  const skKey = () => `ogx:sk:${chainId}:${player.toLowerCase()}`;
  let walletKeys = null, wallet = null, boundKeyAddr = null, bindingKnown = false;
  const gestures = createGestures({ E, now: c.now || (() => Date.now()), ttlMs: c.gestureTtlMs });
  const keyWallets = new Map();
  let sessionWallet = null;
  function loadSession() {
    if (sessionWallet) return sessionWallet;
    let pk = c.sessionKeyPk;
    if (!pk) { try { pk = storage.getItem(skKey()); } catch { pk = null; } }
    if (!pk) { pk = Wallet.createRandom().privateKey; try { storage.setItem(skKey(), pk); } catch { /* memory only */ } }
    sessionWallet = new Wallet(pk);
    return sessionWallet;
  }
  const playerSigner = playerWallet && { address: playerWallet.address, wallet: playerWallet };
  const sessionSigner = () => {
    if (c.sessionSame && playerSigner) return playerSigner;
    if (walletMode) {
      // wallet mode: the key bound on chain to the ACTIVE run, else the newest in the durable list (X2)
      // "the live on-chain binding has not been read yet" -> no raw signer may be chosen (a cold reload would pick the newest key by default)
      if (!bindingKnown) throw E('network', 'Still checking which game key this run uses. Try again.');
      if (!walletKeys) throw E('wallet_unavailable', 'Connect the wallet first.');
      const e = walletKeys.current(boundKeyAddr);
      // "the active run is bound to a key this browser does not hold" -> it is played elsewhere (continue there, or Move run); never sign with another key
      if (boundKeyAddr && (!e || lc(e.address) !== lc(boundKeyAddr))) throw E(e || walletKeys.derived() ? 'legacy_run_elsewhere' : 'key_locked');
      if (!e) throw E('key_locked');
      if (!keyWallets.has(e.address)) keyWallets.set(e.address, new Wallet(e.pk));
      return { address: e.address, wallet: keyWallets.get(e.address) };
    }
    const w = loadSession();
    return { address: w.address, wallet: w };
  };
  const tx = new TxManager({
    provider, chainId, kernel: kernelAddr, storage, GameError: GE, owner: c.owner || `tab-${Math.random().toString(36).slice(2)}`,
    leaseTtlMs: c.leaseTtlMs ?? 120_000, pollMs: c.pollMs, receiptTimeoutMs: c.receiptTimeoutMs, rebroadcastRounds: c.rebroadcastRounds ?? 2,
    tipWei: c.tipWei ?? 1_000_000n, ...(c.maxFeeCeilingWei != null ? { maxFeeCeilingWei: BigInt(c.maxFeeCeilingWei) } : {}), faults: c.faults || {}, now: c.now || (() => Date.now()),
    ...(c.locks !== undefined ? { locks: c.locks } : {}), ...(c.browser !== undefined ? { browser: c.browser } : {}), ...(c.singleProcess ? { singleProcess: true } : {}),
  });

  const lc = (a) => String(a).toLowerCase();
  function checkPlayer(p) {
    // "wallet mode and connect() has not given us a player yet" -> refuse (no wallet, no player)
    if (!player) throw E('wallet_unavailable', 'Connect the wallet first.');
    if (p !== undefined && p !== null && c.strictPlayer && lc(p) !== lc(player)) throw E('bad_player');
  }
  async function engine(blockTag = 'latest') {
    if (!engineAddr) engineAddr = await kernel.engine({ blockTag });
    return new Contract(engineAddr, ABI.Engine, provider);
  }
  const wrapRpc = async (fn) => {
    try { return await fn(); } catch (e) {
      if (e instanceof GE || e?.crash) throw e;
      throw mapError(e);
    }
  };

  // ---------------------------------------------------------------- error mapping
  function mapError(e, ctx = {}) {
    if (e instanceof GE || e?.crash) return e;
    if (isRejected(e)) return E('user_rejected');
    const data = revertData(e);
    if (data) {
      const d = decodeRevert(data);
      if (d) return fromRevert(d);
    }
    if (isNetworkError(e)) return E('network');
    return E('network', `${MESSAGES.network} (${String(e?.shortMessage || e?.message || e).slice(0, 120)})`);
  }
  function fromRevert(d, to) {
    const code = d.name === 'WrongRun' && to && (!c.bribes || lc(to) !== lc(c.bribes))
      ? 'run_changed' : REVERT_CODE[d.name];
    const err = E(code || 'tx_failed', `${MESSAGES[code] || MESSAGES.tx_failed} [${d.name}]`);
    err.revert = d;
    return err;
  }
  /** a mined revert: replay the call at the block before to get the named error */
  async function replayRevert(rec) {
    try {
      await provider.call({ from: rec.signer, to: rec.to, data: rec.data, value: BigInt(rec.value), gasLimit: BigInt(rec.gasLimit) }, rec.receipt.blockNumber - 1);
    } catch (e) {
      const data = revertData(e);
      const d = data && decodeRevert(data);
      if (d) return fromRevert(d, rec.to);
    }
    return E('tx_failed', `${MESSAGES.tx_failed} (tx ${rec.hash}, status 0)`);
  }
  /** eth_call preflight: a named revert costs no gas */
  async function preflight(from, to, data, value = 0n) {
    try { await provider.call({ from, to, data, value, gasLimit: 30_000_000n }); }
    catch (e) {
      const dd = revertData(e); const d = dd && decodeRevert(dd);
      if (d) throw fromRevert(d, to);
      if (isNetworkError(e)) throw E('network');
      // unknown failure: do not block the send (the receipt path decodes it)
    }
  }

  // ---------------------------------------------------------------- reads
  /** One screen = one block: the block is resolved ONCE (unless the caller pins one) and every eth_call of the read carries it. s.block = that block. */
  async function readState(who = player, blockTag, minBlock = 0) {
    const live = blockTag === undefined;
    // minBlock: never read below a block we already KNOW exists (a receipt's block). The public RPC is load-balanced over nodes about one block
    // apart, so eth_blockNumber can name N while our own tx sits in N+1 (playtest 1 Dec: prep "not_ready" with all three thinks mined)
    if (blockTag === undefined) { const h = await head(); blockTag = minBlock > h ? minBlock : h; }
    const eng = await engine(blockTag);
    const o = { blockTag };
    const [v, pm, shown] = await Promise.all([lens.playerView(who, o), eng.playMode(who, o), eng.shownGuard(who, o)]);
    const st = { ...normView(v, pm, shown), block: blockTag };
    // wallet mode: a live read of OUR player shows which key the chain bound to the active / pending run -> that key is the one in use (X2)
    if (walletMode && live && lc(who) === lc(player)) {
      // "a run is active or waiting on a rescue and the chain names its key" -> that key is in use; "no live run" -> no binding (newest key)
      boundKeyAddr = st.run.started && (st.run.status === 0 || st.run.status === PENDING) && st.sessionKey !== ZeroAddress ? st.sessionKey : null;
      bindingKnown = true;
    }
    return st;
  }
  /** briefing at the block of the state it decorates (s.block) unless a tag is given */
  async function readBriefing(s, blockTag = s?.block ?? 'latest') {
    try {
      const b = await lens.briefing(player, { blockTag });
      return shapeBriefing(s, b, c.showForecastHint);
    } catch (e) {
      const d = revertData(e) && decodeRevert(revertData(e));
      if (d && (d.name === 'NotReady' || d.name === 'NoLiveRun')) return null;
      throw mapError(e);
    }
  }
  const head = () => provider.getBlockNumber();

  function thinkLimit(s, g) {
    const floor = s.thinkGasFloor[g] ?? 0n;
    let lim = floor + GAS.THINK_MARGIN_OVER_FLOOR;
    const meas = GAS.THINK_MEASURED_MAX[s.playMode];
    if (meas > lim) lim = meas;
    lim += GAS.THINK_EXTRA;
    return lim > GAS.THINK_CAP ? GAS.THINK_CAP : lim;
  }

  // ---------------------------------------------------------------- public: reads
  async function health() {
    const out = { ok: false, reason: 5, closedToNewCommits: false, canStartNew: false, canFinishPending: false };
    try {
      // startup speed: the reads go in 3 parallel rounds (chain + block | code + isOpen + edition | set), not 6 serial ones. Every result is
      // still checked in the old order, so a wrong chain, missing code or a failing read gives exactly the old answer.
      // start(): a read that throws at once still becomes a rejection judged at its old place; reads never awaited are not "unhandled"
      const start = (f) => { const p = Promise.resolve().then(f); p.catch(() => {}); return p; };
      const cidP = start(() => provider.send('eth_chainId', []));
      const blkP = start(() => provider.getBlock('latest'));     // the ONE block of this health read: every call below carries blk.number
      const cid = Number(BigInt(await cidP));
      if (cid !== chainId) return { ...out, reason: 4 };          // judged first: a wrong chain never surfaces as a block error
      const blk = await blkP;
      const o = { blockTag: blk.number };
      const codesP = Promise.all([kernelAddr, c.lens, c.brains].map((adr) => start(() => provider.getCode(adr, blk.number))));
      const openP = start(() => kernel.isOpen(o)), edP = start(() => kernel.getEdition(c.editionId, o));   // judged only once the code exists
      const [kc, lc_, bc] = await codesP;
      if (kc === '0x' || lc_ === '0x' || bc === '0x') return out;
      out.canRecover = true;   // the contracts exist: a run in progress can always be inspected and forfeited / its rescue resolved
      const open = await openP;
      const ed = await edP;
      const setId = Number(ed.brainsSetId);
      const [setOpen, retired] = setId ? await Promise.all([brains.isSetOpen(setId, o), brains.isRetired(setId, o)]) : [true, false];
      const needGas = [0, 1, 2].reduce((m, i) => (GAS.THINK_MEASURED_MAX[i] > m ? GAS.THINK_MEASURED_MAX[i] : m), 0n) + GAS.THINK_EXTRA;
      const gasOk = BigInt(blk.gasLimit) >= needGas;
      out.closedToNewCommits = !open;
      out.canFinishPending = !retired && gasOk;      // reveal / forfeit / rescue still work while closed; thinks stop only when pins changed
      out.canStartNew = open && ed.open && setOpen && !retired && gasOk;
      out.details = { block: blk.number, open, editionOpen: !!ed.open, setOpen, retired, blockGasLimit: String(blk.gasLimit), thinkNeeds: String(needGas) };
      out.reason = retired ? 3 : !gasOk ? 6 : !open ? 1 : !(ed.open && setOpen) ? 2 : 0;
      out.ok = out.reason === 0;
      return out;
    } catch { return out; }
  }

  async function map() { return mapInfo(); }

  /** habit = the move played most; ties keep the earlier of A,S,R,H (strict >); null when no move was ever counted. counts are indexed A,R,S,H (MOVE_ID) */
  const HABIT_ORDER = ['A', 'S', 'R', 'H'];
  function habitOf(moves) {
    if (!moves.some((x) => x > 0)) return null;
    return HABIT_ORDER.reduce((a, l) => (moves[MOVE_ID[l]] > moves[MOVE_ID[a]] ? l : a), 'A');
  }
  const withBlock = (o, block) => Object.defineProperty(o, 'block', { value: block, enumerable: false });   // non-enumerable: the UI golden shapes stay exact

  async function career(who) {
    checkPlayer(who);
    if (c.devLogScan) return careerLogScan();
    return wrapRpc(async () => {
      const block = await head();                                   // one block, one eth_call
      const v = await lens.careerView(player, { blockTag: block });
      const best = Number(v.best);
      const moves = [...v.moves].map(Number);
      return withBlock({ runs: Number(v.runs), escapes: Number(v.escapes), best: best === 255 || best === 0 ? null : best, habit: habitOf(moves) }, block);
    });
  }

  /** S34 winning streaks: per mode {cur, best} (cur as the rules count it NOW: Lens.streakView masks a lost run's streak before the
   *  next start resets it on chain), lastMode = the mode of the latest run. 255 means 255 or more. One eth_call. */
  async function streaks(who) {
    checkPlayer(who);
    return wrapRpc(async () => {
      const block = await head();
      const v = await lens.streakView(player, { blockTag: block });
      const out = {};
      MODES.forEach((m, i) => { out[m] = { cur: Number(v.cur[i]), best: Number(v.best[i]) }; });
      out.lastMode = MODES[Number(v.lastMode)] ?? MODES[0];
      return withBlock(out, block);
    });
  }
  /** S34 top-10 board of `mode` ('easy' | 'medium' | 'hard'): [{rank, player, score}], rank 1 first, empty ranks left out. One eth_call. */
  async function leaderboard(mode) {
    const pm = MODES.indexOf(mode);
    if (pm < 0) throw E('bad_mode', 'Mode must be easy, medium or hard.');
    return wrapRpc(async () => {
      const block = await head();
      const [players, scores] = await lens.leaderboard(pm, { blockTag: block });
      const entries = [];
      for (let i = 0; i < 10; i++) {
        if (players[i] === ZeroAddress) continue;
        entries.push({ rank: entries.length + 1, player: players[i], score: Number(scores[i]) });
      }
      return withBlock({ mode, entries }, block);
    });
  }

  /** dev only (config.devLogScan): the old log scan. One getLogs per logChunk blocks from deployBlock; a public RPC cannot afford it. */
  async function careerLogScan() {
    return wrapRpc(async () => {
      const tr = kIface.getEvent('TurnResolved'), rs = kIface.getEvent('RunStarted');
      const topic1 = zeroPadValue(player, 32);
      const last = await head();
      const logs = [];
      for (let from = c.deployBlock; from <= last; from += c.logChunk) {
        const to = Math.min(last, from + c.logChunk - 1);
        const got = await provider.getLogs({ address: kernelAddr, fromBlock: from, toBlock: to, topics: [[tr.topicHash, rs.topicHash], topic1] });
        logs.push(...got);
      }
      let started = 0, escapes = 0, best = null; const moves = [0, 0, 0, 0];
      for (const l of logs) {
        const p = kIface.parseLog(l);
        if (p.name === 'RunStarted') started++;
        else {
          moves[Number(p.args.move)]++;
          if (Number(p.args.status) === 1) { escapes++; const t = Number(p.args.turn) + 1; best = best === null ? t : Math.min(best, t); }
        }
      }
      const s = await readState(player, last);
      const open = s.run.runId && s.run.status === 0 ? 1 : 0;       // the live run is not a finished run
      const runs = Math.max(0, started - open);
      return withBlock({ runs, escapes, best, habit: runs && moves.some((x) => x) ? habitOf(moves) : null }, last);
    });
  }

  async function run(who) {
    checkPlayer(who);
    return wrapRpc(async () => {
      const s = await readState();
      const r = runInfo(s);
      if (!r) return withBlock({ briefing: null, run: null }, s.block);
      const out = { briefing: null, run: r };
      if (r.status === 'rescue_pending') { out.rescue = rescueView(s, s.block); return withBlock(out, s.block); }
      if (r.status !== 'active') return withBlock(out, s.block);
      out.briefing = await readBriefing(s);
      if (!out.briefing) out.prep = { ok: false, needed: true, readyMask: s.readyMask, reason: 'not_ready' };   // run() never spends gas: call ensureReady()
      return withBlock(out, s.block);
    });
  }

  // ---------------------------------------------------------------- commit hash (Kernel: 8 words)
  // ---- sealed moves (Codex r31 d): the salt + move are DURABLE before any commit is broadcast. commitHash() writes the record (it is the
  // only call that sees the salt); commit(h) refuses to broadcast a hash with no sealed record. Bound to chain/kernel/player/run/turn/edition.
  const sealKeyOf = () => `ogx:seal:${chainId}:${kernelAddr.toLowerCase()}:${player.toLowerCase()}`;
  const SEAL_KEEP = 16, SEAL_KEEP_COMMITTED = 4;
  function seals() { try { const r = storage.getItem(sealKeyOf()); return r ? JSON.parse(r) : []; } catch { return []; } }
  /** write + read back (silent write loss = failure). Retention (Codex r33): a COMMITTED seal is never evicted by hashing other candidates;
   *  only the newest SEAL_KEEP uncommitted and SEAL_KEEP_COMMITTED committed records are kept. */
  /** write, then read back the FULL expected record (Codex r34: a silently lost committed=true promotion must also fail) */
  function writeSeals(l, want) {
    const committed = l.filter((x) => x.committed).slice(-SEAL_KEEP_COMMITTED);
    const loose = l.filter((x) => !x.committed).slice(-SEAL_KEEP);
    try { storage.setItem(sealKeyOf(), JSON.stringify([...committed, ...loose])); } catch { /* checked below */ }
    const back = seals().find((x) => x.h === want.h);
    if (!back || JSON.stringify(back) !== JSON.stringify(want)) throw E('bad_commit', 'Could not store the sealed move durably; nothing was sent.');
    return back;
  }
  function putSeal(rec) {
    const prev = seals();
    const old = prev.find((x) => x.h === rec.h);
    const want = { ...rec, committed: !!old?.committed };
    writeSeals([...prev.filter((x) => x.h !== rec.h), want], want);
  }
  function markCommitted(h) {
    const l = seals();
    const i = l.findIndex((x) => x.h === h);
    const want = { ...l[i], committed: true };
    l[i] = want;
    writeSeals(l, want);
  }
  const sealOf = (h) => seals().find((x) => x.h === lc(h)) || null;
  /** The sealed move of the live run's CURRENT committed turn (after a reload), or null. Never guesses: chain commit hash must match. */
  async function sealedMove(who) {
    checkPlayer(who);
    return wrapRpc(async () => {
      const s = await readState();
      if (!s.run.runId || !s.run.committed) return null;
      let r = sealOf(s.commitHash);
      // "no seal record here, and the run is bound to OUR derived key" -> rebuild it: only an exact match with the live commit hash counts (§3.7)
      if (!r) {
        const d = derivedInUse();
        const got = d && lc(s.sessionKey) === lc(d.address) ? recoverSeal(d.saltSecret, { chainId, kernel: kernelAddr, player, runId: s.run.runId, turn: s.run.turn, editionId: Number(s.editionId), keyVersion: d.keyVersion }, s.commitHash) : null;
        if (!got) return null;
        putSeal({ h: got.h, runId: s.run.runId, turn: s.run.turn, move: got.move, salt: lc(got.salt), edition: Number(s.editionId), chainId, kernel: kernelAddr, player, at: Date.now() });
        markCommitted(got.h);
        r = sealOf(got.h);
      }
      if (!r || r.runId !== s.run.runId || r.turn !== s.run.turn || r.chainId !== chainId || lc(r.kernel) !== lc(kernelAddr) || r.edition !== Number(s.editionId)) return null;
      return { runId: r.runId, turn: r.turn, move: LETTER[r.move] ?? r.move, salt: r.salt, h: r.h, edition: r.edition };
    });
  }

  /** keccak256(abi.encode(player, runId, turn, move, salt, chainid, kernel, editionId)); editionId is READ from the chain for this player's run. */
  async function commitHash(who, runId, turn, move, salt) {
    checkPlayer(who);
    if (c.requireDurableSeal && (!c.storage || c.storage.processLocal)) {
      throw E('storage_unavailable', 'Browser storage is unavailable. Your move was not sent.');
    }
    return wrapRpc(async () => {
      const mv = typeof move === 'string' && move in MOVE_ID ? MOVE_ID[move] : Number(move);
      if (!(mv >= 0 && mv <= 3)) throw E('illegal_move');
      if (!B32.test(salt)) throw E('bad_commit');
      const cid = BigInt(await provider.send('eth_chainId', []));
      if (Number(cid) !== chainId) throw E('wrong_chain');
      const live = Number(await kernel.runEdition(player));
      // "this run is played with the derived key" -> the salt MUST be the derived one (it survives a storage wipe, §3.7); a random salt is refused
      const want = await derivedSaltFor(runId, turn, mv, live);
      if (want && lc(salt) !== lc(want)) throw E('bad_commit', 'The move salt is not the one this game key derives; nothing was sent.');
      const h = lc(hashOf(player, runId, turn, mv, salt, cid, kernelAddr, live));
      putSeal({ h, runId: Number(runId), turn: Number(turn), move: mv, salt: lc(salt), edition: live, chainId, kernel: kernelAddr, player, at: Date.now() });
      return h;
    });
  }
  /** the derived key's entry when it is the key in use for the live run, else null (legacy run, dev mode, locked) */
  function derivedInUse() {
    if (!walletMode || !walletKeys || !bindingKnown) return null;
    const d = walletKeys.derived();
    const e = walletKeys.current(boundKeyAddr);
    // "the live run is bound to another key" -> that key's salts are not ours to derive
    if (boundKeyAddr && (!e || lc(e.address) !== lc(boundKeyAddr))) return null;
    return d && e && lc(e.address) === lc(d.address) ? d : null;
  }
  /** salt = HMAC(saltSecret, run/turn/edition/move) for a derived-key run; null for a legacy / non-wallet run (the UI then uses a random salt) */
  async function derivedSaltFor(runId, turn, mv, edition) {
    const d = derivedInUse();
    if (!d) return null;
    const ed = edition ?? Number(await kernel.runEdition(player));
    return lc(saltOf(d.saltSecret, { chainId, kernel: kernelAddr, player, runId: Number(runId), turn: Number(turn), editionId: ed, move: mv, keyVersion: d.keyVersion }));
  }
  /** public: the salt the UI must seal this move with, or null (use a random salt) */
  async function moveSalt(runId, turn, move) {
    const mv = typeof move === 'string' && move in MOVE_ID ? MOVE_ID[move] : Number(move);
    if (!(mv >= 0 && mv <= 3)) throw E('illegal_move');
    return wrapRpc(() => derivedSaltFor(runId, turn, mv));
  }
  const hashOf = (p, runId, turn, mv, salt, cid, k, edition) =>
    keccak256(coder.encode(['address', 'uint32', 'uint8', 'uint8', 'bytes32', 'uint256', 'address', 'uint16'], [p, runId, turn, mv, salt, cid, k, edition]));

  // ---------------------------------------------------------------- thinks (ensureReady)
  function receiptLogs(rec) { return provider.getTransactionReceipt(rec.hash).then((r) => r?.logs || []); }

  /** Brains.Thought of a think receipt -> {guard, turn, top, second, conf} (the forecast that was cached), null if the log is missing */
  async function thoughtOf(rec) {
    for (const l of await receiptLogs(rec)) {
      if (lc(l.address) !== lc(c.brains)) continue;
      let p; try { p = bIface.parseLog(l); } catch { continue; }
      if (p?.name === 'Thought') return { guard: Number(p.args.guard), turn: Number(p.args.turn), top: Number(p.args.top), second: Number(p.args.second), conf: Number(p.args.conf) };
    }
    return null;
  }

  /** Explicit pipeline: submit the missing thinks sequentially by nonce WITHOUT waiting per receipt, then confirm all. Spends gas, so it is never implicit in run(). */
  const ensureReady = (who, expectedRunId) => ensureReadyFor(who, expectedRunId);   // expectedRunId: sends only for that run, else { ok:false, reason:"run_changed" }
  /** expectedRunId (internal, finishReveal's replay path): the run the receipt belongs to. Before SIGNING each think the LIVE runId must still equal it, else stop with { ok:false, reason:'run_changed' } and sign nothing more. */
  async function ensureReadyFor(who, expectedRunId, includeThoughts = true, minBlock = 0) {
    checkPlayer(who);
    const sg = sessionSigner();
    return wrapRpc(() => tx.withSigner(sg, async (ctx) => {
      const s = await readState(player, undefined, minBlock);      // not before the reveal / start / pay that this prep follows
      if (s.run.status === PENDING) throw E('run_pending');
      if (!s.run.runId || s.run.status !== 0) throw E('no_run');
      if (expectedRunId !== undefined && s.run.runId !== expectedRunId) return { ok: false, reason: 'run_changed', readyMask: s.readyMask };   // the live run is not the run this prep is for
      // "the sealed turn's reveal window already closed" -> no think can help any more: send nothing, surface Forfeit (product check r-0dab0071 #5)
      if (s.run.committed && (await head()) > s.run.commitBlock + WINDOW) { const e = E('window_closed'); e.runId = s.run.runId; e.turn = s.run.turn; throw e; }
      const missing = [0, 1, 2].filter((g) => !((s.readyMask >> g) & 1));
      const recs = [];
      let runChanged = false;
      // Identity checks only need the Kernel run ID. Avoid fetching the full Lens view and
      // mode metadata before each send while keeping both existing signing fences.
      const hasExpectedRun = async () => Number((await kernel.getRun(player)).runId) === expectedRunId;
      const submitStart = timingStart();
      let remainingGas = missing.reduce((t, g) => t + thinkLimit(s, g), 0n);   // checked once up front: one clean no_funds, never a half-sent pipeline
      for (const g of missing) {
        if (expectedRunId !== undefined) {            // fresh read right before each signature: a startRun can land between the reads and the sends
          if (!(await hasExpectedRun())) { runChanged = true; break; }
        }
        // the identity the player SAW (this read): a delayed tx for run r / turn t reverts WrongRun / WrongTurn instead of acting on a later turn
        const data = bIface.encodeFunctionData('think', [player, g, s.run.runId, s.run.turn]);
        // the signing boundary: the fee RPCs run between the read above and the signature, so the tx layer asks again right before signing (C6d)
        const beforeSign = expectedRunId === undefined ? undefined : hasExpectedRun;
        let rec;
        try {
          rec = await ctx.sendNoWait({ key: `think|${s.run.runId}|${s.run.turn}|${s.revision}|${g}`, kind: 'think', to: c.brains, data,
            gasLimit: thinkLimit(s, g), needGas: remainingGas, runId: s.run.runId, turn: s.run.turn, guard: g, editionId: s.editionId, args: { g, revision: s.revision }, beforeSign });
        } catch (e) { if (e.code === 'run_changed') { runChanged = true; break; } throw e; }
        recs.push({ g, rec });
        remainingGas -= thinkLimit(s, g);
      }
      timingEnd("forecast:submit", submitStart);
      const confirmStart = timingStart();
      const results = [];
      let firstErr = null;
      let seenBlock = 0;                                        // the newest block that holds one of our thinks
      for (const { g, rec } of recs) {
        try {
          const done = await ctx.settle(rec);
          if (done.receipt?.blockNumber > seenBlock) seenBlock = Number(done.receipt.blockNumber);
          if (done.receipt.status === 1) results.push({ g, ok: true, hash: done.hash, gasUsed: done.receipt.gasUsed, thought: includeThoughts ? await thoughtOf(done) : null });
          else {
            const er = await replayRevert(done);
            if (er.revert?.name === 'AlreadyThought') results.push({ g, ok: true, already: true, hash: done.hash });
            else { results.push({ g, ok: false, code: er.code }); firstErr = firstErr || er; }
          }
        } catch (e) { results.push({ g, ok: false, code: e.code }); firstErr = firstErr || mapError(e); }
      }
      timingEnd("forecast:confirm", confirmStart);
      if (runChanged) return { ok: false, reason: 'run_changed', readyMask: null, results };   // thinks already sent were settled above; nothing further was signed
      const after = await readState(player, undefined, seenBlock);   // at or above the block of our last think
      if (after.readyMask !== 7 && !firstErr) firstErr = E('not_ready');
      if (firstErr) { firstErr.prep = { readyMask: after.readyMask, results, block: after.block }; throw firstErr; }
      return { ok: true, readyMask: after.readyMask, thought: missing, results, gasLimits: missing.map((g) => String(thinkLimit(s, g))), block: after.block };
    }));
  }
  async function prepSafe(expectedRunId, minBlock = 0) {
    try {
      const r = await ensureReadyFor(undefined, expectedRunId, false, minBlock);
      if (r.ok === false) return { ok: false, reason: r.reason, readyMask: r.readyMask };
      return { ok: true, readyMask: r.readyMask, block: r.block };
    }
    catch (e) { return { ok: false, code: e.code, message: e.message, readyMask: e.prep?.readyMask ?? null, block: e.prep?.block, retry: () => ensureReadyFor(undefined, expectedRunId, true, minBlock) }; }
  }

  // autoPrep:false = the UI calls ensureReady() itself (start / reveal / pay then return briefing null + prep.skipped)
  const prepAuto = (expectedRunId, minBlock = 0) => (c.autoPrep === false ? Promise.resolve({ ok: false, skipped: true }) : prepSafe(expectedRunId, minBlock));

  async function think(who, g) {
    checkPlayer(who);
    if (!Number.isInteger(g) || g < 0 || g > 2) throw E('bad_chip');
    return wrapRpc(async () => {
      let s = await readState();
      if (s.run.runId && s.run.status === 0 && ((s.readyMask >> g) & 1)) return { g, ready: true };
      const sg = sessionSigner();
      return tx.withSigner(sg, async (ctx) => {
        s = await readState();
        if (s.run.status === PENDING) throw E('run_pending');
        if (!s.run.runId || s.run.status !== 0) throw E('no_run');
        if ((s.readyMask >> g) & 1) return { g, ready: true };
        const data = bIface.encodeFunctionData('think', [player, g, s.run.runId, s.run.turn]);   // seen identity (H7)
        const done = await ctx.send({ key: `think|${s.run.runId}|${s.run.turn}|${s.revision}|${g}`, kind: 'think', to: c.brains, data, gasLimit: thinkLimit(s, g),
          runId: s.run.runId, turn: s.run.turn, guard: g, editionId: s.editionId, args: { g, revision: s.revision } });
        if (done.receipt.status !== 1) {
          const er = await replayRevert(done);
          if (er.revert?.name !== 'AlreadyThought') throw er;
        }
        return { g, ready: true };
      });
    });
  }

  // ---------------------------------------------------------------- start
  async function startRun(who, mode, setId, opts = {}) {
    checkPlayer(who);
    const pm = MODES.indexOf(mode);
    if (pm < 0) throw E('bad_mode');
    if (walletMode) return startRunWallet(pm, opts);
    if (!playerSigner) throw E('user_rejected', 'No wallet signer configured (config.playerKey).');
    const res = await wrapRpc(async () => {
      let s = await readState();
      const h = await head();
      if (s.run.started && s.run.status === 0) throw E('run_active');
      if (s.run.status === PENDING && h <= s.pendingUntil) throw E('run_pending');
      const sk = sessionSigner();
      const sameSigner = lc(sk.address) === lc(playerSigner.address);
      const key = sameSigner ? ZeroAddress : sk.address;
      const next = s.run.runId + 1;
      return tx.withSigner(playerSigner, async (ctx) => {
        // 1) one funding transfer to the session key (only when it cannot pay for a run: 24 turns x (3 thinks + commit + reveal) at the current fee)
        let funded = null;
        if (!sameSigner) {
          const fees = await tx.fees();
          const need = fundingNeed({ pm, maxFeePerGas: fees.maxFeePerGas, thinksPerTurn: c.thinksPerTurn });     // half the worst case upfront + 3 thinks reserved
          const bal = await tx.balanceOf(sk.address);
          if (bal < need) {
            const top = fundTop({ need, bal, fundWei: c.fundWei, maxFundWei: c.maxFundWei, E });
            const f = await ctx.send({ key: `fund|${next}`, kind: 'fund', to: sk.address, data: '0x', value: top - bal, gasLimit: 21_000n, runId: next, args: { to: sk.address } });
            if (f.receipt.status !== 1) throw await replayRevert(f);
            funded = { hash: f.hash, wei: String(top - bal) };
          }
        }
        // 2) startRun registers the key and its expiry in the same transaction
        const expiry = (await head()) + c.keyBlocks;
        const data = kIface.encodeFunctionData('startRun(address,uint40,uint16,uint8,uint32)', [key, sameSigner ? 0 : expiry, c.editionId, pm, s.run.runId]);   // s.run.runId = the previous run the player SAW (H7)
        await preflight(player, kernelAddr, data);
        const st = await ctx.send({ key: `start|${next}`, kind: 'start', to: kernelAddr, data, gasLimit: GAS.START, runId: next, editionId: c.editionId, args: { pm, key, expiry } });
        if (st.receipt.status !== 1) throw await replayRevert(st);
        const logs = await receiptLogs(st);
        let runId = null, playMode = null;
        for (const l of logs) {
          if (lc(l.address) !== lc(kernelAddr)) continue;
          let p; try { p = kIface.parseLog(l); } catch { continue; }
          if (p?.name === 'RunStarted') runId = Number(p.args.runId);
          if (p?.name === 'RunMode') playMode = Number(p.args.playMode);
        }
        if (runId === null) throw E('tx_failed', 'startRun mined without a RunStarted log');
        if (playMode !== pm) throw E('tx_failed', `startRun mined with play mode ${playMode}, asked for ${pm}`);
        return { runId, playMode, funded, tx: { hash: st.hash, gasUsed: st.receipt.gasUsed, block: st.receipt.blockNumber } };
      });
    });
    const prep = await prepAuto(undefined, Number(res.tx?.block || 0));
    // the run is MINED: a read that cannot reach the floor block (every node behind) falls back to the plain live read, never a throw (Codex 9875cfbb)
    const s2 = await readState(player, undefined, Math.max(prep.block || 0, Number(res.tx?.block || 0))).catch(() => readState());
    // read even if prep reported a failure (the Lens refuses with NotReady until all three guards are ready); the run is MINED here, so a failed
    // read is null (prepare() retries), never a throw
    const briefing = await readBriefing(s2).catch(() => null);
    return { runId: res.runId, briefing, run: runInfo(s2), prep, playMode: res.playMode, tx: res.tx, funded: res.funded };
  }

  // ---------------------------------------------------------------- commit
  async function commit(who, h) {
    checkPlayer(who);
    if (!B32.test(String(h))) throw E('bad_commit');
    h = String(h).toLowerCase();
    const sg = sessionSigner();
    return wrapRpc(() => tx.withSigner(sg, async (ctx) => {
      const prior = ctx.ledger.byKey(`commit|${h}`);
      if (prior && prior.state !== 'mined') {
        const done = await ctx.settle(prior);
        return commitResult(done);
      }
      if (prior && prior.receipt.status === 1) return commitResult(prior);
      const s = await readState();
      if (s.run.status === PENDING) throw E('run_pending');
      if (!s.run.runId || s.run.status !== 0) throw E('no_run');
      if (s.run.committed) {
        if (lc(s.commitHash) === h) return { commitBlock: s.run.commitBlock, already: true };
        throw E('run_active', 'A different move is already sealed for this turn.');
      }
      const seal = sealOf(h);
      if (!seal || seal.runId !== s.run.runId || seal.turn !== s.run.turn || seal.edition !== Number(s.editionId))
        throw E('bad_commit', 'This move was not sealed for the current run and turn (call commitHash first); nothing was sent.');
      markCommitted(h);                                      // durable + protected from eviction BEFORE the commit is signed
      // expected identity = the run / turn the SEAL (hence the hash) was made for: a late duplicate of this tx after the turn resolved reverts
      // WrongTurn on chain instead of parking an unrevealable hash (Kernel commit(player, h, expectedRunId, expectedTurn))
      const data = kIface.encodeFunctionData('commit', [player, h, seal.runId, seal.turn]);
      await preflight(sg.address, kernelAddr, data);
      // the balance check covers the WHOLE turn (commit + reveal + the next turn's thinks), so a move is never sealed on chain without the gas to finish
      // the turn: a short key gets no_funds HERE (Fund session, nothing sent) instead of after the commit (1 Dec, Codex fd662ec2)
      // the thinks at the gas limits they are really sent with (thinkLimit: chain floor + margin, measured max, capped), not the measured gas (Codex 5c5570d4)
      const turnGas = GAS.COMMIT + GAS.REVEAL + [0, 1, 2].reduce((t, g) => t + thinkLimit(s, g), 0n);
      const done = await ctx.send({ key: `commit|${h}`, kind: 'commit', to: kernelAddr, data, gasLimit: GAS.COMMIT, needGas: turnGas, runId: s.run.runId, turn: s.run.turn, editionId: s.editionId, args: { h } });
      return commitResult(done);
    }));
    async function commitResult(done) {
      if (done.receipt.status !== 1) throw await replayRevert(done);
      return { commitBlock: done.receipt.blockNumber, hash: done.hash };
    }
  }

  // ---------------------------------------------------------------- reveal
  async function waitForBlock(target, lease) {
    for (let i = 0; ; i++) {
      if (lease) lease.refresh();
      const h = await head();
      if (h >= target) return h;
      if (c.devMine) await c.devMine(target - h);
      else if (i > 600) throw E('network');
      else await sleep(c.pollMs);
    }
  }

  async function reveal(who, move, salt) {
    checkPlayer(who);
    if (!(move in MOVE_ID) || !B32.test(String(salt))) throw E('bad_reveal');
    salt = String(salt).toLowerCase();
    const mv = MOVE_ID[move];
    const sg = sessionSigner();
    const start = timingStart();
    const done = await wrapRpc(() => tx.withSigner(sg, async (ctx) => {
      const key = `reveal|${salt}`;
      let rec = ctx.ledger.byKey(key);
      if (rec && rec.state !== 'mined') rec = await ctx.settle(rec);
      else if (!rec || rec.receipt.status !== 1) {
        const s = await readState();
        if (s.run.status === PENDING) throw E('run_pending');
        if (!s.run.runId || s.run.status !== 0) throw E('no_run');
        if (!s.run.committed) throw E('no_commit');
        // commit -> reveal at block >= commitBlock + 2 (the seed block commitBlock + 1 must exist)
        const h = await waitForBlock(s.run.commitBlock + 2, ctx.lease);
        if (h > s.run.commitBlock + WINDOW) { const e = E('window_closed'); e.runId = s.run.runId; e.turn = s.run.turn; throw e; }   // run/turn: the UI offers Forfeit
        const data = kIface.encodeFunctionData('reveal', [player, mv, salt]);
        await preflight(sg.address, kernelAddr, data);
        rec = await ctx.send({ key, kind: 'reveal', to: kernelAddr, data, gasLimit: GAS.REVEAL, runId: s.run.runId, turn: s.run.turn, editionId: s.editionId, args: { move, salt } });
      }
      if (rec.receipt.status !== 1) throw await replayRevert(rec);
      return rec;
    }));
    // ---- the reveal is a SUCCESS from here on (Codex r31 e). Anything below that fails is returned as a separately retryable decodeError,
    // never as a reveal failure: the tx is mined and must not be re-sent. retryDecode() (or calling reveal() again) re-reads without a tx.
    timingEnd("reveal:submit-and-receipt", start);
    const readStart = timingStart();
    c.onResultStage?.("Reading result");
    const result = await finishReveal(done);
    timingEnd("reveal:reads-and-next-turn-prep", readStart);
    return result;
  }

  async function finishReveal(done, prepareNext = true) {
    const block = done.receipt.blockNumber;
    const txOut = { hash: done.hash, gasUsed: done.receipt.gasUsed, block };
    let out;
    const decodeStart = timingStart();
    try {
      out = await wrapRpc(async () => {
        const logs = await receiptLogs(done);
        // cold replay: the Engine address must be known BEFORE the logs are parsed (TurnDetail is the Engine's log), pinned to the reveal block.
        // A failed read is not fatal: the detail stays null and buildEvent marks the detail fields UNAVAILABLE for a Medium/Hard run.
        if (!engineAddr) { try { await engine(block); } catch { /* retried by the state reads below */ } }
        let tr = null, detail = null, offered = null;
        for (const l of logs) {
          const a = lc(l.address);
          if (a === lc(kernelAddr)) {
            let p; try { p = kIface.parseLog(l); } catch { continue; }
            if (p?.name === 'TurnResolved') tr = { runId: Number(p.args.runId), turn: Number(p.args.turn), move: Number(p.args.move), status: Number(p.args.status), room: Number(p.args.room), catches: Number(p.args.catches), alert: Number(p.args.alert), seed: p.args.seed };
            if (p?.name === 'RescueOffered') offered = { runId: Number(p.args.runId), turn: Number(p.args.turn), catches: Number(p.args.catches) };
          } else if (engineAddr && a === lc(engineAddr)) {
            let p; try { p = eIface.parseLog(l); } catch { continue; }
            if (p?.name === 'TurnDetail') detail = unpackDetail(p.args.packed);
          }
        }
        if (!logs.length) throw E('network', 'The reveal receipt logs could not be read yet.');
        if (!tr) throw E('tx_failed', 'reveal mined without a TurnResolved log');
        const [pre, post] = await Promise.all([readState(player, block - 1), readState(player, block)]);
        const preBrief = detail ? null : await readBriefing(pre, block - 1);
        return { tr, detail, offered, pre, post, preBrief };
      });
    } catch (e) {
      return decodeFailed(done, txOut, e);
    }
    timingEnd("reveal:result-rpc", decodeStart);
    const { event, unavailable, notApplicable } = buildEvent(out);
    const tail = { event, unavailable, notApplicable, tx: txOut };
    if (c.debug) tail.debug = out;           // test hook: the decoded inputs of the event
    // the post state belongs to ANOTHER run (a startRun / payRescue landed in the same block after this reveal): neither read nor prepare it
    if (out.post.run.runId !== out.tr.runId) return { ...tail, event, briefing: UNAVAILABLE, run: UNAVAILABLE, unavailable: [...new Set([...unavailable, 'briefing', 'run'])] };
    try {
      let s = await readState(player, undefined, block);          // never before the reveal's own block (load-balanced RPC, see readState)
      // LIVE run != the receipt's run (a replay after a later startRun): neither read, rescue-view nor prepare the other run (Codex r55)
      const withoutRescue = ({ rescue, ...rest }) => rest;   // the other run's result must not carry this run's rescue (Codex r56 L1)
      const otherRun = (st) => ({ ...withoutRescue(tail), briefing: UNAVAILABLE, run: UNAVAILABLE, stateBlock: st.block, unavailable: [...new Set([...unavailable, 'briefing', 'run'])] });
      if (s.run.runId !== out.tr.runId) return otherRun(s);
      const r = runInfo(s);
      if (out.offered || r.status === 'rescue_pending') tail.rescue = rescueView(s, s.block);   // same block as s (no second head())
      if (r.status !== 'active') return { ...tail, briefing: null, run: r, stateBlock: s.block };
      if (!prepareNext) return { ...tail, briefing: await readBriefing(s), run: r, stateBlock: s.block };
      const prepStart = timingStart();
      c.onResultStage?.("Preparing next turn");
      const prep = await prepAuto(out.tr.runId, block);
      timingEnd("reveal:next-turn-prep", prepStart);
      s = await readState(player, undefined, Math.max(prep.block || 0, block));     // not below the reveal, nor the block prep's own read saw
      if (s.run.runId !== out.tr.runId) return { ...otherRun(s), prep };      // a startRun landed during prep: keep the prep result, drop run/briefing/rescue
      const r2 = runInfo(s);
      // rescue, run, briefing and stateBlock all from this FINAL read (Codex r50: a replayed offer reveal could mix the first read's rescue in)
      if (out.offered || r2.status === 'rescue_pending') tail.rescue = rescueView(s, s.block); else delete tail.rescue;
      // the briefing is read even when prep reported a failure: the Lens itself refuses (NotReady -> null) until all three guards are ready, so a
      // prep that failed AFTER its thinks landed (playtest 1 Dec: thinks mined in 3 s, page stuck on "still preparing") still yields the next turn
      return { ...tail, briefing: await readBriefing(s), run: r2, prep, stateBlock: s.block };   // stateBlock = the block run/briefing/rescue were read at (tx.block is the reveal's block)
    } catch (e) {
      const f = decodeFailed(done, txOut, e);
      return { ...f, event, unavailable: [...new Set([...unavailable, 'briefing', 'run'])] };
    }
  }
  function decodeFailed(done, txOut, e) {
    const er = e instanceof GE ? e : mapError(e);
    return {
      ok: true, revealed: true, tx: txOut, event: null, briefing: null, run: null, unavailable: ['event', 'briefing', 'run'],
      decodeError: { code: er.code, message: er.message }, retryDecode: () => finishReveal(done, false),
    };
  }

  // ---------------------------------------------------------------- recovery (Codex r31: the errors name these actions, so the API has them)
  /** window_closed: end the run whose reveal window passed (Kernel.forfeit: anyone may call after commitBlock + 200). Ends the run CAUGHT. */
  async function forfeit(who, a, b, c) {
    // forfeit(who, expectedRunId, expectedTurn, opts?)  [UI stale-warning binding]  or  forfeit(who, opts)  [wallet W4 gesture]
    const isOpts = a !== null && typeof a === 'object';
    const expectedRunId = isOpts ? undefined : a, expectedTurn = isOpts ? undefined : b, opts = (isOpts ? a : c) || {};
    checkPlayer(who);
    // wallet mode (V2): the raw session key first (forfeit is permissionless); the wallet only when the key cannot pay for it
    const sg = playerSigner || (walletMode ? await fundedKeySigner(GAS.FORFEIT) : sessionSigner());
    const moved = (x) => x.run.runId !== Number(expectedRunId) || x.run.turn !== Number(expectedTurn) || !x.run.committed;
    // "the caller named a run/turn and the live run is no longer it" -> refuse before any wallet prompt too
    if (!sg) { if (expectedRunId !== undefined && moved(await readState())) throw E('run_changed'); return forfeitWallet(opts, expectedRunId === undefined ? undefined : moved); }
    const res = await wrapRpc(() => tx.withSigner(sg, async (ctx) => {
      const s = await readState();
      if (expectedRunId !== undefined && moved(s)) throw E('run_changed');   // not the run/turn the warning was about (incl. its commit gone)
      if (!s.run.runId || !s.run.committed) throw E('no_commit');
      const beforeSign = expectedRunId === undefined ? undefined : async () => { if (moved(await readState())) throw E('run_changed'); return true; };   // signing boundary
      const data = kIface.encodeFunctionData('forfeit', [player, expectedRunId !== undefined ? Number(expectedRunId) : s.run.runId]);   // the run the caller named, else the run just read (H7)
      await preflight(sg.address, kernelAddr, data);
      const rec = await ctx.send({ key: `forfeit|${s.run.runId}|${s.run.turn}`, kind: 'forfeit', to: kernelAddr, data, gasLimit: GAS.FORFEIT, runId: s.run.runId, turn: s.run.turn, editionId: s.editionId, args: {}, beforeSign });
      if (rec.receipt.status !== 1) throw await replayRevert(rec);
      return { hash: rec.hash, gasUsed: rec.receipt.gasUsed };
    }));
    const s = await readState();
    return { forfeited: res, run: runInfo(s), briefing: null };
  }
  /** set_retired: leave a run locked to a retired brains set (Kernel.abandonRetired, player or live key). Ends the run CAUGHT. */
  async function abandonRetired(who, opts = {}) {
    checkPlayer(who);
    const seenRunId = (await wrapRpc(() => readState())).run.runId;    // the run the player SAW: the tx names it, a later run reverts WrongRun (H7)
    const data = kIface.encodeFunctionData('abandonRetired', [player, seenRunId]);
    // the session key if it is still authorised, else the player wallet (Codex r33: an expired key must not strand a retired run)
    let sg = sessionSigner();
    try { await preflight(sg.address, kernelAddr, data); }
    catch (e) {
      const n = e?.revert?.name;
      if (!((playerSigner || walletMode) && (n === 'KeyExpired' || n === 'NotAuthorized' || n === 'KeyWrongRun'))) throw e;
      if (walletMode) return abandonWallet(data, opts, seenRunId);      // the key cannot do it: the wallet, on a click (W5)
      sg = playerSigner;
    }
    const res = await wrapRpc(() => tx.withSigner(sg, async (ctx) => {
      const s = await readState();
      if (!s.run.runId || s.run.status !== 0) throw E('no_run');
      if (s.run.runId !== seenRunId) throw E('run_changed');   // "the live run is no longer the one the player saw" -> sign nothing
      await preflight(sg.address, kernelAddr, data);
      const rec = await ctx.send({ key: `abandon|${s.run.runId}|${s.run.turn}`, kind: 'abandon', to: kernelAddr, data, gasLimit: GAS.FORFEIT, runId: s.run.runId, turn: s.run.turn, editionId: s.editionId, args: {} });
      if (rec.receipt.status !== 1) throw await replayRevert(rec);
      return { hash: rec.hash, gasUsed: rec.receipt.gasUsed };
    }));
    const s = await readState();
    return { abandoned: res, run: runInfo(s), briefing: null };
  }

  // ---------------------------------------------------------------- rescue
  function rescueView(s, h) {
    const offer = s.run.status === PENDING;
    return {
      offer, runId: s.rescueRunId, price: String(s.rescuePrice), deadline: s.pendingUntil, blocksLeft: offer ? Math.max(0, s.pendingUntil - h) : 0,
      expired: offer && h > s.pendingUntil, catches: s.run.catches, lives: lives(s.run.catches),
    };
  }
  async function rescueOffer(who) {
    checkPlayer(who);
    return wrapRpc(async () => { const s = await readState(); return rescueView(s, s.block); });
  }
  /** bribes already paid in the quoted run, derived from the quote the player saw: price = basePrice << used (Bribes.pay's expectedUsed) */
  async function rescueUsedOf(price, blockTag) {
    const base = BigInt(await bribes.basePrice({ blockTag }));
    const ratio = BigInt(price) / base;
    return ratio.toString(2).length - 1;
  }
  function rescueQuote(s, expectedRunId, expectedOffer) {
    if (s.run.status !== PENDING) throw E('rescue_closed');
    if (Number(expectedRunId) !== s.rescueRunId) throw E('rescue_stale');
    if (expectedOffer && (s.pendingUntil !== expectedOffer.deadline || String(s.rescuePrice) !== expectedOffer.price)) {
      throw E('rescue_stale');
    }
    return BigInt(s.rescuePrice);
  }
  async function payRescue(who, expectedRunId, opts = {}) {
    checkPlayer(who);
    if (!bribes) throw E('rescue_closed', 'No Bribes module configured.');
    if (walletMode) return payRescueWallet(expectedRunId, opts);
    if (!playerSigner) throw E('user_rejected', 'No wallet signer configured.');
    const start = timingStart();
    const paid = await wrapRpc(async () => {
      const s = await readState();
      const price = rescueQuote(s, expectedRunId, opts.expectedOffer);
      return tx.withSigner(playerSigner, async (ctx) => {
        const data = bribesIface.encodeFunctionData('pay', [player, s.rescueRunId, await rescueUsedOf(price, s.block)]);   // runId + bribes-paid count of the quote the player SAW (H7)
        await preflight(player, c.bribes, data, price);
        const rec = await ctx.send({ key: `pay|${s.rescueRunId}|${s.run.catches}|${String(price)}`, kind: 'pay', to: c.bribes, data, value: price, gasLimit: GAS.PAY,
          runId: s.rescueRunId, turn: s.run.turn, editionId: s.editionId, args: { price: String(price) } });
        if (rec.receipt.status !== 1) throw await replayRevert(rec);
        return { price: String(price), hash: rec.hash, gasUsed: rec.receipt.gasUsed, block: Number(rec.receipt.blockNumber) };
      });
    });
    timingEnd("bribe:submit-and-receipt", start);
    const prepStart = timingStart();
    const prep = await prepAuto(undefined, paid.block || 0);
    timingEnd("bribe:next-turn-prep", prepStart);
    const readStart = timingStart();
    const s = await readState(player, undefined, Math.max(prep.block || 0, paid.block || 0)).catch(() => readState());   // the payment is MINED: never throw here
    const briefing = await readBriefing(s).catch(() => null);      // even if prep reported a failure; the payment is mined, never throw here
    timingEnd("bribe:result-rpc", readStart);
    return { paid, run: runInfo(s), briefing, prep };
  }
  async function declineRescue(who, expectedRunId, opts = {}) {
    checkPlayer(who);
    const sg = sessionSigner();
    const res = await wrapRpc(() => tx.withSigner(sg, async (ctx) => {
      const s = await readState();
      if (s.run.status !== PENDING) throw E('rescue_closed');
      // the displayed offer = (run id, deadline): the Kernel binds the decline to exactly that pair (S34), so a delayed decline cannot end a
      // later offer. Both are REQUIRED: binding to whatever offer is live now could sign for an offer the player never saw (Codex r-f5bab3da)
      if (expectedRunId === undefined || !opts.expectedOffer || !Number.isInteger(opts.expectedOffer.deadline)) throw E('rescue_stale');
      const deadline = opts.expectedOffer.deadline;
      const stale = (x) => x.run.status !== PENDING || x.rescueRunId !== Number(expectedRunId) || x.pendingUntil !== deadline;
      if (stale(s)) throw E('rescue_stale');   // the displayed offer is not the live one
      const data = kIface.encodeFunctionData('declineRescue', [player, s.rescueRunId, s.pendingUntil]);
      await preflight(sg.address, kernelAddr, data);
      // signing boundary: after the fee/nonce RPCs, re-read the live run; not the displayed pending offer -> rescue_stale, nothing is signed
      const beforeSign = async () => { if (stale(await readState())) throw E('rescue_stale'); return true; };
      const rec = await ctx.send({ key: `decline|${s.run.runId}|${s.run.catches}`, kind: 'decline', to: kernelAddr, data, gasLimit: GAS.DECLINE, runId: s.run.runId, turn: s.run.turn, editionId: s.editionId, args: {}, beforeSign });
      if (rec.receipt.status !== 1) throw await replayRevert(rec);
      return { hash: rec.hash, gasUsed: rec.receipt.gasUsed };
    }));
    const s = await readState();
    return { declined: res, run: runInfo(s), briefing: null };
  }

  /** Re-broadcast / settle every unresolved record of both signers (call after a reload). Never signs anything new. */
  async function reconcile() {
    // wallet mode: the bound key first, then EVERY retained key (an old key may still hold an unresolved raw record)
    const retained = walletMode && walletKeys ? walletKeys.list().map((e) => { if (!keyWallets.has(e.address)) keyWallets.set(e.address, new Wallet(e.pk)); return { address: e.address, wallet: keyWallets.get(e.address) }; }) : [];
    const own = () => { try { return [sessionSigner()]; } catch (e) { if (walletMode && ['key_locked', 'legacy_run_elsewhere'].includes(e.code)) return []; throw e; } };
    const signers = [...(walletMode && !walletKeys ? [] : own()), ...retained, ...(playerSigner ? [playerSigner] : [])];
    const seen = new Set(); const out = [];
    for (const sg of signers) {
      if (seen.has(lc(sg.address))) continue; seen.add(lc(sg.address));
      await tx.withSigner(sg, async (ctx) => {
        for (const rec of ctx.ledger.unresolved()) {
          try { const d = await ctx.settle(rec); out.push({ key: d.key, hash: d.hash, status: d.receipt.status }); }
          catch (e) { out.push({ key: rec.key, error: e.code }); }
        }
      });
    }
    // wallet mode: settle / search the wallet intents too (reads only; this never prompts)
    if (wallet) out.push({ key: 'wallet', resolved: await wallet.resolve() });
    return out;
  }

  // ---------------------------------------------------------------- wallet mode (EIP-1193): connect, gestures, W1..W5, sweep
  const needWallet = () => { if (!wallet) throw E('wallet_unavailable', 'Connect the wallet first.'); return wallet; };
  const WORST_PM = [0, 1, 2].reduce((m, i) => (GAS.THINK_MEASURED_MAX[i] > GAS.THINK_MEASURED_MAX[m] ? i : m), 0);

  /** user gesture: eth_requestAccounts -> player = accounts[0]; durable session key (V3) + migration (X2) BEFORE any prompt can fund a key */
  async function connect(gesture) {
    if (!walletMode) throw E('wallet_unavailable', 'connect() needs config.walletProvider.');
    // "no explicit durable storage (none, or the in-process memory store)" -> refuse: a key written there is lost on reload while it may hold funds.
    // only the test seam (internal.allowVolatileStorage, never config) may use volatile storage
    if (!internal.allowVolatileStorage && (!c.storage || c.storage.processLocal)) throw E('storage_unavailable', 'Wallet mode needs explicit durable storage (localStorage). Nothing was sent.');
    gestures.use(gesture, wallet ? wallet.generation() : 0);        // eth_requestAccounts is a prompt: it needs a click too
    let accs;
    try { accs = await c.walletProvider.request({ method: 'eth_requestAccounts' }); } catch (e) { throw mapError(e); }
    if (!Array.isArray(accs) || !accs.length) throw E('wallet_unavailable', 'The wallet has no account.');
    const p = getAddress(accs[0]);
    // "the configured player is not the wallet's first account" -> refuse
    if (c.player && lc(c.player) !== lc(p)) throw E('account_changed');
    // "this adapter already follows another player" -> a new adapter is needed for that player (all storage is per player)
    if (player && lc(player) !== lc(p)) throw E('account_changed');
    player = p;
    if (!walletKeys) {
      walletKeys = createKeyStore({ storage, chainId, player, locks: tx.locks, browser: tx.browser, singleProcess: tx.singleProcess, E, now: c.now || (() => Date.now()) });
    }
    await walletKeys.ensure();
    if (!wallet) {
      wallet = createWallet({
        eip1193: c.walletProvider, provider, bg: bgProvider, gestures, storage, tx, chainId, kernel: kernelAddr, player, E, now: c.now || (() => Date.now()), pollMs: c.pollMs,
        receiptTimeoutMs: c.receiptTimeoutMs, walletTimeoutMs: c.walletTimeoutMs, gestureTtlMs: c.gestureTtlMs, leaseTtlMs: c.leaseTtlMs ?? 120_000,
        readRun: (b) => readState(player, b), fundState: walletFundState, lookupsPerPass: c.lookupsPerPass,
        // 128 walk reads per 15 s pass on the 8/s background lane (playtest 1 Dec: at 32 reads an hours-old request needed ~25 min to settle)
        walkPerPass: c.walkPerPass ?? 128,
        // anchor each settlement walk 8 blocks above the tx (not at the safe head), so an hours-old request settles in one pass (playtest 1 Dec, still stuck)
        anchorGap: c.anchorGap ?? 8,
        // unlock wallet actions on the receipt, not ~100 s later at `safe` (playtest 1 Dec); the watch still settles and re-blocks a vanished tx
        unlockOnReceipt: c.unlockOnReceipt ?? true,
        // a wallet that does not know the network can add it on the switch click (X Layer only; another chain id just switches)
        addChain: chainId === 196 ? { ...X_LAYER_ADD_CHAIN, nativeCurrency: { ...X_LAYER_ADD_CHAIN.nativeCurrency }, rpcUrls: [...X_LAYER_ADD_CHAIN.rpcUrls], blockExplorerUrls: [...X_LAYER_ADD_CHAIN.blockExplorerUrls] } : null,
      });
    }
    await wrapRpc(() => readState(player));                      // M7: the live on-chain binding picks the raw signer BEFORE any raw queue opens
    wallet.markConnected();
    let sessionKey = null; try { sessionKey = sessionSigner().address; } catch { /* locked or played elsewhere: unlockKey() / moveRun() */ }
    return { player, sessionKey, locked: !walletKeys.derived() };
  }
  /** the funding / start / claim TARGET: the validated derived key only (never a legacy key, §3.6) */
  function derivedTarget() {
    if (!walletKeys) throw E('wallet_unavailable', 'Connect the wallet first.');
    const d = walletKeys.derived();
    if (!d) throw E('key_locked');
    return d;
  }
  /** balance + need of the derived key; locked: true (balance 0) while there is none on this device */
  async function walletFundState(pm = WORST_PM) {
    const fees = await tx.fees();
    const need = fundingNeed({ pm, maxFeePerGas: fees.maxFeePerGas, thinksPerTurn: c.thinksPerTurn });
    const d = walletKeys && walletKeys.derived();
    if (!d) return { balance: 0n, need, fees, locked: true };
    return { balance: await tx.balanceOf(d.address), need, fees, key: d.address };
  }

  // ---- derived game key (scope s35 §3.3): two signatures from two clicks must rebuild the same key; a validated cache hit needs none
  let pendingUnlock = null;          // { address, gen } after the FIRST signature; the key itself is not kept between the clicks
  async function unlockKey(gesture) {
    const w = needWallet();
    const hit = walletKeys.derived();
    const anchor = walletKeys.anchor();
    // "a validated entry for this version is here (and agrees with the local anchor)" -> zero prompts
    if (hit && (!anchor || lc(anchor) === lc(hit.address))) { pendingUnlock = null; return { state: 'unlocked', address: hit.address, prompts: 0 }; }
    const gen = w.generation();
    const td = typedData({ chainId, kernel: kernelAddr, player, keyVersion: KEY_VERSION });
    let d;
    try { d = deriveFromSig({ sig: await w.signTypedData(gesture, td.wallet), chainId, kernel: kernelAddr, player, keyVersion: KEY_VERSION, E }); }
    catch (e) { pendingUnlock = null; throw e; }
    // "no first signature yet, or the wallet changed since it" -> this was the first click: ask for the second
    if (!pendingUnlock || pendingUnlock.gen !== gen) { pendingUnlock = { address: d.address, gen }; return { state: 'confirm', address: d.address, prompts: 1 }; }
    const first = pendingUnlock; pendingUnlock = null;
    // "the two signatures rebuild different keys" -> this wallet signs non-deterministically: refuse, nothing written or funded (no fallback)
    if (lc(first.address) !== lc(d.address)) throw E('key_unsupported_wallet');
    // "this device already knows a derived key for this wallet and version, and it is another one" -> refuse
    if (anchor && lc(anchor) !== lc(d.address)) throw E('key_mismatch');
    // the generation again right before the write (an account / chain switch after the prompt closed)
    if (w.generation() !== gen || w.isStale()) throw E(w.isStale() ? 'account_changed' : 'wallet_stale');
    await walletKeys.putDerived(d);
    return { state: 'unlocked', address: d.address, prompts: 2 };
  }
  /** the wallet intent result -> the adapter's usual outcomes (a throw for anything but a mined success) */
  async function walletOutcome(res, spec) {
    if (res.status === 'REJECTED') throw E('user_rejected');
    if (res.state === 'unknown') { const e = E('tx_unknown', 'Waiting for your wallet. Check it; this will not prompt again by itself.'); e.walletState = 'unknown'; e.intent = res.intent.id; throw e; }
    if (res.state === 'wrong_tx') { const e = E('wrong_tx'); e.intent = res.intent.id; throw e; }
    if (res.intent.ok === false) throw await replayRevert({ signer: player, to: spec.to, data: spec.data, value: String(spec.value ?? 0n), gasLimit: spec.gas, receipt: { blockNumber: res.intent.blockNumber }, hash: res.intent.hash });
    return res.intent;
  }
  const parseLogs = (logs) => (logs || []).filter((l) => lc(l.address) === lc(kernelAddr)).map((l) => { try { return kIface.parseLog(l); } catch { return null; } }).filter(Boolean);

  /** The sponsor's free first run for this wallet: { amount } when a claim would succeed AND lift the key to the start reserve; null otherwise
   *  (no sponsor, already claimed, cap or budget used up, paused, or any read / dry-run failure): the caller then funds as usual. */
  async function sponsorOfferFor(key, need, bal) {
    if (!sponsor || !walletMode) return null;
    try {
      const [ok, amt, run] = await Promise.all([sponsor.claimable(player), sponsor.amount(), kernel.getRun(player)]);
      // "this wallet has played before" (run ids count per player: 0 = never started a run) -> the free run is for NEW players only
      // (Rahul 1 Dec). A direct contract call can bypass this page check; the sponsor's cap bounds that.
      if (Number(run.runId) !== 0) return null;
      // "not claimable, or the sponsored amount would not reach the start reserve" -> no offer
      if (!ok || bal + amt < need) return null;
      // dry run of the exact claim from the player: anything that would revert (a race, a key the sponsor refuses) -> no offer, no wasted gas
      await provider.call({ from: player, to: c.sponsor, data: sponsorIface.encodeFunctionData('claim', [key]) });
      return { amount: amt };
    } catch { return null; }
  }
  /** W1: fund the session key (its own click). No prompt when the key already holds the need (effect check) or an intent is open (gate). */
  async function fund(gesture, opts = {}) {
    const w = needWallet();
    const pm = opts.mode ? MODES.indexOf(opts.mode) : WORST_PM;
    if (pm < 0) throw E('bad_mode');
    return wrapRpc(async () => {
      const key = derivedTarget().address;          // §3.6: OKB only ever goes to a key that can be re-derived
      const st = await walletFundState(pm);
      // "the key already holds the need" -> nothing to fund, no prompt
      if (st.balance >= st.need) return { funded: false, reason: 'enough', balance: String(st.balance) };
      // a new wallet's first run is sponsored: the claim sends the sponsor's OKB to the key; the wallet pays only the claim's gas
      const offer = await sponsorOfferFor(key, st.need, st.balance);
      // "the player clicked the FREE action but the offer is gone" (cap used up, claimed in another tab...) -> send nothing: paying is a
      // separate, explicit click (Codex 6c2a9a53)
      if (!offer && opts.expectSponsored === true) throw E('sponsor_gone');
      if (offer) {
        const spec = { kind: 'W1', to: c.sponsor, data: sponsorIface.encodeFunctionData('claim', [key]), value: 0n, gas: GAS.SPONSOR_CLAIM, gesture, confirm: opts.confirm === true, extra: { key, sponsored: true } };
        const res = await w.send(spec);
        const done = await walletOutcome(res, spec);
        return { funded: true, sponsored: true, hash: done.hash, wei: String(offer.amount) };
      }
      const top = fundTop({ need: st.need, bal: st.balance, fundWei: c.fundWei, maxFundWei: c.maxFundWei, E });
      const spec = { kind: 'W1', to: key, data: '0x', value: top - st.balance, gas: 21_000n, gesture, confirm: opts.confirm === true, extra: { key } };
      const res = await w.send(spec);
      const done = await walletOutcome(res, spec);
      return { funded: true, hash: done.hash, wei: String(spec.value) };
    });
  }
  async function sessionInfo(who) {
    checkPlayer(who);
    return wrapRpc(async () => {
      const s = await readState();
      let mine = null; try { mine = sessionSigner().address; } catch { mine = null; }
      const mv = moveCheck(s);
      return { runId: s.run.runId, active: s.run.status === 0, head: s.block, expiry: s.keyExpiry,
        matches: !!mine && lc(s.sessionKey) === lc(mine), locked: !walletKeys?.derived(), boundKey: s.sessionKey,
        canMove: mv.ok, moveBlocked: mv.ok ? null : mv.reason, committed: !!s.run.committed, revealBy: s.run.committed ? s.run.commitBlock + WINDOW : null };
    });
  }

  async function renewSession(who, expectedRunId, opts = {}) {
    checkPlayer(who);
    return wrapRpc(async () => {
      const s = await readState();
      if (s.run.runId !== expectedRunId || s.run.status !== 0) throw E('run_changed');
      const key = sessionSigner().address;           // wallet mode: the bound key only (sessionSigner refuses one held elsewhere: moveRun, §3.5)
      const expiry = s.block + c.keyBlocks;
      const data = kIface.encodeFunctionData('setSessionKey', [key, expiry, expectedRunId]);
      const checks = async () => {
        const latest = await readState();
        if (latest.run.runId !== expectedRunId || latest.run.status !== 0) throw E('run_changed');
        // "another device moved the run to another key since this click" -> renewing would re-bind this key and undo the move (Codex 4ee73199 F2)
        if (walletMode && lc(latest.sessionKey) !== lc(key)) throw E('run_changed');
        await preflight(player, kernelAddr, data);
      };
      if (walletMode) {
        const spec = { kind: 'W6', to: kernelAddr, data, value: 0n, gas: GAS.START, gesture: opts.gesture, checks };
        await walletOutcome(await needWallet().send(spec), spec);
      } else {
        if (!playerSigner) throw E('wallet_unavailable');
        await tx.withSigner(playerSigner, async (ctx) => {
          const done = await ctx.send({ key: `renew|${expectedRunId}|${expiry}`, kind: 'renew',
            to: kernelAddr, data, gasLimit: GAS.START, runId: expectedRunId,
            beforeSign: async () => { await checks(); return true; } });
          if (done.receipt.status !== 1) throw await replayRevert(done);
        });
      }
      const updated = await readState();
      if (updated.run.runId !== expectedRunId || lc(updated.sessionKey) !== lc(key) || updated.keyExpiry < expiry) throw E('run_changed');
      if (walletMode) await walletKeys.bind(key, expectedRunId);
      return runInfo(updated);
    });
  }

  async function startRunWallet(pm, opts) {
    const w = needWallet();
    const res = await wrapRpc(async () => {
      const s = await readState();
      const h = await head();
      if (s.run.started && s.run.status === 0) throw E('run_active');
      if (s.run.status === PENDING && h <= s.pendingUntil) throw E('run_pending');
      const sk = derivedTarget();                  // §3.6: a new run binds ONLY the derived key
      const fs = await walletFundState(pm);
      // "the key holds less than the need" -> the fund click comes first (separate click, V6)
      if (fs.balance < fs.need) { const e = E('no_funds', `${MESSAGES.no_funds} Click Fund game key first.`); e.state = 'needs_fund_click'; throw e; }
      const expiry = h + c.keyBlocks;
      const data = kIface.encodeFunctionData('startRun(address,uint40,uint16,uint8,uint32)', [sk.address, expiry, c.editionId, pm, s.run.runId]);   // previous run the player SAW (H7)
      const spec = { kind: 'W2', to: kernelAddr, data, value: 0n, gas: GAS.START, gesture: opts.gesture,
        extra: { key: sk.address, expiry, editionId: c.editionId, pm, prevRunId: s.run.runId },
        checks: async () => {
          await preflight(player, kernelAddr, data);
          const s2 = await readState();
          // "the live run id is not the one this start was prepared for" -> the state moved: no prompt
          if (s2.run.runId !== s.run.runId || (s2.run.started && s2.run.status === 0)) throw E('run_changed', 'The run changed before the wallet was asked: nothing was sent.');
        } };
      const out = await w.send(spec);
      const done = await walletOutcome(out, spec);
      let runId = null, playMode = null;
      for (const p of parseLogs(done.logs)) { if (p.name === 'RunStarted') runId = Number(p.args.runId); if (p.name === 'RunMode') playMode = Number(p.args.playMode); }
      if (runId === null) throw E('tx_failed', 'startRun mined without a RunStarted log');
      if (playMode !== pm) throw E('tx_failed', `startRun mined with play mode ${playMode}, asked for ${pm}`);
      await walletKeys.bind(sk.address, runId);
      return { runId, playMode, funded: null, tx: { hash: done.hash, gasUsed: Number(BigInt(done.gasUsed || 0)), block: done.blockNumber } };
    });
    const prep = await prepAuto(undefined, Number(res.tx?.block || 0));
    // the run is MINED: a read that cannot reach the floor block (every node behind) falls back to the plain live read, never a throw (Codex 9875cfbb)
    const s2 = await readState(player, undefined, Math.max(prep.block || 0, Number(res.tx?.block || 0))).catch(() => readState());
    // read even if prep reported a failure (the Lens refuses with NotReady until all three guards are ready); the run is MINED here, so a failed
    // read is null (prepare() retries), never a throw
    const briefing = await readBriefing(s2).catch(() => null);
    return { runId: res.runId, briefing, run: runInfo(s2), prep, playMode: res.playMode, tx: res.tx, funded: res.funded };
  }
  async function payRescueWallet(expectedRunId, opts) {
    const w = needWallet();
    const start = timingStart();
    const paid = await wrapRpc(async () => {
      const s = await readState();
      const price = rescueQuote(s, expectedRunId, opts.expectedOffer);
      const data = bribesIface.encodeFunctionData('pay', [player, s.rescueRunId, await rescueUsedOf(price, s.block)]);   // runId + used of the quote seen (H7)
      const spec = { kind: 'W3', to: c.bribes, data, value: price, gas: GAS.PAY, gesture: opts.gesture, extra: { expectedRunId: s.rescueRunId, price: String(price) },
        checks: async () => {
          await preflight(player, c.bribes, data, price);
          const s2 = await readState();
          // "the rescue is not pending for the same run any more" -> run_changed (R7); "the price moved" -> rescue_stale
          if (s2.run.status !== PENDING || s2.rescueRunId !== s.rescueRunId) throw E('run_changed', 'The run changed before the wallet was asked: nothing was sent.');
          if (BigInt(s2.rescuePrice) !== price) throw E('rescue_stale');
        } };
      const out = await w.send(spec);
      const done = await walletOutcome(out, spec);
      return { price: String(price), hash: done.hash, gasUsed: Number(BigInt(done.gasUsed || 0)), block: Number(done.blockNumber || 0) };
    });
    timingEnd("bribe:submit-and-receipt", start);
    const prepStart = timingStart();
    const prep = await prepAuto(undefined, paid.block || 0);
    timingEnd("bribe:next-turn-prep", prepStart);
    const readStart = timingStart();
    const s = await readState(player, undefined, Math.max(prep.block || 0, paid.block || 0)).catch(() => readState());   // the payment is MINED: never throw here
    const briefing = await readBriefing(s).catch(() => null);      // even if prep reported a failure; the payment is mined, never throw here
    timingEnd("bribe:result-rpc", readStart);
    return { paid, run: runInfo(s), briefing, prep };
  }
  /** the session key as a signer, but only when it can pay `gas` at the current fee; else null (the caller falls back to the wallet) */
  async function fundedKeySigner(gas) {
    let sg; try { sg = sessionSigner(); } catch { return null; }
    const fees = await tx.fees();
    return (await tx.balanceOf(sg.address)) >= gas * fees.maxFeePerGas ? sg : null;
  }
  async function forfeitWallet(opts, moved) {
    const w = needWallet();
    const res = await wrapRpc(async () => {
      const s = await readState();
      if (moved?.(s)) throw E('run_changed');
      if (!s.run.runId || !s.run.committed) throw E('no_commit');
      const data = kIface.encodeFunctionData('forfeit', [player, s.run.runId]);   // the run read for this prompt (H7)
      const spec = { kind: 'W4', to: kernelAddr, data, value: 0n, gas: GAS.FORFEIT, gesture: opts.gesture, extra: { expectedRunId: s.run.runId },
        checks: async () => { await preflight(player, kernelAddr, data); const s2 = await readState(); if (moved?.(s2) || s2.run.runId !== s.run.runId || !s2.run.committed) throw E('run_changed', 'The run changed before the wallet was asked: nothing was sent.'); } };
      const done = await walletOutcome(await w.send(spec), spec);
      return { hash: done.hash, gasUsed: Number(BigInt(done.gasUsed || 0)) };
    });
    const s = await readState();
    return { forfeited: res, run: runInfo(s), briefing: null };
  }
  async function abandonWallet(data, opts, seenRunId) {
    const w = needWallet();
    const res = await wrapRpc(async () => {
      const s = await readState();
      if (!s.run.runId || s.run.status !== 0) throw E('no_run');
      if (s.run.runId !== seenRunId) throw E('run_changed', 'The run changed before the wallet was asked: nothing was sent.');
      // W5 gas is UNMEASURED (Codex r65): 600k is a mock-only placeholder (FORFEIT + 20%); measure the wallet fallback on the stack before release
      const spec = { kind: 'W5', to: kernelAddr, data, value: 0n, gas: GAS.FORFEIT + GAS.FORFEIT / 5n, gesture: opts.gesture, extra: { expectedRunId: s.run.runId },
        checks: async () => { await preflight(player, kernelAddr, data); const s2 = await readState(); if (s2.run.runId !== s.run.runId || s2.run.status !== 0) throw E('run_changed', 'The run changed before the wallet was asked: nothing was sent.'); } };
      const done = await walletOutcome(await w.send(spec), spec);
      return { hash: done.hash, gasUsed: Number(BigInt(done.gasUsed || 0)) };
    });
    const s = await readState();
    return { abandoned: res, run: runInfo(s), briefing: null };
  }
  /** S1 (X2 rules): send each key's balance above the fee reserve back to the player. Only with no open wallet intent and no ACTIVE / PENDING run; checks + send under the key's lock. */
  async function sweepKeys() {
    const w = needWallet();
    // Recheck settlement before the gate. This reads the chain and never opens another wallet prompt.
    await w.resolve();
    const swept = [];
    // lock order: the wallet gate (signer lock + "no open intent" checked inside it), THEN each key's lock
    await wrapRpc(() => w.withGate(async () => {
      for (const entry of walletKeys.list()) {
        const signer = { address: entry.address, wallet: new Wallet(entry.pk) };
        await tx.withSigner(signer, async (ctx) => {
          // not below the newest wallet tx (e.g. a start mined a moment ago): a lagging node must not show "no live run" and let the sweep take the
          // gas of a run that just began (Codex 9875cfbb)
          const s = await readState(player, undefined, Math.max(0, ...w.intents().map((i) => Number(i.blockNumber) || 0)));
          // "a run is ACTIVE or waiting on a rescue decision" -> the key may be needed: never sweep
          if (s.run.started && s.run.status === 0) throw E('run_active');
          if (s.run.status === PENDING) throw E('run_pending');
          // "an unresolved raw record exists for this key" -> leave it
          if (ctx.ledger.unresolved().length) return;
          const fees = await tx.fees();
          const reserve = 21_000n * fees.maxFeePerGas * 12n / 10n;
          const bal = await tx.balanceOf(entry.address);
          // "the balance does not exceed the fee reserve" -> nothing worth sending
          if (bal <= reserve) return;
          const rec = await ctx.send({ key: `sweep|${entry.address}|${bal}`, kind: 'sweep', to: player, data: '0x', value: bal - reserve, gasLimit: 21_000n, runId: 0, args: {} });
          if (rec.receipt.status !== 1) throw await replayRevert(rec);
          swept.push({ key: entry.address, wei: String(bal - reserve), hash: rec.hash });
        });
      }
    }));
    return { swept };
  }
  /** may this device move the live run to its derived key? ok when uncommitted, or committed with the seal held HERE (§3.5) */
  function moveCheck(s) {
    const d = walletKeys && walletKeys.derived();
    if (!d) return { ok: false, reason: 'key_locked' };
    if (!s.run.runId || s.run.status !== 0) return { ok: false, reason: 'no_run' };
    if (lc(s.sessionKey) === lc(d.address)) return { ok: false, reason: 'already' };
    if (!s.run.committed) return { ok: true };
    return sealOf(s.commitHash) ? { ok: true } : { ok: false, reason: 'seal_elsewhere' };
  }
  /** "Move run to this device": player-signed setSessionKey(derived key) for the live run. Needs opts.ack (the forfeit-at-+201 warning was shown). */
  async function moveRun(gesture, expectedRunId, opts = {}) {
    const w = needWallet();
    return wrapRpc(async () => {
      const refuse = (m) => E(m.reason === 'key_locked' ? 'key_locked' : m.reason === 'seal_elsewhere' ? 'legacy_run_elsewhere' : 'run_changed',
        m.reason === 'seal_elsewhere' ? 'This turn was sealed on another browser: reveal there first.' : undefined);
      const s = await readState();
      if (s.run.runId !== expectedRunId || s.run.status !== 0) throw E('run_changed');
      const m = moveCheck(s);
      if (!m.ok) throw refuse(m);
      if (opts.ack !== true) throw E('legacy_run_elsewhere', 'Confirm first: if a move gets sealed on the other browser meanwhile, reveal it there or the run can be forfeited.');
      const key = derivedTarget().address;
      const expiry = s.block + c.keyBlocks;
      const data = kIface.encodeFunctionData('setSessionKey', [key, expiry, expectedRunId]);
      const eligible = async () => {
        const l = await readState();
        if (l.run.runId !== expectedRunId || l.run.status !== 0) throw E('run_changed');
        const m2 = moveCheck(l);
        if (!m2.ok) throw refuse(m2);
      };
      const checks = async () => { await eligible(); await preflight(player, kernelAddr, data); };
      const spec = { kind: 'W6', to: kernelAddr, data, value: 0n, gas: GAS.START, gesture, checks, lastLook: eligible };
      await walletOutcome(await w.send(spec), spec);
      const u = await readState();
      if (u.run.runId !== expectedRunId || lc(u.sessionKey) !== lc(key)) throw E('run_changed');
      await walletKeys.bind(key, expectedRunId);
      // a commit that landed during the prompt: the seal is either here (reveal with it) or on the other browser (reveal there before revealBy)
      return { run: runInfo(u), key, committed: !!u.run.committed, sealHere: u.run.committed ? !!sealOf(u.commitHash) : null, revealBy: u.run.committed ? u.run.commitBlock + WINDOW : null };
    });
  }
  const walletApi = {
    connect, fund, sweepKeys, unlockKey, moveRun,
    /** the page's offer line: { amount } when this wallet's next funding would be the sponsored free run, else null */
    async sponsorOffer(opts = {}) {
      if (!wallet || !sponsor) return null;
      const pm = opts.mode ? MODES.indexOf(opts.mode) : WORST_PM;          // the same need fund() will check for this mode
      const st = await walletFundState(pm < 0 ? WORST_PM : pm);
      if (st.balance >= st.need) return null;
      if (st.locked) return null;
      const o = await sponsorOfferFor(derivedTarget().address, st.need, st.balance);
      return o ? { amount: String(o.amount) } : null;
    },
    async resolveWallet() {
      if (!wallet || !wallet.intents().some((i) => i.status === 'MATCHED' || i.status === 'DISMISSED' || OPEN.includes(i.status))) return;
      await wallet.resolve();
    },
    gesture() { return gestures.mint(wallet ? wallet.generation() : 0); },
    switchChain: (g) => needWallet().switchChain(g),
    walletState: async () => (wallet ? wallet.flowState() : { state: 'idle', reason: 'not_connected' }),
    walletIntents: () => (wallet ? wallet.intents() : []),
    dismissWallet: (id, opts = {}) => needWallet().dismiss(id, opts),
    async resendWallet(id, opts = {}) {
      const w = needWallet();
      const intent = w.intents().find((i) => i.id === id);
      // "a fund / claim resend whose target is not the derived key" -> refused (a legacy key is never funded, §3.5)
      if (intent && intent.kind === 'W1' && !walletKeys.isDerived(intent.key || intent.to)) throw E('wrong_key', 'That top-up targeted an older game key. Nothing was sent again.');
      const out = await w.resend(id, opts);
      return walletOutcome(out, intent ? { to: intent.to, data: intent.data, value: BigInt(intent.value), gas: BigInt(intent.gas) } : {});
    },
  };

  return {
    ...(walletMode ? walletApi : {}),
    health, career, streaks, leaderboard, map, run, startRun, commit, think, reveal, renewSession, sessionInfo,
    commitHash, moveSalt, ensureReady, rescueOffer, payRescue, declineRescue, reconcile, sealedMove, forfeit, abandonRetired,
    failNext() { /* test hook of the fake adapter; the chain adapter has no fake failures (use config.faults) */ },
    // introspection for tests / the UI session
    _tx: tx, _identity: () => ({ player, sessionKey: sessionSigner().address }), _gas: GAS,
    _dispose() { if (wallet) wallet.dispose(); },
  };
}
