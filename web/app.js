// app.js - Start -> Run -> End on one page. Data comes only from chain.js (createGame).
import { createGame } from "./chain.js";
import { fakeAdapter } from "./adapters/fake.js";
import { markerView, roomId, guessView, weiText, cardLines, gateAction, nextStep, liveStep, guarded, GUARD_NAME as GN, guardStunned, guardPlanText, reachableGuards, streakText, bribeStreakLine, endStreakLine } from "./format.js";
import { createScene } from "./scene.js";
import { createSfx } from "./audio.js";

const $ = (id) => document.getElementById(id);
const VERB = { A: "Advance", S: "Side", R: "Retreat", H: "Hold" };
const HABIT = { A: "ADVANCE", S: "SIDESTEP", R: "RETREAT", H: "HOLD" };
const SERVER_CMD = "cd sim && uv run --no-project --with pycryptodome python ui_fake_server.py";
const MODES = { easy: "Easy", medium: "Medium", hard: "Hard" };

// ---------------------------------------------------------------- storage / player
const mem = new Map();
const memStore = { processLocal: true, getItem: (k) => (mem.has(k) ? mem.get(k) : null), setItem: (k, v) => void mem.set(k, String(v)), removeItem: (k) => void mem.delete(k) };
let storage = memStore;
try { localStorage.setItem("ogx:probe", "1"); localStorage.removeItem("ogx:probe"); storage = localStorage; } catch (e) { /* in-memory */ }
let player = storage.getItem("ogx:player");
if (!/^0x[0-9a-f]{40}$/.test(player || "")) {
  const b = crypto.getRandomValues(new Uint8Array(20));
  player = "0x" + Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
  storage.setItem("ogx:player", player);
}
// ---------------------------------------------------------------- sound (synthesized in audio.js; starts on the first click or key, M mutes)
const sfx = createSfx(storage);
for (const ev of ["pointerdown", "keydown", "touchend"]) addEventListener(ev, () => sfx.unlock(), { capture: true });
addEventListener("pointerdown", (e) => { const b = e.target.closest?.("button, summary, .mc"); if (b && !b.disabled && b.id !== "sfxBtn") sfx.on(b.id === "leaveRun" || b.id === "change" ? "back" : "click"); }, { capture: true });
addEventListener("pointerover", (e) => { const b = e.target.closest?.("#mBtns button, .mc"); if (b && !b.disabled && e.pointerType === "mouse" && !b.contains(e.relatedTarget)) sfx.on("hover"); });
function paintSfx() { const b = $("sfxBtn"); b.setAttribute("aria-pressed", String(!sfx.muted)); b.title = sfx.muted ? "Sound off (M)" : "Sound on (M)"; b.dataset.on = sfx.muted ? "0" : "1"; b.querySelector("span").textContent = sfx.muted ? "🔇" : "🔊"; }
$("sfxBtn").onclick = () => { sfx.toggle(); paintSfx(); };
addEventListener("keydown", (e) => { if (e.key.toLowerCase() === "m" && !e.repeat && !e.ctrlKey && !e.metaKey && !e.altKey && !/^(INPUT|TEXTAREA|SELECT)$/.test(e.target?.tagName || "")) { sfx.toggle(); paintSfx(); } });
paintSfx();

// Adapter: the fake server on a loopback page, the chain on a published page (see below); ?adapter=real uses the chain adapter with ./config.json (rpcUrl, kernel, brains, lens, bribes, editionId, ...).
// A loopback dev page can use an Anvil key. Other real pages use a browser wallet.
const qs = new URLSearchParams(location.search);
const timingEnabled = qs.get("timing") === "1";
function recordTiming(stage, start) {
  if (timingEnabled) performance.measure(`outguard:${stage}`, { start, end: performance.now() });
}
let turnTiming;
let waitLabel = "", waitStart = 0;
let sessionUpdating = false, renewalPending = false;
let deployment = "sim";
const COLORS = ["#ff6b6b", "#b18cff", "#3fb6ff", "#e86bd6"];
for (const [g, name] of GN.entries()) {
  const row = document.createElement("div");
  if (g === 3) row.id = "legacyAmbusher";
  row.textContent = g === 3 ? `${name} · Lockdown only` : name;
  row.style.borderInlineStart = `4px solid ${COLORS[g]}`;
  $("legendContent").append(row);
}
const LEGEND_IDS = { "Solid arrow · Guard placement plan": "legendPlan", "Dashed arrow · Prediction about your move": "legendForecast" };
for (const label of ["Solid arrow · Guard placement plan", "Dashed arrow · Prediction about your move", "Stunned · skips this turn", "Plans to stay"]) {
  const row = document.createElement("div");
  row.textContent = label;
  if (LEGEND_IDS[label]) row.id = LEGEND_IDS[label];
  $("legendContent").append(row);
}
const storagePrefix = () => `ogx:ui:${deployment}:${player}`;
function readRecord(key, fallback) {
  try { return JSON.parse(storage.getItem(key)) ?? fallback; } catch { return fallback; }
}
function writeRecord(key, value) {
  try { storage.setItem(key, JSON.stringify(value)); } catch { /* browser storage optional */ }
}
function showHistory(runId) {
  const entries = readRecord(`${storagePrefix()}:history`, {});
  $("historyEntries").replaceChildren();
  if (entries.runId !== runId || !entries.turns) return;
  for (const [turn, text] of Object.entries(entries.turns)) {
    const li = document.createElement("li");
    li.textContent = `Turn ${turn} · ${text}`;
    $("historyEntries").append(li);
  }
}
function logOutcome(R, E, headline) {
  if (!Number.isInteger(R.runId) || !Number.isInteger(E.turn)) return;
  const key = `${storagePrefix()}:history`;
  const prev = readRecord(key, {});
  const turns = prev.runId === R.runId && prev.turns ? prev.turns : {};
  const landing = R.turn === E.turn + 1 ? ` · ${rn(R.room)}` : "";
  turns[E.turn + 1] = `${VERB[E.move] || "Move"}${landing} · ${headline}`;
  writeRecord(key, { runId: R.runId, turns });
  showHistory(R.runId);
}
const elapsed = (start) => Math.floor((performance.now() - start) / 1000);
// a wallet request in flight: the turning gear, a label and the seconds waited, on a disabled button (no spam clicks). Returns stop();
// the caller then repaints the button's normal label.
function busy(btn, label) {
  btn.disabled = true;
  btn.setAttribute("aria-busy", "true");
  const t0 = performance.now();
  const paint = () => {
    const gear = document.createElement("i");
    gear.className = "progress-gear";
    gear.setAttribute("aria-hidden", "true");
    gear.textContent = "⚙";
    btn.replaceChildren(gear, ` ${label} · ${elapsed(t0)}s`);
  };
  paint();
  const timer = setInterval(paint, 1000);
  return () => { clearInterval(timer); btn.removeAttribute("aria-busy"); };
}
function setWaiting(label) {
  if (label === waitLabel) return;
  waitLabel = label;
  waitStart = performance.now();
  tickWaiting();
}
function tickWaiting() {
  const seconds = waitLabel ? elapsed(waitStart) : 0;
  $("waitTime").textContent = waitLabel ? `${waitLabel} · ${seconds}s` : "";
  $("waitNote").hidden = seconds < 10;
  if (seconds >= 10) $("waitNote").textContent = "Still waiting for the network. No action needed.";

}
setInterval(tickWaiting, 1000);
let sponsorAmount = null;   // wei (string) when this wallet's next funding is the sponsored free first run (OutguardSponsor), else null
let adapter, walletOk = true, needsFunding = false, needsSwitch = false, pausedRun = false, closedForNew = false;
let needsUnlock = false, unlockConfirm = false;   // derived game key (s35): Unlock = first signature, Confirm = second
// A published page (any non-loopback host) plays on chain by default; the fake server stays the default on a local dev page. ?adapter= overrides both.
const localPage = location.protocol === "file:" || ["127.0.0.1", "localhost", "[::1]"].includes(location.hostname);
// Startup speed: the chain adapter starts first (config, module, RPC), the prison is drawn while it loads, then we wait for it.
const adapterReady = (async () => {
if (qs.get("adapter") === "real" || (qs.get("adapter") !== "fake" && !localPage)) {
  try {
    const cfg = await (await fetch("./config.json")).json();
    deployment = `${cfg.chainId}:${cfg.kernel}`;
    const { realAdapter } = await import("./adapters/real.js");
    adapter = await realAdapter({ ...cfg, storage, search: location.search, onTiming: timingEnabled ? recordTiming : undefined, onResultStage: setWaiting, injectedWallet: globalThis.ethereum });
    player = adapter.player;
    walletOk = adapter.wallet === "dev";
  } catch (e) {
    adapter = { health: async () => { throw e; } };   // shows "Guards offline"
    walletOk = false;
  }
} else {
  try { adapter = fakeAdapter(qs.get("server") || undefined); }
  catch (e) { adapter = { health: async () => { throw e; } }; walletOk = false; }   // non-loopback ?server= -> "Guards offline"
}
})();

// ---------------------------------------------------------------- state
const S = { B: null, mode: "medium", busy: false, revealing: false, phase: null, ready: [false, false, false], map: null, names: [], lastErr: null };
const scene = createScene($("stage"));

// ---------------------------------------------------------------- themes
function setTheme(t) {
  document.body.dataset.t = t;
  document.querySelectorAll("#themes button").forEach((b) => b.classList.toggle("on", b.dataset.t === t));
  scene.setTheme(t);
  try { storage.setItem("ogx:theme", t); } catch (e) { /* ignore */ }
  history.replaceState(null, "", "#" + t);
}
document.querySelectorAll("#themes button").forEach((b) => (b.onclick = () => setTheme(b.dataset.t)));
const okTheme = (t) => ["night", "day", "frost"].includes(t);
setTheme(okTheme(location.hash.slice(1)) ? location.hash.slice(1) : okTheme(storage.getItem("ogx:theme")) ? storage.getItem("ogx:theme") : "night");
await adapterReady;   // the scene and its theme are on screen; the rest of the page needs the adapter
let game = createGame({ adapter, storage, player, onPhase });

// ---------------------------------------------------------------- screens
$("resetView").onclick = () => scene.resetView();

function screen(name) {
  document.body.dataset.screen = name;
  if (name !== "start") $("startHelpPanel").hidePopover();
  scene.setBackdrop(name === "start");
  sfx.setAmbience(name === "run", S.B?.alert ?? 0);
  if (name !== "run") { S.beat = 0; S.sfxHalt = false; }
  syncLoops();
  if (name === "start") { if (ambushMarker) ambushMarker.hidden = true; $("end").hidden = true; $("card").hidden = true; scene.setArrows([]); scene.setLegal([]); }
}

// ---------------------------------------------------------------- Start
document.querySelectorAll(".mc").forEach((button) => {
  button.onclick = () => {
    for (const card of document.querySelectorAll(".mc")) {
      card.classList.toggle("sel", card === button);
      card.setAttribute("aria-pressed", String(card === button));
    }
    S.mode = button.dataset.m.toLowerCase();
    boardMode = S.mode;
    refreshBoard();
    if (needsFunding) refreshSponsor();     // the offer is checked against this mode's need (Codex 6721bdff)
  };
});

// ---------------------------------------------------------------- S34 top-10 board (start screen). textContent only (CSP): adapter data is untrusted
let boardMode = S.mode, boardGen = 0;
const boardAddr = (a) => a.slice(0, 6) + "…" + a.slice(-4);
for (const t of document.querySelectorAll("#board [data-b]")) t.onclick = () => { boardMode = t.dataset.b; refreshBoard(); };
if (window.innerWidth > 640) $("board").open = true;   // phones: collapsed under its summary
function cell(cls, text) { const e = document.createElement("span"); e.className = cls; e.textContent = text; return e; }
async function refreshBoard() {
  const gen = ++boardGen, mode = boardMode;
  for (const t of document.querySelectorAll("#board [data-b]")) t.setAttribute("aria-selected", String(t.dataset.b === mode));
  let b, s = null;
  try {
    [b, s] = await Promise.all([game.leaderboard(mode), walletOk ? game.streaks().catch(() => null) : null]);
  } catch (e) {
    if (gen === boardGen) { $("boardList").replaceChildren(); $("boardNote").textContent = "Board unavailable right now."; }
    return;
  }
  if (gen !== boardGen) return;
  const me = (a) => typeof a === "string" && typeof player === "string" && a.toLowerCase() === player.toLowerCase();
  const rows = (Array.isArray(b?.entries) ? b.entries : [])
    .filter((e) => e && typeof e === "object" && Number.isInteger(e.rank) && Number.isInteger(e.score) && typeof e.player === "string" && /^0x[0-9a-fA-F]{40}$/.test(e.player))
    .slice(0, 10).map((e) => {
      const li = document.createElement("li");
      if (me(e.player)) li.className = "me";
      li.append(cell("r", `#${e.rank}`), cell("a", me(e.player) ? "You" : boardAddr(e.player)), cell("s", `${streakText(e.score)} ${e.score === 1 ? "win" : "wins"}`));
      return li;
    });
  $("boardList").replaceChildren(...rows);
  const mine = s && s[mode];
  $("boardNote").textContent = !rows.length ? `No ${MODES[mode]} streaks yet. Escape to set one.`
    : mine && Number.isInteger(mine.cur) ? `Your ${MODES[mode]} streak ${streakText(mine.cur)} · best ${streakText(mine.best)}` : "";
}
const short = (a) => a.slice(0, 6) + "…" + a.slice(-2);
const okb = (wei) => (Number(BigInt(wei) / 10n ** 12n) / 1e6).toString();
/** ask the sponsor whether this wallet still has its free first run; repaint the Start action with the answer */
let sponsorSeq = 0, sponsorPending = 0;
/** forget the offer and void any check still in flight (after the offer is gone, after funding, after a sweep: Codex 3e91ef3c) */
function dropSponsor() { sponsorSeq++; sponsorPending = 0; sponsorAmount = null; }
async function refreshSponsor() {
  const mine = ++sponsorSeq;
  // while the answer is pending the Start action shows "Checking free run" and ignores clicks: a fast click must not open a paid
  // prompt for a wallet that still has its free run (Codex 6721bdff)
  sponsorPending = mine;
  paintStartAction();
  let amount = null;
  if (needsFunding && adapter?.sponsorOffer) { try { const o = await adapter.sponsorOffer(S.mode); amount = o ? o.amount : null; } catch { amount = null; } }
  // "a newer check started, or the offer was voided, while this one was in flight; or funding is no longer needed" -> drop this answer
  if (mine !== sponsorSeq) return;
  sponsorPending = 0;
  if (!needsFunding) { paintStartAction(); return; }
  sponsorAmount = amount;
  paintStartAction();
}
// the wallets named here must be the ones that passed the live determinism check (scope s35 §5.5)
const PORTABLE = "Your game key is rebuilt from your wallet: play from any desktop browser with MetaMask or OKX Wallet.";
const KEY_ERRORS = ["key_unsupported_wallet", "key_mismatch", "key_derive_failed", "user_rejected", "account_changed", "wallet_stale"];
function showGameKey(address) {
  $("keyNote").hidden = !address;
  $("keyNote").textContent = address ? `Game key ${short(address)}. ${PORTABLE}` : "";
}
const startInfo = $("startInfo"), startHelpPanel = $("startHelpPanel");
let helpPinned = false;
function placeStartHelp() {
  const anchor = startInfo.getBoundingClientRect();
  const card = startInfo.closest(".go").getBoundingClientRect();
  const { width, height } = startHelpPanel.getBoundingClientRect();
  const beside = card.left >= width + 12;
  const left = beside ? card.left + 10 - width : anchor.right - width;
  const top = beside ? anchor.bottom - height : card.top - height - 6;
  startHelpPanel.style.left = `${Math.max(12, Math.min(left, innerWidth - width - 12))}px`;
  startHelpPanel.style.top = `${Math.max(12, top)}px`;
}
function openStartHelp() {
  if (!startHelpPanel.matches(":popover-open")) startHelpPanel.showPopover();
  placeStartHelp();
}
startInfo.addEventListener("pointerenter", (event) => { if (event.pointerType === "mouse") openStartHelp(); });
startInfo.addEventListener("focus", () => { if (startInfo.matches(":focus-visible")) openStartHelp(); });
startInfo.onclick = () => {
  helpPinned = !helpPinned;
  if (helpPinned) openStartHelp();
  else startHelpPanel.hidePopover();
};
$("startHelp").addEventListener("pointerleave", () => {
  if (!helpPinned && !startInfo.matches(":focus-visible")) startHelpPanel.hidePopover();
});
startInfo.addEventListener("blur", () => { if (!helpPinned) startHelpPanel.hidePopover(); });
startHelpPanel.addEventListener("toggle", () => {
  const open = startHelpPanel.matches(":popover-open");
  startInfo.setAttribute("aria-expanded", String(open));
  if (!open) helpPinned = false;
});
addEventListener("resize", () => { if (startHelpPanel.matches(":popover-open")) placeStartHelp(); });

function paintStartAction() {
  $("stWallet").textContent = walletOk ? short(player) : "-";
  $("sweepBtn").hidden = !walletOk || adapter.wallet !== "injected";
  $("costNote").hidden = adapter.wallet !== "injected";          // real chain only: the local demo spends no gas
  const [label, help, amount] = !walletOk ? ["Connect wallet", "Connect MetaMask or OKX Wallet to Outguard X."]
    : needsSwitch ? ["Switch to X Layer", "Approve the network switch in your wallet. If X Layer is missing, your wallet will ask to add it."]
    : needsUnlock && unlockConfirm ? ["Confirm game key", "Sign once more to confirm that your wallet rebuilds the same game key."]
    : needsUnlock ? ["Unlock game key", "Sign the first request in your wallet to rebuild your game key."]
    : needsFunding && sponsorPending ? ["Checking free run…", "Checking whether this wallet can claim a sponsored first run."]
    : needsFunding && sponsorAmount ? ["Claim free first run", `The sponsor adds ${okb(sponsorAmount)} OKB to your game key. Your wallet pays the claim gas fee.`, `${okb(sponsorAmount)} OKB`]
    : needsFunding ? ["Fund game key", "0.03 OKB is the minimum target balance. Network fees can raise it. Your wallet shows the exact amount to add. The game key signs moves for you. After the run, you can return unused OKB.", "min 0.03 OKB"]
    : pausedRun ? ["Resume run", "Reopen your current run."]
    : ["Start run", "Start a run in the mode you selected. Your game key pays the gas for playing moves."];
  $("startBtn").textContent = label;
  $("startHelpText").textContent = help;
  $("startAmount").textContent = amount ?? "";
  $("startAmount").hidden = !amount;
  if (startHelpPanel.matches(":popover-open")) placeStartHelp();
}
paintStartAction();

// Start stays disabled while one of its actions runs: refreshStart / showStartError inside the action only record the wanted state,
// which applies when the action ends (a second click used to start a second run -> "A run is already in progress")
let startHeld = 0, startWanted = true;
function setStartDisabled(v) { startWanted = v; $("startBtn").disabled = v || startHeld > 0; }
async function holdStart(fn) {
  startHeld++;
  $("startBtn").disabled = true;
  try { return await fn(); } finally {
    startHeld--;
    $("startBtn").disabled = startWanted || startHeld > 0;
  }
}
async function refreshStart({ statsLater = false } = {}) {
  let h;
  try { h = await game.health(); } catch (e) {
    $("health").classList.add("bad");
    $("healthT").textContent = "Guards offline";
    setStartDisabled(true);
    const o = $("offline");
    o.hidden = false;
    o.innerHTML = 'Game server offline. Run: <code></code>';
    o.querySelector("code").textContent = SERVER_CMD;
    return false;
  }
  closedForNew = false;
  if (!h || !h.ok) {
    $("health").classList.add("bad");
    // closed to NEW runs, but a sealed turn / pending rescue can still be finished (client health: canFinishPending)
    if (h && (h.canFinishPending || h.canRecover)) {
      closedForNew = true;
      $("healthT").textContent = "Closed to new runs";
      $("offline").hidden = false;
      $("offline").textContent = "The game is closed to new runs. A run in progress can still be finished.";
      setStartDisabled(walletOk && !pausedRun);   // Connect / Resume stay possible so recovery can run; a NEW start is refused in begin()
      return true;
    }
    $("healthT").textContent = "Guards not ready";
    setStartDisabled(true);
    $("offline").hidden = false;
    $("offline").textContent = `The guards are not ready yet (code ${h ? h.reason : "?"}). Try again in a moment.`;
    return false;
  }
  $("health").classList.remove("bad");
  $("healthT").textContent = "Guards online";
  $("offline").hidden = true;
  setStartDisabled(!walletOk && adapter.wallet !== "injected");
  if (!walletOk) { refreshBoard(); return true; }
  const stats = (async () => { try {
    const c = await game.career();
    $("stRuns").textContent = c.runs;
    $("stEsc").textContent = c.escapes;
    // textContent only: career values come from the adapter (a chain RPC or the demo server), never trusted as HTML
    const best = $("stBest"); best.textContent = "";
    if (c.best == null || !Number.isSafeInteger(Number(c.best))) best.textContent = "-";
    else { best.append(String(Number(c.best))); const sm = document.createElement("small"); sm.textContent = " turns"; best.append(sm); }
  } catch (e) { /* stats are optional */ } })();
  if (statsLater) { stats.then(refreshBoard); return true; }   // a Start hold waits for the health decision only; the board still follows the stats
  await stats;
  refreshBoard();
  return true;
}
async function loadMap() {
  if (S.map) return;
  S.map = await game.map();
  S.names = S.map.rooms.map((name) =>
    name === "East Stairs" ? "East Room" : name === "West Stairs" ? "West Room" : name
  );
}

const begin = (mode, options) => holdStart(() => beginRun(mode, options));
async function beginRun(mode, { runAgain = false } = {}) {
  if (closedForNew) { showStartError("The game is closed to new runs."); setStartDisabled(true); return; }
  const btn = $("startBtn");
  const stop = busy(btn, "Starting");
  setStartDisabled(true);   // as busy() did before the hold: only a later state write (showStartError, refreshStart) re-enables Start
  try {
    await loadMap();
    const B = await game.startRun(mode);
    if (B) { writeRecord(`${storagePrefix()}:history`, { runId: B.runId, turns: {} }); enterRun(B); }
    else enterPrepRetry(mode);   // the run is mined but its first prep failed: retry prep, never start over
  } catch (e) {
    paintStartAction();
    if (e?.state === "needs_switch_click") {
      needsSwitch = true;
      paintStartAction();
      $("end").hidden = true;
      screen("start");
      clearStartMessage();
      return;
    } else if (e?.code === "key_locked") {
      needsUnlock = true; unlockConfirm = false;
      $("end").hidden = true;
      screen("start");
      clearStartMessage();
      return;
    } else if (e?.state === "needs_fund_click") {
      needsFunding = true;
      paintStartAction();
      $("end").hidden = true;
      screen("start");
      if (runAgain) showStartError("Top up your game key to run again.");
      else clearStartMessage();
      refreshSponsor();
      return;
    } else if (document.body.dataset.screen === "run") {
      showError(e);
      return;
    }
    offerDismiss(e);
    showStartError(e?.message || "Could not start the run. Try again.");
  } finally { stop(); paintStartAction(); }
}
// A wallet request lost to a reload (rejected while the tab was gone) stays UNKNOWN and blocks every wallet action: offer to clear it.
function offerDismiss(e) {
  // only a request that was never broadcast can be cleared (the wallet refuses one with a hash): pick that one, not just the first blocker
  const stuck = e?.code === "wallet_pending" && Array.isArray(e.live) ? e.live.find((i) => i.status === "UNKNOWN" && !i.sent) : null;
  for (const b of [$("dismissBtn"), $("dismissEndBtn")]) {
    if (!stuck || !stuck.id || !adapter.dismissWallet) { b.hidden = true; continue; }
    b.dataset.intent = stuck.id;
    b.hidden = false;
  }
}
const onDismiss = (b) => async () => {
  if (b.disabled || b.hidden || !b.dataset.intent) return;
  if (!confirm("Clear the stuck wallet request? Do this only if your wallet shows no pending request. If it is sent after all, the game will notice it.")) return;
  b.disabled = true;
  try {
    await adapter.dismissWallet(b.dataset.intent);
    $("dismissBtn").hidden = true; $("dismissEndBtn").hidden = true;
    if (b.id === "dismissEndBtn") $("endMemo").textContent = "Cleared. Try the rescue again.";
    else showStartError("Cleared. You can continue.");
  } catch (e) {
    if (b.id === "dismissEndBtn") $("endMemo").textContent = e?.message || "Could not clear the wallet request.";
    else showStartError(e?.message || "Could not clear the wallet request.");
  } finally { b.disabled = false; }
};
$("dismissBtn").onclick = onDismiss($("dismissBtn"));
$("dismissEndBtn").onclick = onDismiss($("dismissEndBtn"));
function showStartError(message) {
  setStartDisabled(false);
  $("offline").hidden = false;
  $("offline").textContent = message;
}
function clearStartMessage() {
  setStartDisabled(false);
  $("offline").hidden = true;
  $("offline").textContent = "";
}
$("startBtn").onclick = () => {
  if (startHeld) return;                          // an action from this button is still running
  if (!needsSwitch && needsFunding && sponsorPending) return;   // wait only when the button is showing the funding action
  return holdStart(startClick);
};
async function startClick() {
  if (!needsSwitch && needsFunding && sponsorPending) return;
  if (walletOk && !needsFunding && !needsSwitch && !needsUnlock) {
    if (!pausedRun) return begin(S.mode);
    pausedRun = false;
    const stop = busy($("startBtn"), "Resuming");
    try { return await recoverOnBoot({ held: true }); } finally { stop(); paintStartAction(); }
  }
  const switching = walletOk && needsSwitch;
  setStartDisabled(true);   // as busy() did before the hold
  const stop = busy($("startBtn"), !walletOk ? "Connecting" : needsSwitch ? "Switching" : needsUnlock ? "Check your wallet" : sponsorAmount ? "Claiming" : "Funding");
  try {
    if (!walletOk) {
      const identity = await adapter.connect();
      player = identity.player;
      walletOk = true;
      game = createGame({ adapter, storage, player, onPhase });
      settleWalletInBackground(player);
      // "no derived game key on this device yet" -> the Unlock step comes before anything that reads or plays a run
      if (identity.locked) { needsUnlock = true; unlockConfirm = false; showGameKey(null); clearStartMessage(); return; }
      showGameKey(identity.sessionKey);
    } else if (switching) {
      showStartError("Check your wallet for the X Layer request.");
      await adapter.switchChain();   // a wallet that fires chainChanged reloads the page
      needsSwitch = false;
      if (needsUnlock) { clearStartMessage(); return; }
    } else if (needsUnlock) {
      const u = await adapter.unlockKey();
      if (u.state === "confirm") { unlockConfirm = true; clearStartMessage(); return; }
      needsUnlock = false; unlockConfirm = false;
      showGameKey(u.address);
    } else {
      await adapter.fund(S.mode, { expectSponsored: sponsorAmount != null });   // the action the button showed: free claim, or a paid transfer
      needsFunding = false;
      dropSponsor();
    }
    paintStartAction();
    if (await refreshStart()) await recoverOnBoot({ held: true });
  } catch (e) {
    if (switching && needsSwitch) {
      const next = e?.code === "account_changed" || e?.code === "wallet_unavailable"
        ? "Reload this page and reconnect your wallet."
        : "Open your wallet to check for a pending request, or switch to X Layer there. Then click Switch to X Layer again.";
      showStartError(`${e?.message || "Could not switch to X Layer."} ${next}`);
      return;
    }
    if (e?.state === "needs_switch_click") { needsSwitch = true; clearStartMessage(); return; }
    // a refused or abandoned unlock starts again from the first signature (nothing was written or funded)
    if (needsUnlock && KEY_ERRORS.includes(e?.code)) { unlockConfirm = false; showStartError(e.message || "Could not unlock the game key."); return; }
    // the free run went away between the label and the click: nothing was sent; show the paid action and its hint, the next click is explicit
    if (e?.code === "sponsor_gone") { dropSponsor(); showStartError(e.message); return; }
    offerDismiss(e); showStartError(e?.message || "Could not complete the wallet request.");
  } finally { stop(); paintStartAction(); }
}
function settleWalletInBackground(account) {
  async function check() {
    if (!document.hidden && walletOk && player === account) {
      try {
        await navigator.locks.request(`ogx:wallet-resolution:${account.toLowerCase()}`, { ifAvailable: true }, async (lock) => {
          if (lock) await adapter.resolveWallet();
        });
      } catch { /* a later pass can retry reads without prompting */ }
    }
    setTimeout(check, 15_000);
  }
  setTimeout(check, 15_000);
}
$("sweepBtn").onclick = async () => {
  const b = $("sweepBtn");
  if (b.disabled || b.hidden || $("startBtn").disabled) return;
  const stop = busy(b, "Returning funds");
  setStartDisabled(true);
  try {
    const { swept } = await adapter.sweepKeys();
    needsFunding = false;
    dropSponsor();
    paintStartAction();
    showStartError(swept.length ? "Unused OKB returned to your wallet." : "No unused OKB to return.");
  } catch (e) {
    showStartError(e?.code === "wallet_pending"
      ? "A wallet request is still in progress. Try again when it finishes."
      : e?.message || "Could not return unused OKB.");
  } finally {
    stop();
    b.textContent = "Return unused OKB";
    b.disabled = false;
  }
};
if (adapter.wallet === "injected") {
  for (const event of ["accountsChanged", "chainChanged"]) {
    globalThis.ethereum.on?.(event, () => { if (walletOk) location.reload(); });
  }
}
$("again").onclick = () => {
  // a retry this dialog started (live read / rescue offer) is still running: a 2nd click must not fall through to begin() (Codex 6411b9d5);
  // a real end card (endButtons "end") clears the block
  if (retryFn) { const f = retryFn; retryFn = null; const p = Promise.resolve().then(f); againRetry = p; p.finally(() => { if (againRetry === p) againRetry = null; }).catch(() => {}); return; }
  if (againRetry || startHeld) return;
  $("end").hidden = true;
  return begin(S.mode, { runAgain: true });
};
function returnToTitle(preserveRun) {
  pausedRun = preserveRun;
  scene.focusGear(false);
  screen("start");
  paintStartAction();
  refreshStart();
}
$("change").onclick = () => returnToTitle(false);
$("leaveRun").onclick = () => {
  if (S.busy || S.revealing || !$("end").hidden || S.B?.status !== "active") return;
  $("runDetails").open = false;
  returnToTitle(true);
};

// ---------------------------------------------------------------- Run: HUD + board
const rn = (id) => S.names[id] ?? "?";
const arrowOf = (a) => (Array.isArray(a) ? { g: a[0], room: a[1], num: a[2], den: a[3] } : a);
const arrowsOf = (B) => (B.arrows || []).map(arrowOf);
const pct = (a) => Math.round((a.num / a.den) * 100);

// 3D tags: built once, per slot
const tagEls = {}, bubEls = {};
let ambushMarker, ambushRoom;
function buildTags() {
  if (tagEls.you) return;
  const mkTag = (k, html, col) => {
    const d = document.createElement("div"); d.className = "ptag"; d.style.borderColor = col; d.innerHTML = html;
    scene.track(d, () => scene.head(k)); return d;
  };
  ambushMarker = document.createElement("div");
  ambushMarker.className = "ptag ambush-marker";
  ambushMarker.textContent = "G1b · Ambush plan";
  ambushMarker.hidden = true;
  scene.track(ambushMarker, () => scene.roomAnchor(ambushRoom));
  tagEls.you = mkTag("you", "YOU", "#ff9f1c");
  const cols = COLORS;
  for (let g = 0; g < 4; g++) {
    tagEls[g] = mkTag(g, `${GN[g]}<span class="q">?</span>`, cols[g]);
    const b = document.createElement("div"); b.className = "bub"; b.hidden = true; b.textContent = "thinking…";
    scene.track(b, () => { const h = scene.head(g); return h && h.add({ x: 0, y: 1.1, z: 0 }); });
    bubEls[g] = b;
  }
}
function guardLive(B, g) { return g < 3 || B.lockdown; }

function posMap(B) {
  const m = { you: rn(B.room) };
  for (let g = 0; g < 4; g++) m[g] = guardLive(B, g) && B.pos[g] != null ? rn(B.pos[g]) : null;
  return m;
}

function drawArrows(B) {
  const arrows = arrowsOf(B).filter(a => guardLive(B, a.g));
  const hint = B.forecastHint;
  const ambush = arrows.find(a => a.g === 3);
  ambushRoom = ambush ? rn(ambush.room) : null;
  ambushMarker.hidden = !ambushRoom;
  const paths = arrows.filter(a => a.g !== 3).map(a => ({ key: a.g, to: rn(a.room), color: COLORS[a.g] }));
  if (hint) paths.push({ key: "you", id: "forecast", to: rn(hint.room), dashed: true, color: COLORS[hint.guard], opacity: .55 + hint.confidence * .15 });
  scene.setArrows(paths);
  $("forecastCue").hidden = !hint;
  $("forecastGuess").textContent = hint ? `${GN[hint.guard]} expects you in ${rn(hint.room)}` : "";
  $("forecastConfidence").textContent = hint ? `Confidence ${hint.confidence}/3` : "";
}

function hearts(B) {
  const max = B.livesMax ?? 3, n = B.lives ?? max;
  const el = $("hLives");
  el.setAttribute("aria-label", `${n} of ${max} lives left`);
  el.innerHTML = "";
  for (let i = 0; i < max; i++) { const s = document.createElement("span"); s.textContent = "♥"; if (i >= n) s.className = "off"; el.append(s); }
}
function hud(B, alertSounded = false) {
  const max = B.turns ?? 24;
  const used = Math.min(B.turn ?? 0, max);
  $("hTurn").textContent = `${B.status === "active" ? Math.min(used + 1, max) : used} of ${max}`;
  $("turnProgress").max = max;
  $("turnProgress").value = used;
  $("turnProgress").classList.toggle("near-limit", max - used <= 3);
  $("turnProgress").setAttribute("aria-valuetext", `${used} of ${max} turns used`);
  $("turnLimit").textContent = B.status === "active" && max - used <= 3 ? `${max - used} turns left` : "";
  $("hMode").dataset.mode = B.mode;
  // the legend lists only arrows this mode can show: Easy has no prediction (dashed), Hard has no placement plans (solid)
  $("legendForecast").hidden = B.mode === "easy";
  $("legendPlan").hidden = B.mode === "hard";
  scene.setAlert(B.alert ?? 0);
  sfx.setAlert(B.alert ?? 0, B.runId, alertSounded);
  S.beat = B.status === "active" && (max - used <= 3 || (B.lives ?? max) === 1) ? ((B.alert ?? 0) >= 2 ? 96 : 66) : 0;
  syncLoops();
  hearts(B);
  const alertMax = B.alertMax ?? 3;
  $("legacyLockdown").hidden = alertMax === 2;
  $("legacyAmbusher").hidden = alertMax === 2;
  const al = $("hAlert");
  al.textContent = alertMax === 3 && B.alert === 3 ? "3 / 3 · Lockdown" : `${B.alert ?? 0} / ${alertMax}`;
  al.style.color = (B.alert ?? 0) >= 2 ? "var(--warn)" : "";
  $("hMode").textContent = MODES[B.mode] || B.mode;
}

function chips() {
  const B = S.B, box = $("chips");
  box.innerHTML = "";
  const arrows = B ? arrowsOf(B) : [];
  const col = ["var(--g1)", "var(--g2)", "var(--g3)", "var(--g4)"];
  for (let g = 0; g < 4; g++) {
    if (!B || !guardLive(B, g)) continue;
    const d = document.createElement("div"); d.className = "gc";
    const dot = document.createElement("div"); dot.className = "dot"; dot.style.background = col[g]; dot.textContent = GN[g];
    const t = document.createElement("span");
    const a = arrows.find((x) => x.g === g);
    if (S.busy && ["thinking", "revealing", "resolved"].includes(S.phase) && g < 3) {
      const r = S.ready[g];
      t.innerHTML = r ? "ready ✓" : "thinking…";
    } else {
      const status = guardPlanText(B, g, a, S.names);
      if (a && !guardStunned(B, g)) {
        d.classList.add("shown");
        const plan = document.createElement("b");
        plan.textContent = status;
        t.append(plan);
      } else {
        t.textContent = status;
      }
    }
    d.append(dot, t); box.append(d);
  }
  for (let g = 0; g < 3; g++) {
    bubEls[g].hidden = !(S.busy && S.phase === "thinking");
    bubEls[g].textContent = S.ready[g] ? "ready ✓" : "thinking…";
  }
}

function strip() {
  const st = $("strip");
  const p = S.phase;
  st.hidden = !(S.busy && p);
  $("phaseStatus").textContent = S.busy ? "Moves locked" : "";
  scene.focusGear(!st.hidden && p !== "resolved");
  const n = S.ready.filter(Boolean).length;
  const seal = $("sSeal"), gu = $("sGuards"), rv = $("sRev");
  gu.textContent = p === "thinking" ? `Guards thinking ${n}/3` : `Guards ${n}/3`;
  const cls = (el, done, on) => { el.className = done ? "done" : on ? "on" : ""; };
  cls(seal, p !== "committing", p === "committing");
  cls(gu, p === "revealing" || p === "resolved", p === "thinking");
  cls(rv, p === "resolved", p === "revealing");
  seal.textContent = (p !== "committing" ? "✓ " : "") + "Sealing move";
}

// The looping sounds follow the game state. They are never started or stopped by the event that happened to precede them, so an error, a
// retry, leaving the run, ending it, or mute/unmute can neither leave a loop running nor leave it silent.
//   thinking blips: only while a run is on screen, no end/rescue card is up, guards are preparing and the turn has not failed
//   heartbeat:      only while a run is on screen, no end/rescue card is up, and the last board said "one life or three turns left"
if (qs.get("sfxdebug") === "1") Object.assign(globalThis, { __ogxSfx: sfx, __ogxS: S, __ogxHud: (B) => hud(B), __ogxSync: () => syncLoops() });   // opt-in handles for loop probes only
function syncLoops() {
  const inRun = document.body.dataset.screen === "run" && $("end").hidden;
  sfx.loop("think", inRun && S.busy && S.phase === "thinking" && !S.sfxHalt);
  sfx.heartbeat(inRun ? S.beat || 0 : 0);
}
new MutationObserver(syncLoops).observe($("end"), { attributes: true, attributeFilter: ["hidden"] });
new MutationObserver(syncLoops).observe(document.body, { attributes: true, attributeFilter: ["data-screen"] });

function onPhase(e) {
  if (turnTiming && e.phase !== turnTiming.phase) {
    const now = performance.now();
    recordTiming(`turn:${turnTiming.phase}`, turnTiming.phaseStart);
    turnTiming.phase = e.phase;
    turnTiming.phaseStart = now;
  }
  const wasReady = S.ready.slice();
  S.phase = e.phase;
  S.sfxHalt = false;   // a phase event means the turn is moving again (a retry that re-enters "thinking" included)
  if (e.phase !== S.sfxPhase) { S.sfxPhase = e.phase; if (e.phase === "committing") sfx.on("seal"); else if (e.phase === "revealing") sfx.on("reveal"); }
  setWaiting({ committing: "Sealing move", thinking: "Preparing guards", revealing: "Waiting for reveal" }[e.phase] || "");
  if (e.phase === "committing") S.ready = [false, false, false];
  if (e.ready) S.ready = e.ready.slice();
  S.ready.forEach((r, g) => { if (r && !wasReady[g]) sfx.on("ready", g); });
  syncLoops();
  strip(); chips();
}

function dock() {
  const B = S.B, box = $("mBtns");
  $("moveBar").toggleAttribute("data-busy", S.busy);
  box.innerHTML = "";
  $("movePreview").hidden = true;
  $("moveBar").hidden = !B || B.status !== "active";
  if (!B || B.status !== "active") { $("mFrom").textContent = ""; return; }
  const gate = gateAction(B.room, B.opening, "A");
  const inCell = B.room === 0;
  $("mFrom").classList.toggle("gate-open", gate === "Exit through the gate");
  $("mFrom").textContent = rn(B.room);
  const context = gate === "Exit through the gate" ? "Gate open. Advance to escape."
    : gate ? "Advance to unlock the gate." : inCell ? "Hold is safe here." : "";
  $("moveContext").textContent = context;
  $("moveContext").hidden = !context;
  let touchPreview;
  for (const m of B.legal || []) {
    const b = document.createElement("button");
    b.dataset.move = m.move;
    const k = document.createElement("kbd"); k.textContent = m.move;
    const same = m.dest === B.room;
    const label = gateAction(B.room, B.opening, m.move)
      || (m.move === "H" ? "Hold here" : same ? VERB[m.move] : `${VERB[m.move]} → ${rn(m.dest)}`);
    const [action, destination] = label.split(" → ");
    const text = document.createElement("span");
    text.className = "move-label";
    text.textContent = action;
    if (destination || m.move === "H" || gateAction(B.room, B.opening, m.move) === "Open gate") {
      const detail = document.createElement("small");
      detail.textContent = destination || "Stay in this room";
      text.append(" ", detail);
    }
    b.append(k, " ", text);
    if (m.move === "H") b.title = inCell ? "Stay safely in the Cell for one turn." : "Stay in this room. A guard can still catch you here.";
    b.disabled = S.busy;
    if (!S.busy && m === B.legal[0]) b.classList.add("pri");
    const preview = () => {
      if (S.busy) return;
      const reachable = reachableGuards(B, m.dest).map(g => GN[g]);
      const destination = gateAction(B.room, B.opening, m.move) === "Open gate"
        ? `Unlock gate · stay at ${rn(B.room)}` : `Destination · ${rn(m.dest)}`;
      const reach = reachable.length ? ` · Can reach: ${reachable.join(", ")}` : "";
      $("movePreview").textContent = destination + reach;
      $("movePreview").hidden = false;
      scene.setLegal([rn(m.dest)]);
    };
    const clear = () => {
      $("movePreview").hidden = true;
      scene.setLegal((B.legal || []).map(action => rn(action.dest)));
    };
    b.addEventListener("pointerenter", preview);
    b.addEventListener("pointerleave", clear);
    b.addEventListener("focus", preview);
    b.addEventListener("blur", clear);
    b.setAttribute("aria-describedby", "movePreview");
    b.onclick = (event) => {
      if (event.pointerType === "touch" && touchPreview !== m.move) {
        touchPreview = m.move;
        preview();
        $("movePreview").textContent += " · Tap again to move";
        return;
      }
      play(m.move);
    };
    box.append(b);
  }
}
function lock(on) {
  S.busy = on;
  S.sfxPhase = null; if (!on) S.sfxHalt = false;   // locking for Renew/Move after an error keeps the halt; the retry's phase event clears it
  $("moveBar").toggleAttribute("data-busy", on);
  if (on) {
    $("runDetails").open = false;
    $("card").hidden = true;
    $("movePreview").hidden = true;
  }
  $("leaveRun").disabled = on;
  $("renewSession").disabled = on;
  document.querySelectorAll("#mBtns button").forEach((b) => (b.disabled = on));
  if (!on) { setWaiting(""); S.phase = null; $("strip").hidden = true; scene.focusGear(false); }
  if (!on && S.B?.status === "active") { dock(); drawArrows(S.B); }
  chips();
  syncLoops();
}

function render(B) {
  S.B = B;
  showHistory(B.runId);
  hud(B);
  scene.setGates(rn(B.room), B.opening);
  scene.setPeople(posMap(B));
  scene.setLegal((B.legal || []).map((m) => rn(m.dest)));
  const q = (g) => tagEls[g].querySelector(".q");
  for (let g = 0; g < 4; g++) {
    const shown = arrowsOf(B).some((a) => a.g === g);
    const stunned = guardStunned(B, g);
    q(g).hidden = shown && !stunned;
    q(g).textContent = stunned ? "Stunned · skips this turn" : (arrowsOf(B).some(a => a.g === g && a.room === B.pos?.[g]) ? "Plans to stay" : "?");
    if (q(g).textContent === "Plans to stay") q(g).hidden = false;
    q(g).title = stunned ? "Skips this turn" : q(g).textContent === "Plans to stay" ? "The guard may still move if placement rolls differently" : "Next move hidden";
    tagEls[g].hidden = !guardLive(B, g);
  }
  drawArrows(B);
  chips(); dock();
}

function enterRun(B) {
  if (S.B?.runId !== B.runId) {
    sfx.on("start");
    $("sessionSection").hidden = true;
    $("renewSession").hidden = true;
    $("runDetails").open = false;
  }
  buildTags();
  $("err").hidden = true; $("card").hidden = true; $("end").hidden = true;
  S.busy = false; S.phase = null;
  $("leaveRun").disabled = false;
  screen("run");
  render(B);
  refreshSession();
}

// ---------------------------------------------------------------- input
function outcomeSound(E, R) {
  const caught = E.caught === true || (Array.isArray(E.catchers) && E.catchers.length > 0);
  if (R.status === "escaped") return sfx.on("escape");
  if (caught) sfx.on("caught", R.lives ?? 0);
  else if (Array.isArray(E.stunned) && E.stunned.length) sfx.on("stun");
  else if ((E.opening === true || E.opening === 1) && R.status === "active") sfx.on("gate");
  else sfx.on("clean");
  if (E.lockdown_started === true) { setTimeout(() => sfx.on("lockdown"), caught ? 1400 : 250); return true; }   // true: hud() must not sting this rise again
  return false;
}
async function play(move) {
  if (renewalPending || S.busy || S.revealing || !S.B || S.B.status !== "active") return;
  if (!(S.B.legal || []).some((m) => m.move === move)) return;
  if (timingEnabled) {
    const start = performance.now();
    turnTiming = { start, phaseStart: start, phase: "input" };
  }
  $("err").hidden = true;
  sfx.on(move);
  lock(true);
  try { await settle(() => game.play(move)); }
  finally { turnTiming = undefined; }
}
async function settle(fn) {
  let res;
  try { res = await fn(); } catch (e) { showError(e); return; }
  await afterTurn(res);
}
function showError(e) {
  S.sfxHalt = true; S.sfxPhase = null; syncLoops();   // the turn failed: stop the thinking loop; the retry's phase event starts exactly one
  sfx.on("error");
  if (e?.code === "window_closed" && e.runId != null && e.turn != null) {
    return showSealMissing({ runId: e.runId, turn: e.turn, message: "The reveal window closed. Forfeit this run to start another." });
  }
  S.lastErr = e;
  $("errDetails").open = false;
  $("errDetails").hidden = !e?.code;
  $("errCode").textContent = e?.code ? [e.code, e.revert?.name].filter(Boolean).join(" · ") : "";
  const elsewhere = ["wrong_key", "legacy_run_elsewhere"].includes(e?.code) && adapter.moveRun;
  const sessionError = ["key_expired", "wrong_key", "legacy_run_elsewhere"].includes(e?.code);
  const tab = e?.code === "busy_tab";
  const noRun = e?.code === "no_run";
  const fund = e?.code === "no_funds" && adapter.wallet === "injected" && adapter.fund;
  const phase = e?.stage ?? S.phase;
  const retry = typeof e?.retry === "function" && !sessionError && !tab && !noRun;
  $("errMsg").textContent = e?.code === "key_expired" ? "Your session ended. Renew to keep playing."
    : elsewhere ? "This run is played from another browser. Continue there, or move it to this device."
    : sessionError ? "This window is using a different game key. Choose Renew session to keep playing."
    : tab ? "This session may be open in another window. Close it, then check again."
    : noRun ? "This run may have ended in another browser. Check again to refresh the game."
    : (e?.message || "The action could not finish.").replace(/ *\[[A-Za-z][A-Za-z0-9_]*\]$/, "");
  $("err").hidden = false;
  $("strip").hidden = true; scene.focusGear(false); setWaiting("");
  const btn = $("errBtn");
  btn.disabled = false;
  btn.textContent = fund ? "Fund game key" : elsewhere ? "Move run to this device" : sessionError && adapter.renewSession ? "Renew session" : retry
    ? ({ committing: "Retry sealing move", thinking: "Retry guard forecasts", revealing: "Retry reveal" }[phase] || "Resume turn")
    : "Check again";
  // the run whose PREPARE stopped at no_funds (tagged in showPrepRetry): only then does Fund continue by itself, with a run-bound prepare
  const fundRun = fund && e?.prepRun != null ? e.prepRun : null;
  const panelRunId = S.B?.runId ?? null;   // the run on screen when this panel was built
  let panelReadRun = null;   // Move panel: the run its own fresh sessionInfo read saw (S.B can be stale here: Codex 18dbb56f)
  const checkAgain = panelRecovery();   // this panel's own recovery handler (single use)
  btn.onclick = () => {
    if (fund) {
      btn.disabled = true;
      return guarded(async () => {
        await adapter.fund(S.mode);
        // a run still bound to an OLD key: funding only ever tops up the game key, so the run must move to it before it can continue (s35 scenario 24)
        const info = adapter.moveRun && adapter.sessionInfo ? await adapter.sessionInfo().catch(() => null) : null;
        // move only the run this panel was for (another run that became live meanwhile -> the explicit Resume below)
        const panelRun = fundRun ?? panelRunId;
        if (info && info.canMove && panelRun != null && info.runId === panelRun) { btn.disabled = false; return moveCurrentRun(panelRun); }
        btn.disabled = false;
        // funded, and the live run is still the one this panel was for: carry on without another click (task 2)
        // no recover() here (it could replay a stored move): only the prepare, bound to fundRun (another run -> run_changed, nothing sent)
        if (fundRun != null && info && info.active && info.runId === fundRun) { $("err").hidden = true; return dispatchOrRetry({ autoPrep: fundRun }); }
        // otherwise (fund panel from play, run changed, or no run read): as before, the player resumes explicitly
        $("errMsg").textContent = "Game key funded. Resume your pending turn.";
        btn.textContent = "Resume pending turn";
        btn.onclick = panelRecovery();
      }, showError);
    }
    if (elsewhere) return moveCurrentRun(panelReadRun);   // only the run this panel read; changed -> "Check again" builds a fresh panel (Codex 80f0917f M2)
    if (sessionError && adapter.renewSession) return renewCurrentSession();
    $("err").hidden = true;
    if (retry) { S.busy = true; return settle(() => e.retry()); }
    if (tab) {
      return guarded(async () => {
        await game.live(); // inspect without retrying a send or replacing a stored seal
        $("err").hidden = false;
        $("errMsg").textContent = "If the other window is closed, you can resume the turn here.";
        btn.textContent = "Resume pending turn";
        btn.onclick = panelRecovery(typeof e.retry === "function" ? () => settle(() => e.retry()) : undefined);
      }, showError);
    }
    return checkAgain();
  };
  btn.focus();
  // the Move button is withheld when the turn was sealed on the other browser (scope 3.5; Codex ad45a336 F4b): read the run, then swap the panel
  const movePanel = btn.onclick;   // only THIS panel may be swapped, and never while a Move / renewal runs (Codex c5f87e77)
  if (elsewhere && adapter.sessionInfo) adapter.sessionInfo().then((info) => { panelReadRun = info?.runId ?? null; if (S.lastErr === e && !$("err").hidden && btn.onclick === movePanel && !renewalPending && info && !info.canMove) showMoveBlocked(info); }).catch(() => {});
}
async function refreshSession() {
  if (!adapter.sessionInfo || sessionUpdating || S.busy || S.revealing || renewalPending
      || document.hidden || document.body.dataset.screen !== "run" || S.B?.status !== "active") return;
  sessionUpdating = true;
  const runId = S.B.runId;
  try {
    const info = await adapter.sessionInfo();
    if (S.B?.runId !== runId || info.runId !== runId || !info.active || S.busy) return;
    const remaining = Math.max(0, info.expiry - info.head);
    $("sessionSection").hidden = false;
    $("sessionTime").hidden = false;
    $("sessionTime").textContent = info.head > info.expiry ? "Session expired"
      : `${remaining <= 600 ? "Session expiring soon" : "Session"} · ${remaining} blocks (about ${Math.ceil(remaining / 60)} min)`;
    // renew re-binds THIS device's key only; a run played elsewhere is moved from the error panel (Move run to this device)
    $("renewSession").hidden = !info.matches || remaining > 600;
  } catch { /* the next state read refreshes the display */ }
  finally { sessionUpdating = false; }
}
async function renewCurrentSession() {
  if (renewalPending || !adapter.renewSession || S.revealing) return;
  renewalPending = true;
  lock(true);
  $("err").hidden = false;
  $("errMsg").textContent = "Waiting for session renewal";
  $("errBtn").disabled = true;
  $("renewSession").disabled = true;
  try {
    const runId = S.B?.runId ?? (await adapter.sessionInfo()).runId;
    await adapter.renewSession(runId);
    $("err").hidden = true;
    const recovered = await game.recover();
    if (recovered) await afterTurn(recovered);
    else await dispatchOrRetry();
  } catch (e) {
    showError(e);
    if (["user_rejected", "tx_unknown"].includes(e.code)) {
      $("errBtn").textContent = e.code === "user_rejected" ? "Renew session" : "Check again";
      $("errBtn").onclick = e.code === "user_rejected" ? renewCurrentSession : panelRecovery();
    }
  } finally {
    renewalPending = false;
    $("errBtn").disabled = false;
    $("renewSession").disabled = false;
    refreshSession();
  }
}
const MOVE_ACK = "Move this run to this device?\n\nIf a move gets sealed on the other browser meanwhile, reveal it there before its window closes, or the run can be forfeited.";
/** no Move button when the run cannot move here (seal on the other browser, no game key): say what to do instead */
function showMoveBlocked(info) {
  $("err").hidden = false;
  $("errMsg").textContent = info?.moveBlocked === "seal_elsewhere"
    ? `This turn was sealed on the other browser. Reveal it there before block ${info.revealBy}; then you can move the run here.`
    : info?.moveBlocked === "key_locked" ? "Unlock your game key first (Start screen)." : "The run changed. Check again.";
  $("errBtn").textContent = "Check again";
  $("errBtn").disabled = false;   // a panel owns its button state (Codex 67a679a3: inherited a locked prepare's disabled button)
  $("errBtn").onclick = panelRecovery();
}
/** "Move run to this device" (s35 §3.5): only when the turn is not sealed, or sealed with the seal held here; the client re-checks inside the prompt */
/** A recovery button's handler ("Resume pending turn", "Check again"). Each panel gets its own single-use handler: the first click hides the
 *  panel and starts the recovery, re-clicks are ignored (suite4: Resume stayed live while it ran, clicked 3x). A rejection shows the error panel. */
function panelRecovery(fn = () => recoverOnBoot()) {
  let used = false;
  return async () => {
    if (used) return;
    used = true;
    $("err").hidden = true;
    try { return await fn(); } catch (e) { showError(e); }
  };
}
async function moveCurrentRun(expectedRunId = null) {   // expectedRunId: the run a Fund panel was for; another live run is never moved (Codex dc730a37 M2)
  if (renewalPending || !adapter.moveRun || S.revealing) return;
  renewalPending = true;   // claimed BEFORE the first await: a second Move click during the eligibility read is ignored (Codex c5f87e77)
  let info;
  try {
    info = await adapter.sessionInfo().catch(() => null);
    if (!info || !info.canMove) { renewalPending = false; return showMoveBlocked(info); }
    if (expectedRunId != null && info.runId !== expectedRunId) { renewalPending = false; return showMoveBlocked(null); }   // "The run changed. Check again."
    if (!confirm(MOVE_ACK)) { renewalPending = false; return; }
  } catch (x) { renewalPending = false; throw x; }   // a synchronous throw must not leave play() blocked (Codex 9be9d24a)
  lock(true);
  $("err").hidden = false;
  $("errMsg").textContent = "Waiting for your wallet to move the run";
  $("errBtn").disabled = true;
  try {
    const m = await adapter.moveRun(info.runId);
    if (m.committed && !m.sealHere) {
      $("errMsg").textContent = `Moved. A move was sealed on the other browser meanwhile: reveal it there before block ${m.revealBy}.`;
      $("errBtn").textContent = "Check again";
      $("errBtn").onclick = panelRecovery();
      return;
    }
    $("err").hidden = true;
    const recovered = await game.recover();
    if (recovered) await afterTurn(recovered);
    else await dispatchOrRetry({ autoPrep: info.runId });
  } catch (e) { showError(e); }
  finally { renewalPending = false; if ($("errBtn").onclick !== lockedPrep) $("errBtn").disabled = false; refreshSession(); }   // except the locked prepare panel
}
$("renewSession").onclick = () => { if (!S.busy && !S.revealing) return renewCurrentSession(); };
setInterval(refreshSession, 20000);
addEventListener("keydown", (e) => {
  if (e.metaKey || e.ctrlKey || e.altKey) return;
  if (S.revealing && (e.key === " " || e.key === "Enter")) { e.preventDefault(); skip(); return; }
  if (document.body.dataset.screen !== "run" || e.repeat || !$("end").hidden) return;
  const k = e.key.length === 1 ? e.key.toUpperCase() : "";
  if ("ASRH".includes(k) && k) play(k);
});

// ---------------------------------------------------------------- reveal (<= 2.5 s, skippable)
let skipped = false, skipRes = null, skipP = null;
$("skipReveal").onclick = () => skip();
function skip() { skipped = true; if (skipRes) skipRes(); }
const lifeWord = (n) => `${n} ${n === 1 ? "life" : "lives"}`;
const isObj = (x) => x != null && typeof x === "object";

// mined reveal whose event could not be decoded yet: the move is RESOLVED on chain. Never re-reveal; only re-read.
async function showDecodeFailed(res, { held = false } = {}) {   // held only for the automatic retries inside a Start action, never the manual Read result
  S.busy = true; S.revealing = false;
  $("strip").hidden = true; scene.focusGear(false);
  $("err").hidden = false;
  $("errDetails").hidden = true;
  const btn = $("errBtn");
  btn.hidden = true;
  const start = performance.now();
  $("errMsg").textContent = "Reading result…";
  const timer = setInterval(() => { $("errMsg").textContent = `Reading result… · ${elapsed(start)}s`; }, 1000);
  try {
    for (const delay of [0, 750, 1500]) {
      if (typeof res.retryDecode !== "function") break;
      if (delay) await new Promise(resolve => setTimeout(resolve, delay));
      try { res = await res.retryDecode(); } catch { continue; }
      if (!res.decodeError) {
        recordTiming("turn:result-recovery", start);
        $("err").hidden = true;
        return afterTurn(res, { held });
      }
    }
  } finally {
    clearInterval(timer);
    btn.hidden = false;
  }
  $("errMsg").textContent = "Your move resolved. The result is still loading.";
  btn.textContent = "Read result";
  btn.disabled = false;
  btn.onclick = () => showDecodeFailed(res);
}
// ONE live-state dispatcher (boot, stale reveal, rescue transitions): read the live run and show what it needs. Never falls back to Start over a live run.
async function dispatchLive(opts = {}) {
  S.revealing = false; S.busy = false; S.phase = null; $("strip").hidden = true; scene.focusGear(false);
  $("card").hidden = true; $("err").hidden = true;
  const live = await game.live();
  $("end").hidden = true;
  let step = liveStep(live);
  if (opts.boot && step === "end") step = "start";   // a page load after a finished run starts fresh; only a transition shows the end card
  const R = live.run, B = live.briefing;
  if (R && R.mode && (step === "prep" || step === "rescue")) S.mode = R.mode;   // an ACTIVE run's own mode (opened on another browser: funding reserves for it)
  if (step === "run") { S.mode = B.mode; enterRun(B); return; }
  if (step === "start") { screen("start"); const h = refreshStart({ statsLater: !!opts.held }); if (opts.held) await h; return; }   // a Start action (held) waits for this health check; other callers do not wait
  buildTags();
  S.B = { status: step === "prep" ? "active" : R.status, legal: [], turn: R.turn, runId: R.runId, lives: R.lives, alert: R.alert, mode: S.mode };
  screen("run"); hud(S.B); chips(); dock();
  if (step === "prep") await showPrepRetry("The guards are still preparing this turn.", undefined, { auto: opts.autoPrep && R.runId === opts.autoPrep ? R.runId : false });
  else if (step === "rescue") await showRescue(live.rescue || null, null);
  else { scene.setPeople({ you: rn(R.room) }); scene.setLegal([]); await showEnd(R, null); }
}
// a failed live read is never silent: the end dialog shows a read-only Retry until a live view loads
function showLiveRetry(retry) {
  $("end").hidden = false;
  $("again").hidden = false; $("again").textContent = "Read game state"; $("change").hidden = true; $("payBtn").hidden = true; $("declineBtn").hidden = true;
  $("endTitle").textContent = "Reading the game";
  $("bribeFacts").hidden = true;
  $("endMeta").textContent = "Could not read the live run. Nothing was sent.";
  $("endMemo").textContent = "";
  retryFn = retry;
  $("again").focus();
}
const dispatchOrRetry = (opts) => guarded(() => dispatchLive(opts), () => showLiveRetry(() => dispatchOrRetry({ ...opts, held: false, autoPrep: false })));   // a later retry click is not inside the hold and prepares only on its own click
const reloadLive = (opts = {}) => dispatchOrRetry(opts);

// Committed turn whose move is lost (seal_missing): the only way out is the user's explicit Forfeit (the client refuses until the window closed).
function showSealMissing(e) {
  S.busy = true; $("strip").hidden = true; scene.focusGear(false);
  $("errMsg").textContent = (e && e.message) || "This turn was sealed but the move was lost.";
  $("err").hidden = false;
  const btn = $("errBtn");
  btn.disabled = false;
  btn.textContent = "Forfeit run";
  btn.onclick = async () => {
    btn.disabled = true;
    try { await game.forfeit(e.runId, e.turn); $("err").hidden = true; await dispatchOrRetry(); }
    catch (x) {
      $("errMsg").textContent = x?.revert?.name === "ForfeitTooEarly"
        ? "The reveal window is still open. You can forfeit after it closes."
        : x?.message || "Could not forfeit yet.";
    }
    finally { btn.disabled = false; }
  };
}

async function afterTurn(res, { held = false } = {}) {   // held: called from a Start action (Resume / after wallet setup). Never auto-prepares: a recovered
  // or revealed turn already had its prep attempt (client auto-prep), a further one waits for the player's click (Codex 10f47153 M1)
  if (res.decodeError) return showDecodeFailed(res, { held });
  const E = res.event, Bn = isObj(res.briefing) ? res.briefing : null, R = res.run;
  if (!isObj(R) || !isObj(E)) { await reloadLive({ held }); return; }
  const Bp = S.B;
  const step = nextStep(R, Bn);
  if (R.mode) S.mode = R.mode;   // the run's own mode: funding reserves for it, the end card and Run again use it (Codex dc730a37 / 80f0917f L4)
  const keepResult = step === "render";
  const escaped = R.status === "escaped";
  const revealButton = $("skipReveal");
  revealButton.textContent = "Skip reveal · Space";
  const presentationStart = performance.now();
  S.revealing = true; $("skipReveal").hidden = false; skipped = false; skipP = new Promise((r) => (skipRes = r));
  $("strip").hidden = true; scene.focusGear(false);
  // markers ('unavailable' / 'not_applicable') are never a room: dest falls back to where the run really is; a marker position is not walked
  const destId = roomId(E.dest);   // unknown destination (marker): do NOT animate the prisoner; the card shows the marker
  const pos = (g) => { const r = E.pos && !markerView(E.pos) ? E.pos[g] ?? E.pos[String(g)] : undefined; return roomId(r) == null ? null : rn(r); };
  try {
    if (!skipped) {
      // Show where guards actually move. Their forecast about the player's move stays in the tooltip.
      for (let g = 0; g < 3; g++) {
        const landed = pos(g);
        if (landed) {
          const q = tagEls[g].querySelector(".q");
          const forecast = guessView(E, g, S.names);
          q.textContent = `→ ${landed}`;
          q.title = forecast && !forecast.title ? `Predicted your move ${forecast.text}` : "Guard destination";
          q.hidden = false;
        }
      }
      scene.setArrows([]);
      ambushMarker.hidden = true;
    }
    // The player and guards move together so crossing paths is visible.
    const walks = [0, 1, 2, 3].map((g) => { const r = pos(g); return r ? scene.walk(g, r, 600) : Promise.resolve(); });
    if (destId != null) walks.push(scene.walk("you", rn(destId), 600));
    await Promise.race([Promise.all(walks), skipP]);
    // 4 result card + 5 HUD numbers tick
    const lines = cardLines(E, R, S.names, roomId(E.from) ?? Bp?.room);
    logOutcome(R, E, lines[0].t);
    const lockdownSounded = outcomeSound(E, R);
    // 5 HUD numbers tick, right after the sound (same frame as the card, all synchronous): nothing can throw between the sting and its HUD update
    const tick = Bn || { ...Bp, turn: R.turn, lives: R.lives, alert: R.alert, status: R.status };
    hud(tick, lockdownSounded);
    const card = $("card");
    card.innerHTML = "";
    lines.forEach((l, i) => { const d = document.createElement("div"); d.textContent = l.t; if (l.title) d.title = l.title; if (i) d.style.marginTop = "4px"; card.append(d);
      if (!i) {
        const summary = document.createElement("small");
        const turn = Number.isInteger(E.turn) ? E.turn + 1 : R.turn;
        summary.textContent = `Turn ${turn} · ${lifeWord(R.lives ?? 0)} left`;
        card.append(summary);
      }
    });
    card.hidden = escaped;
    scene.setGates(rn(R.room), Bn?.opening ?? E.opening);
    if (!keepResult && step !== "rescue" && !escaped) {
      revealButton.textContent = "Continue";
      skipP = new Promise((resolve) => { skipRes = resolve; });
      revealButton.focus();
      await skipP;
    }
  } finally {
    if (!keepResult) $("card").hidden = true;
    revealButton.hidden = true;
    S.revealing = false;
    skipRes = null;
  }
  if (step === "render") {
    S.busy = false; S.phase = null;
    $("leaveRun").disabled = false;
    $("renewSession").disabled = false;   // lock(true) disabled it for the turn (pre-existing on main: Renew stayed disabled after a reveal)
    render(Bn);
    refreshSession();
    if (turnTiming) {
      recordTiming("turn:presentation", presentationStart);
      recordTiming("turn:click-to-playable", turnTiming.start);
    }
    $("strip").hidden = true; scene.focusGear(false);
  } else if (step === "prep") {
    S.B = { ...Bp, turn: R.turn, lives: R.lives, alert: R.alert, status: "active", legal: [] };
    hud(S.B); dock();
    showPrepRetry("The guards are still preparing the next turn.", res.prep?.code || res.prep?.reason);
  } else if (step === "reload") {
    await reloadLive({ held });
  } else {
    S.busy = false; S.phase = null; $("strip").hidden = true; scene.focusGear(false);
    scene.setPeople({ you: rn(R.room) });
    scene.setLegal([]);
    S.B = { ...(Bn || Bp), status: R.status, legal: [], ...(R.mode ? { mode: R.mode } : {}) };   // the run's own mode, not a stale board's (end card, Run again: Codex 78c830b3)
    chips(); dock();
    if (step === "rescue") await showRescue(res.rescue, E);
    else await showEnd(R, E);
  }
}

// Active run, briefing missing (start or reveal mined, next-turn thinks failed): Retry re-runs prep and re-reads the briefing. No move is replayed.
const PREP_LIMIT_MS = 90_000;
let lockedPrep = null;   // the handler of a prepare panel whose AUTOMATIC prepare timed out and still runs: that panel stays locked until it settles
let prepInFlight = null;
function showPrepRetry(msg, code, { auto = false } = {}) {   // auto: the run id to prepare now (bound: another run -> run_changed, nothing sent)
  S.busy = true; S.revealing = false; S.phase = null; S.sfxPhase = null; syncLoops();
  $("strip").hidden = true; scene.focusGear(false); setWaiting("");
  $("errMsg").textContent = msg;
  // why the prep did not finish (prep.code / reason) under Details: evidence for the next report
  $("errDetails").open = false; $("errDetails").hidden = !code; $("errCode").textContent = code ? `prep · ${code}` : "";
  $("err").hidden = false;
  const btn = $("errBtn");
  btn.textContent = "Prepare guards";
  btn.disabled = false;   // a fresh panel starts clickable (a late automatic prepare can leave the shared button disabled; Codex 7c5ec70e)
  // tag the run whose prepare stopped (a no_funds here may continue after Fund, bound to it); an untaggable error just falls back to Resume
  const tagPrep = (x) => (x && typeof x === "object" && Object.isExtensible(x) ? Object.assign(x, { prepRun: auto || (S.B?.runId ?? null) }) : x);
  const handler = async () => {
    btn.disabled = true;
    let waitPending = false;
    try {
      onPhase({ phase: "thinking", ready: [false, false, false] });
      setWaiting("Preparing next turn");
      // never spin forever (playtest 1 Dec: 965 s): after PREP_LIMIT_MS show an error with this same retry; the chain state is re-read on the next click
      // ONE prepare at a time: a click while one is still running (e.g. after the time limit) waits for that same one (Codex 19beee98)
      prepInFlight = prepInFlight || game.prepare(auto || undefined).finally(() => { prepInFlight = null; });
      const B = await Promise.race([prepInFlight, new Promise((_, no) => setTimeout(() => no(Object.assign(new Error("The guards did not answer in time. Click Prepare guards again, or reload the page."), { prepTimeout: true })), PREP_LIMIT_MS))]);
      $("err").hidden = true;
      // the prep is DONE: clear the "Guards thinking · Preparing next turn" strip and its timer before showing the turn (enterRun leaves them
      // on screen; seen 2 Dec after Move run -> Fund -> Resume -> Prepare guards: turn playable under a frozen overlay)
      lock(false);
      if (B.status === "active") enterRun(B); else await reloadLive();
    } catch (e) {
      if (e?.prepTimeout && auto && prepInFlight && btn.onclick !== handler) { /* the panel was replaced meanwhile: its owner decides */ }
      else if (e?.prepTimeout && auto && prepInFlight) {
        // an AUTOMATIC prepare (after Move / Fund) timed out: it cannot be aborted, so no spinner and no live button; a static message, the
        // panel stays locked until that same request settles, then its result is shown if this panel is still current (Codex 7dd70b36 M2)
        waitPending = true;
        const pending = prepInFlight;
        lockedPrep = handler;
        const current = () => btn.onclick === handler && !$("err").hidden;
        $("strip").hidden = true; scene.focusGear(false); setWaiting("");
        $("errMsg").textContent = "The guards did not answer in time. The request is still pending: wait here, or reload the page.";
        pending.then(async (B) => {
          if (!current()) return;
          $("err").hidden = true; lock(false);
          if (B.status === "active") enterRun(B); else await reloadLive();
        }, (x) => { if (current()) showError(tagPrep(x)); })
          .finally(() => { if (lockedPrep === handler) lockedPrep = null; if (current()) btn.disabled = false; });
      }
      else if (e?.prepTimeout) showPrepRetry(e.message);
      else showError(tagPrep(e));
    }
    finally { if (!waitPending && btn.onclick === handler) btn.disabled = false; }   // never re-enable a panel that replaced this one
  };
  btn.onclick = handler;
  btn.focus();
  // the player just moved or funded this run: prepare now (a short key stops at no_funds before anything is sent). Returned so the caller
  // awaits it: the Move / Fund action must not re-enable this button while the prepare runs
  if (auto) return btn.onclick();
}
function enterPrepRetry(mode) {
  buildTags();
  S.mode = mode;
  S.B = { status: "active", legal: [], turn: 0, lives: 3, alert: 0, mode };
  $("card").hidden = true; $("end").hidden = true;
  screen("run");
  hud(S.B); chips(); dock();
  showPrepRetry("The run started. The guards are still preparing the first turn.");
}

// ---------------------------------------------------------------- End
function endButtons(kind) {
  // "end": Run again / Change mode. "rescue": Pay bribe (wallet stub) / Decline.
  $("streakLine").hidden = true;
  const r = kind === "rescue";
  if (!r) $("bribeStreak").hidden = true;
  $("bribeFacts").hidden = !r;
  $("again").hidden = r; $("change").hidden = r; $("payBtn").hidden = !r; $("declineBtn").hidden = !r;
  if (!r) { rescueGen++; decidingRescue = false; retryFn = null; againRetry = null; $("again").textContent = "Run again"; $("change").hidden = false; }
}
async function showEnd(R, E) {
  endButtons("end");
  $("dismissEndBtn").hidden = true;   // only shown while a rescue payment is blocked by a lost wallet request
  const st = R.status || (E && E.status);
  if (st !== "escaped") sfx.on("over");
  S.beat = 0; sfx.setAmbience(false); syncLoops();
  const turns = R.turn;
  $("endTitle").textContent = st === "escaped" ? `Escaped in ${turns} turns` : st === "caught" ? `Caught on turn ${turns}` : st === "timeout" ? "Out of turns" : "Run ended";
  const lives = R.lives ?? 0;
  const mode = (S.B && S.B.mode) || S.mode;
  const exit = st === "escaped" ? S.names[R.room] : null;
  $("endMeta").textContent = [exit, MODES[mode] || mode, `${lifeWord(lives)} left`,
    ...(st === "escaped" ? [] : [`${turns} turns`]),
    ...(Number.isInteger(R.catches) ? [`${R.catches} catches`] : []),
  ].filter(Boolean).join(" · ");
  $("endMemo").textContent = "";
  if (E && Number.isInteger(R.runId) && Number.isInteger(E.turn) && E.turn + 1 === turns) {
    const key = `${storagePrefix()}:completed`;
    const saved = readRecord(key, []);
    const samples = Array.isArray(saved) ? saved.filter(sample => sample?.id !== R.runId) : [];
    samples.push({ id: R.runId, turns });
    writeRecord(key, samples.slice(-24));
  }
  S.mode = mode;
  $("end").hidden = false;
  $("again").focus();
  const generation = rescueGen;
  game.career().then(c => {
    if (generation !== rescueGen || $("end").hidden || !c.habit) return;
    $("endMemo").textContent = `Your most-used move was ${HABIT[c.habit] || c.habit}.`;
  }).catch(() => { /* memo is optional */ });
  game.streaks().then(async (s) => {
    const m = s?.lastMode || mode;   // the latest run's mode from the chain (the local mode is a guess after a reload)
    const b = await game.leaderboard(m);
    if (generation !== rescueGen || $("end").hidden) return;
    const t = endStreakLine(m, s && s[m], b, player);
    $("streakLine").textContent = t || "";
    $("streakLine").hidden = !t;
  }).catch(() => { /* the streak line is optional */ });
}

// ---------------------------------------------------------------- Rescue (3rd catch). Payment and decline require an explicit click.
// Scope polls and decisions to the displayed offer. Disable both actions while a decision is settling.
let rescueGen = 0, rescuePolling = false, decidingRescue = false, shownOffer = null, retryFn = null, againRetry = null;
let bribeInfo = null;   // {gen, s: streaks, b: board}; re-read with every offer refresh (the board can move while the panel is open)
async function refreshBribeInfo(gen) {
  try {
    const s = await game.streaks();
    const mode = s?.lastMode || (S.B && S.B.mode) || S.mode;   // streaks first: the board read follows the latest run's mode
    const b = await game.leaderboard(mode);
    if (gen !== rescueGen) return;
    bribeInfo = { gen, s, b };
    if (shownOffer) paintBribeStreak(shownOffer);
  } catch (e) { /* the streak line is optional */ }
}
function paintBribeStreak(o) {
  const mode = bribeInfo?.s?.lastMode || (S.B && S.B.mode) || S.mode;   // the chain's latest-run mode first: S.B is absent after a reload
  const st = bribeInfo && bribeInfo.gen === rescueGen && bribeInfo.s ? bribeInfo.s[mode] : null;
  const t = st ? bribeStreakLine(mode, st.cur, weiText(o.price), bribeInfo.b, player, st.best) : null;
  $("bribeStreak").textContent = t || "";
  $("bribeStreak").hidden = !t;
}
function paintRescue(o, E) {
  const live = o && o.offer && !o.expired;
  $("end").hidden = false;
  if (!live) {   // expired (or closed): the run is finalised by the next start; nothing to sign here
    endButtons("end");
    $("endTitle").textContent = "Offer expired";
    $("endMeta").textContent = "The rescue window closed. The run ends caught.";
    $("endMemo").textContent = "";
    $("again").focus();
    return;
  }
  shownOffer = o;
  endButtons("rescue");
  $("endTitle").textContent = "Bribe window open";
  $("endMeta").textContent = E ? cardLines(E, { lives: 0 }, S.names)[0].t : "";
  $("bribeNow").textContent = `${weiText(o.price)} OKB`;
  $("bribeTime").textContent = `About ${o.blocksLeft}s · ${o.blocksLeft} blocks`;
  $("bribeNext").textContent = `${weiText(BigInt(o.price) * 2n)} OKB`;
  paintBribeStreak(o);
  $("endMemo").textContent = adapter.canPayRescue
    ? "Pay the bribe to keep going, or decline and end the run."
    : "Payment needs a wallet. You can decline to end the run.";
  $("payBtn").disabled = decidingRescue || !adapter.canPayRescue;
  $("declineBtn").disabled = decidingRescue;
  $("payBtn").onclick = () => decideRescue("pay", o, E);
  $("declineBtn").onclick = () => decideRescue("decline", o, E);
}
async function decideRescue(action, offer, E) {
  if (decidingRescue || offer !== shownOffer || (action === "pay" && !adapter.canPayRescue)) return;
  const start = performance.now();
  decidingRescue = true;
  $("payBtn").disabled = true;
  $("declineBtn").disabled = true;
  const gen = rescueGen;
  $("rescueProgress").hidden = false;
  const rescueLabel = action === "pay" ? "Paying bribe and preparing next turn" : "Declining rescue";
  const tick = () => { $("rescuePhase").textContent = `${rescueLabel} · ${elapsed(start)}s`; };
  tick();
  const timer = setInterval(tick, 1000);
  try {
    if (action === "pay") {
      await adapter.payRescue(player, offer);
      sfx.on("coins");
      recordTiming("bribe:payment-and-prep", start);
      if (gen === rescueGen) {
        rescueGen++;
        decidingRescue = false;
        const readStart = performance.now();
        await dispatchOrRetry();
        recordTiming("bribe:board-refresh", readStart);
        if (S.B?.status === "active" && S.B.legal?.length && !S.busy) recordTiming("bribe:click-to-playable", start);
      }
    } else {
      const r = await game.declineRescue(offer.runId, offer);
      sfx.on("declined");
      if (gen === rescueGen) await showEnd(r.run, E);
    }
  } catch (e) {
    if (gen === rescueGen) {
      $("endMemo").textContent = e?.message || "Could not resolve the rescue offer. Try again.";
      offerDismiss(e);   // a lost wallet request must not block the payment until the offer expires
    }
  } finally {
    clearInterval(timer);
    $("rescueProgress").hidden = true;
    if (gen === rescueGen) {
      decidingRescue = false;
      $("payBtn").disabled = !adapter.canPayRescue;
      $("declineBtn").disabled = false;
    }
  }
}

async function pollRescue(gen, E) {
  if (rescuePolling || decidingRescue || gen !== rescueGen) return;
  rescuePolling = true;
  try {
    const n = await game.rescueOffer();
    if (gen !== rescueGen || decidingRescue) return;           // stale: the panel moved on, or a decline is settling
    if (shownOffer && n.runId !== shownOffer.runId) { rescueGen++; await dispatchOrRetry(); return; }   // another run is live: swap screens, never keep the old panel
    if (!n.offer) { rescueGen++; await dispatchOrRetry(); return; }
    paintRescue(n, E);
    refreshBribeInfo(gen);
  } catch (e) { /* keep the last numbers */ }
  finally { rescuePolling = false; }
}
async function showRescue(offer, E) {
  sfx.on("rescue");
  const gen = ++rescueGen;
  decidingRescue = false; shownOffer = null;
  refreshBribeInfo(gen);
  let o = offer;
  try { if (!o) o = await game.rescueOffer(); } catch (e) { o = null; }
  if (gen !== rescueGen) return;
  if (!o) {   // first read failed: a read Retry (no signing involved), and no poll yet
    $("end").hidden = false;
    $("again").hidden = false; $("change").hidden = true; $("payBtn").hidden = true; $("declineBtn").hidden = true;
    $("endTitle").textContent = "Bribe window open";
    $("bribeFacts").hidden = true;
    $("endMeta").textContent = "Could not read the rescue offer.";
    $("endMemo").textContent = "";
    $("again").textContent = "Retry";
    retryFn = () => showRescue(null, E);
    $("again").focus();
    return;
  }
  paintRescue(o, E);
  if (!shownOffer) return;       // expired on arrival
  // The deadline is in blocks. Refresh the full quote less often until the offer is nearly due.
  const refresh = async () => {
    if (gen !== rescueGen || !shownOffer || shownOffer.expired) return;
    await pollRescue(gen, E);
    if (gen === rescueGen && shownOffer && !shownOffer.expired) scheduleRefresh();
  };
  const scheduleRefresh = () => setTimeout(refresh, shownOffer.blocksLeft <= 10 ? 2500 : 10000);
  scheduleRefresh();
  $("declineBtn").focus();
}

// ---------------------------------------------------------------- boot
// autoPrep: the run id the player just moved or funded (else false): if THAT run waits for guard prep, it is prepared without another click (task 2)
async function recoverOnBoot({ held = false, autoPrep = false } = {}) {
  $("end").hidden = true;
  if (S.B) S.B = { ...S.B, legal: [] };   // the board on screen may be stale while this re-reads the run: play() refuses its moves; a fresh render brings its own (Codex 95c2693c / 17962120)
  try {
    await loadMap();
    buildTags();
    const rec = await game.recover();           // page reloaded mid-turn: resume with the stored salt
    if (rec) {
      const B0 = isObj(rec.briefing) ? rec.briefing : null;
      S.mode = (B0 && B0.mode) || S.mode;
      const rr = isObj(rec.run) ? rec.run : {};
      S.B = { ...(B0 || {}), legal: [], status: "active", room: rr.room, pos: [], arrows: [], turn: rr.turn, runId: B0?.runId ?? rr.runId };   // runId: a Fund panel binds to it (Codex 80f0917f L4)
      screen("run");
      await afterTurn(rec, { held });
      return;
    }
    await dispatchOrRetry({ boot: true, held, autoPrep });      // live run: play / prep retry / rescue panel / end card / Start
  } catch (e) {
    if (e && e.code === "seal_missing") {
      screen("run");
      // the run is bound to a key on ANOTHER browser that holds the seal: reveal there while the window is open (s35 §3.5), forfeit only after it
      const info = adapter.moveRun && adapter.sessionInfo ? await adapter.sessionInfo().catch(() => null) : null;
      if (info && !info.matches && info.moveBlocked === "seal_elsewhere" && info.head <= info.revealBy) showMoveBlocked(info);
      else showSealMissing(e);
    }
    else if (e && typeof e.retry === "function") { screen("run"); showError(e); }
    else showLiveRetry(recoverOnBoot);
  }
}
(async function boot() {
  if (await refreshStart() && walletOk) await recoverOnBoot();
})();
