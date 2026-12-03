// GameError + revert-name -> UI error code mapping. The UI (web/chain.js) has its own GameError class and does
// `e instanceof GameError`; pass that class as config.GameError so errors stay recognisable (else every error looks like 'network').
import { Interface } from 'ethers';
import { ERRORS_ABI } from './abi.generated.js';

export class GameError extends Error {
  constructor(code, message, retry) {
    super(message);
    this.name = 'GameError';
    this.code = code;
    this.retry = retry;
  }
}

// UI MESSAGES (web/chain.js) keep their codes; NEW codes are marked.
export const MESSAGES = {
  chip_busy: 'A guard chip is busy. Try again.',
  bad_reveal: 'The revealed move did not match the sealed one.',
  not_ready: 'The guards have not finished thinking yet.',
  no_run: 'There is no run in progress.',
  no_commit: 'The move was not sealed yet.',
  illegal_move: 'That move is not possible from here.',
  network: 'Could not reach the game server. Check your connection and try again.',
  bad_mode: 'That play mode is not available in this edition.',
  bad_player: 'Wrong player for this session.',
  bad_chip: 'Chip index must be 0, 1 or 2.',
  bad_commit: 'The sealed move must be a 32-byte hex hash.',
  // ---- NEW codes (the UI session adds them to MESSAGES / FATAL)
  game_closed: 'The game is closed to new runs and moves right now.',
  wrong_key: 'This browser is using a different session key.',
  key_expired: 'Your session ended. Renew to keep playing.',
  forfeit_too_early: 'The reveal window is still open. You can forfeit after it closes.',
  window_closed: 'The reveal window for this move has closed. The run can only be forfeited.',
  run_active: 'A run is already in progress. Resume it instead.',
  run_pending: 'The last run is waiting on a rescue decision.',
  rescue_closed: 'There is no rescue offer open for this run.',
  rescue_stale: 'The rescue offer changed. Look at it again before paying.',
  run_changed: 'The run or turn changed. Refresh before trying again.',
  set_retired: 'This guard set was retired. Abandon the run to start a new one.',
  wrong_chain: 'The wallet or RPC is on the wrong network.',
  no_funds: 'Not enough funds in the session key or wallet.',
  sponsor_gone: 'The free first run is no longer available. Click Fund session key to fund it yourself.',
  fee_spike: 'Network fees look abnormally high right now, so nothing was sent. Try again later.',
  user_rejected: 'The wallet request was rejected.',
  tx_unknown: 'A transaction is still unconfirmed. Retrying will check it, not send it twice.',
  busy_tab: 'Another tab is already playing with this session key.',
  tx_failed: 'The transaction failed on chain.',
  bad_config: 'The adapter was configured with options that cannot be used together.',
  // ---- wallet mode (EIP-1193)
  wallet_pending: 'A wallet request is still open. Resolve it before sending another.',
  gesture_required: 'This needs a fresh click: the wallet is only asked after you press the button.',
  account_changed: 'The wallet account changed. Reconnect to continue.',
  wallet_stale: 'The wallet network or account changed while you were clicking. Press the button again.',
  storage_unavailable: 'This browser cannot keep the session key safely, so the wallet is not used. Nothing was sent.',
  wrong_tx: 'The wallet returned a transaction that is not the one we asked for.',
  wallet_unavailable: 'No wallet is connected.',
  // ---- derived game key (scope s35)
  key_locked: 'Unlock your game key first: click Unlock game key.',
  key_unsupported_wallet: 'This account type cannot create a portable game key. Use a regular MetaMask or OKX Wallet account (not a smart account).',
  key_mismatch: 'This wallet rebuilt a different game key than the one this browser knows. Nothing was sent.',
  key_derive_failed: 'The game key could not be created. Nothing was sent.',
  legacy_run_elsewhere: 'This run is played from another browser. Continue there, or move the run to this device.',
};
export const NEW_CODES = ['wrong_key', 'game_closed', 'key_expired', 'forfeit_too_early', 'window_closed', 'run_active', 'run_pending', 'rescue_closed',
  'rescue_stale', 'set_retired', 'wrong_chain', 'no_funds', 'user_rejected', 'tx_unknown', 'busy_tab', 'tx_failed',
  'wallet_pending', 'gesture_required', 'account_changed', 'wallet_stale', 'storage_unavailable', 'wrong_tx', 'wallet_unavailable', 'bad_config', 'sponsor_gone',
  'key_locked', 'key_unsupported_wallet', 'key_mismatch', 'key_derive_failed', 'legacy_run_elsewhere'];
// codes the UI should treat as FATAL (no automatic retry): existing set + these
export const FATAL_NEW = ['wrong_key', 'game_closed', 'key_expired', 'forfeit_too_early', 'window_closed', 'run_active', 'run_pending', 'rescue_closed', 'rescue_stale',
  'set_retired', 'wrong_chain', 'user_rejected', 'no_funds', 'storage_unavailable', 'wrong_tx', 'account_changed', 'sponsor_gone',
  'key_locked', 'key_unsupported_wallet', 'key_mismatch', 'key_derive_failed', 'legacy_run_elsewhere'];

// custom error name -> UI code. null = not an error for the caller (handled in code).
export const REVERT_CODE = {
  InsufficientGas: 'chip_busy', BadChipOutput: 'chip_busy', ChipUnavailable: 'chip_busy', PinMismatch: 'set_retired',
  ForecastsMissing: 'not_ready', NotReady: 'not_ready',
  NotCommitted: 'no_commit',
  NoActiveRun: 'no_run', KeyWrongRun: 'no_run', NoLiveRun: 'no_run',
  BadReveal: 'bad_reveal',
  IllegalMove: 'illegal_move',
  PlayModeNotInEdition: 'bad_mode', BadPlayMode: 'bad_mode',
  GameClosed: 'game_closed', EditionClosed: 'game_closed', SetNotOpen: 'game_closed',
  KeyExpired: 'key_expired', NotAuthorized: 'wrong_key',
  WindowClosed: 'window_closed',
  RunActive: 'run_active', PendingCommit: 'run_active', AlreadyCommitted: 'run_active',
  RunPending: 'run_pending',
  NotPending: 'rescue_closed', RescueExpired: 'rescue_closed',
  WrongRun: 'rescue_stale', WrongTurn: 'run_changed', WrongPrice: 'rescue_stale', WrongUsed: 'rescue_stale', WrongOffer: 'rescue_stale',
  SetPinsChanged: 'set_retired', NotRetired: 'set_retired',
  TooEarly: 'chip_busy',            // never surfaced: the adapter waits for the block first
  ForfeitTooEarly: 'forfeit_too_early',
};

const errIface = new Interface(ERRORS_ABI);
const PANIC = '0x4e487b71';

/** Decode raw revert data -> {name, args} | null. */
export function decodeRevert(data) {
  if (!data || typeof data !== 'string' || data.length < 10) return null;
  try {
    const p = errIface.parseError(data);
    if (p) return { name: p.name, args: p.args.map((a) => (typeof a === 'bigint' ? a.toString() : a)) };
  } catch { /* fall through */ }
  if (data.startsWith(PANIC)) return { name: 'Panic', args: [data] };
  if (data.startsWith('0x08c379a0')) return { name: 'Error', args: [data] };
  return { name: 'Unknown', args: [data.slice(0, 10)] };
}

export function revertData(e) {
  if (!e) return null;
  const d = e.data ?? e.error?.data ?? e.info?.error?.data ?? e.revert?.data;
  if (typeof d === 'string' && d.startsWith('0x')) return d;
  if (d && typeof d.data === 'string') return d.data;
  return null;
}

export function isNetworkError(e) {
  const c = e?.code;
  return c === 'NETWORK_ERROR' || c === 'SERVER_ERROR' || c === 'TIMEOUT' || c === 'ECONNREFUSED' || c === 'ECONNRESET'
    || /fetch failed|ECONNREFUSED|ECONNRESET|network|timeout|socket/i.test(String(e?.message || ''));
}

export const isRejected = (e) => e?.code === 4001 || e?.code === 'ACTION_REJECTED' || /user rejected|User denied/i.test(String(e?.message || ''));
