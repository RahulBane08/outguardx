// app.js - Start -> Run -> End on one page. Data comes only from chain.js (createGame).
import { createGame } from "./chain.js";
import { fakeAdapter } from "./adapters/fake.js";
import { createScene } from "./scene.js";

const $ = (id) => document.getElementById(id);
const RM = matchMedia("(prefers-reduced-motion: reduce)").matches;
const GN = ["G1", "G2", "G3", "G1b"];
const VERB = { A: "Advance", S: "Side", R: "Retreat", H: "Hold" };
const HABIT = { A: "ADVANCE", S: "SIDESTEP", R: "RETREAT", H: "HOLD" };
const SERVER_CMD = "cd sim && uv run --no-project --with pycryptodome python ui_fake_server.py";
const MODES = { easy: "Easy", medium: "Medium", hard: "Hard" };

// ---------------------------------------------------------------- storage / player
const mem = new Map();
const memStore = { getItem: (k) => (mem.has(k) ? mem.get(k) : null), setItem: (k, v) => void mem.set(k, String(v)), removeItem: (k) => void mem.delete(k) };
let storage = memStore;
try { localStorage.setItem("ogx:probe", "1"); localStorage.removeItem("ogx:probe"); storage = localStorage; } catch (e) { /* in-memory */ }
let player = storage.getItem("ogx:player");
if (!/^0x[0-9a-f]{40}$/.test(player || "")) {
  const b = crypto.getRandomValues(new Uint8Array(20));
  player = "0x" + Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
  storage.setItem("ogx:player", player);
}

// ---------------------------------------------------------------- state
const S = { B: null, mode: "medium", busy: false, revealing: false, phase: null, ready: [false, false, false], map: null, names: [], lastErr: null };
const scene = createScene($("stage"));
const server = new URLSearchParams(location.search).get("server") || undefined;
const game = createGame({ adapter: fakeAdapter(server), storage, player, onPhase });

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

// ---------------------------------------------------------------- screens
function screen(name) {
  document.body.dataset.screen = name;
  scene.setBackdrop(name === "start");
  if (name === "start") { $("end").hidden = true; $("card").hidden = true; scene.setArrows([]); scene.setLegal([]); }
}

// ---------------------------------------------------------------- Start
document.querySelectorAll(".mc").forEach((b) => (b.onclick = () => {
  document.querySelectorAll(".mc").forEach((x) => { x.classList.remove("sel"); x.setAttribute("aria-pressed", x === b); });
  b.classList.add("sel");
  S.mode = b.dataset.m.toLowerCase();
  $("ml").textContent = b.dataset.m;
}));
const short = (a) => a.slice(0, 6) + "…" + a.slice(-2);
$("stWallet").textContent = short(player);

async function refreshStart() {
  let h;
  try { h = await game.health(); } catch (e) {
    $("health").classList.add("bad");
    $("healthT").textContent = "Guards offline";
    $("startBtn").disabled = true;
    const o = $("offline");
    o.hidden = false;
    o.innerHTML = 'Game server offline. Run: <code></code>';
    o.querySelector("code").textContent = SERVER_CMD;
    return false;
  }
  if (!h || !h.ok) {
    $("health").classList.add("bad");
    $("healthT").textContent = "Guards not ready";
    $("startBtn").disabled = true;
    $("offline").hidden = false;
    $("offline").textContent = `The guards are not ready yet (code ${h ? h.reason : "?"}). Try again in a moment.`;
    return false;
  }
  $("health").classList.remove("bad");
  $("healthT").textContent = "Guards online";
  $("offline").hidden = true;
  $("startBtn").disabled = false;
  try {
    const c = await game.career();
    $("stRuns").textContent = c.runs;
    $("stEsc").textContent = c.escapes;
    $("stBest").innerHTML = c.best == null ? "-" : `${c.best}<small> turns</small>`;
    $("memo").hidden = !c.habit;
    if (c.habit) $("memoMove").textContent = HABIT[c.habit] || c.habit;
  } catch (e) { /* stats are optional */ }
  return true;
}
async function loadMap() {
  if (S.map) return;
  S.map = await game.map();
  S.names = S.map.rooms;
}

async function begin(mode) {
  const btn = $("startBtn");
  btn.disabled = true;
  try {
    await loadMap();
    const B = await game.startRun(mode);
    enterRun(B);
  } catch (e) {
    if (document.body.dataset.screen === "run") { showError(e); return; }
    btn.disabled = false;
    const o = $("offline");
    o.hidden = false;
    o.textContent = (e && e.message) || "Could not start the run. Try again.";
  }
}
$("startBtn").onclick = () => begin(S.mode);
$("again").onclick = () => { $("end").hidden = true; begin(S.mode); };
$("change").onclick = () => { screen("start"); refreshStart(); };

// ---------------------------------------------------------------- Run: HUD + board
const rn = (id) => S.names[id] ?? "?";
const arrowOf = (a) => (Array.isArray(a) ? { g: a[0], room: a[1], num: a[2], den: a[3] } : a);
const arrowsOf = (B) => (B.arrows || []).map(arrowOf);
const pct = (a) => Math.round((a.num / a.den) * 100);

// 3D tags: built once, per slot
const tagEls = {}, bubEls = {};
function buildTags() {
  if (tagEls.you) return;
  const mkTag = (k, html, col) => {
    const d = document.createElement("div"); d.className = "ptag"; d.style.borderColor = col; d.innerHTML = html;
    scene.track(d, () => scene.head(k)); return d;
  };
  tagEls.you = mkTag("you", "YOU", "#ff9f1c");
  const cols = ["#ff6b6b", "#b18cff", "#3fb6ff", "#e86bd6"];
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

let oddsEls = [];
function drawArrows(B) {
  oddsEls.forEach((e) => scene.untrack(e)); oddsEls = [];
  const arrows = arrowsOf(B).filter((a) => guardLive(B, a.g));
  scene.setArrows(arrows.map((a) => ({ key: a.g, to: rn(a.room) })));
  for (const a of arrows) {
    if (!scene.arrowMid(a.g)) continue;
    const d = document.createElement("div"); d.className = "odds"; d.textContent = `${pct(a)}% sure`;
    scene.track(d, () => scene.arrowMid(a.g)); oddsEls.push(d);
  }
}

function hearts(B) {
  const max = B.livesMax ?? 3, n = B.lives ?? max;
  const el = $("hLives");
  el.setAttribute("aria-label", `${n} of ${max} lives left`);
  el.innerHTML = "";
  for (let i = 0; i < max; i++) { const s = document.createElement("span"); s.textContent = "♥"; if (i >= n) s.className = "off"; el.append(s); }
}
function hud(B) {
  $("hTurn").textContent = `${B.status === "active" ? Math.min(B.turn + 1, B.turns ?? 24) : B.turn} / ${B.turns ?? 24}`;
  hearts(B);
  const al = $("hAlert"); al.textContent = `${B.alert ?? 0} / 3`;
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
    } else if (a) { d.classList.add("shown"); t.innerHTML = `<b></b>`; t.firstChild.textContent = `→ ${rn(a.room)}, ${pct(a)}% sure`; }
    else t.textContent = "Hidden";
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
  const n = S.ready.filter(Boolean).length;
  const seal = $("sSeal"), gu = $("sGuards"), rv = $("sRev");
  gu.textContent = `Guards ${n}/3`;
  const cls = (el, done, on) => { el.className = done ? "done" : on ? "on" : ""; };
  cls(seal, p !== "committing", p === "committing");
  cls(gu, p === "revealing" || p === "resolved", p === "thinking");
  cls(rv, p === "resolved", p === "revealing");
  seal.textContent = (p !== "committing" ? "✓ " : "") + "Sealing move";
}

function onPhase(e) {
  S.phase = e.phase;
  if (e.phase === "committing") S.ready = [false, false, false];
  if (e.ready) S.ready = e.ready.slice();
  strip(); chips();
}

function dock() {
  const B = S.B, box = $("mBtns");
  box.innerHTML = "";
  $("moves").hidden = !B || B.status !== "active";
  if (!B || B.status !== "active") { $("mFrom").textContent = ""; return; }
  $("mFrom").textContent = `Your move from ${B.roomName || rn(B.room)}`;
  for (const m of B.legal || []) {
    const b = document.createElement("button");
    b.dataset.move = m.move;
    const k = document.createElement("kbd"); k.textContent = m.move;
    const same = m.dest === B.room;
    b.append(k, document.createTextNode(same ? VERB[m.move] : `${VERB[m.move]} → ${m.destName || rn(m.dest)}`));
    b.disabled = S.busy;
    if (!S.busy && m === B.legal[0]) b.classList.add("pri");
    b.onclick = () => play(m.move);
    box.append(b);
  }
}
function lock(on) {
  S.busy = on;
  document.querySelectorAll("#mBtns button").forEach((b) => (b.disabled = on));
  if (!on) { S.phase = null; $("strip").hidden = true; }
  chips();
}

function render(B) {
  S.B = B;
  hud(B);
  scene.setPeople(posMap(B));
  scene.setLegal((B.legal || []).map((m) => m.destName || rn(m.dest)));
  const q = (g) => tagEls[g].querySelector(".q");
  for (let g = 0; g < 4; g++) {
    const shown = arrowsOf(B).some((a) => a.g === g);
    q(g).hidden = shown; q(g).textContent = "?";
    tagEls[g].hidden = !guardLive(B, g);
  }
  drawArrows(B);
  chips(); dock();
}

function enterRun(B) {
  buildTags();
  $("err").hidden = true; $("card").hidden = true; $("end").hidden = true;
  S.busy = false; S.phase = null;
  screen("run");
  render(B);
}

// ---------------------------------------------------------------- input
async function play(move) {
  if (S.busy || S.revealing || !S.B || S.B.status !== "active") return;
  if (!(S.B.legal || []).some((m) => m.move === move)) return;
  $("err").hidden = true;
  lock(true);
  await settle(() => game.play(move));
}
async function settle(fn) {
  let res;
  try { res = await fn(); } catch (e) { showError(e); return; }
  await afterTurn(res);
}
function showError(e) {
  S.lastErr = e;
  $("errMsg").textContent = (e && e.message) || "Something went wrong. Try again.";
  $("err").hidden = false;
  $("strip").hidden = true;
  const btn = $("errBtn");
  btn.onclick = () => {
    $("err").hidden = true;
    if (e && typeof e.retry === "function") { S.busy = true; settle(() => e.retry()); }
    else lock(false);
  };
  btn.focus();
}
addEventListener("keydown", (e) => {
  if (e.metaKey || e.ctrlKey || e.altKey) return;
  if (S.revealing && (e.key === " " || e.key === "Enter")) { e.preventDefault(); skip(); return; }
  if (document.body.dataset.screen !== "run" || e.repeat || !$("end").hidden) return;
  const k = e.key.length === 1 ? e.key.toUpperCase() : "";
  if ("ASRH".includes(k) && k) play(k);
});

// ---------------------------------------------------------------- reveal (<= 2.5 s, skippable)
let skipped = false, skipRes = null, skipP = null;
function skip() { skipped = true; if (skipRes) skipRes(); }
const wait = (ms) => (skipped || RM ? Promise.resolve() : Promise.race([new Promise((r) => setTimeout(r, ms)), skipP]));
const idxs = (x) => (x == null ? [] : Array.isArray(x) ? (x.every((v) => typeof v === "boolean") ? x.map((v, i) => (v ? i : -1)).filter((i) => i >= 0) : x) : [x]);
const gname = (i) => GN[i] ?? `G${+i + 1}`;
const lifeWord = (n) => `${n} ${n === 1 ? "life" : "lives"}`;

function cardLines(E, R) {
  const L = [];
  const c = idxs(E.catchers);
  if (E.caught || c.length) {
    const left = R.lives ?? 0;
    L.push(`Caught by ${c.length ? c.map(gname).join(" and ") : "a guard"}. ` + (left > 0 ? `Back to the Cell, ${lifeWord(left)} left` : "No lives left"));
  }
  idxs(E.stunned).forEach((i) => L.push(`${gname(i)} stunned`));
  if (E.lockdown_started) L.push("Lockdown: G1b joins");
  if (R.status === "escaped") L.push("You reached the gate");
  if (!L.length) L.push("Clean move");
  return L;
}

async function afterTurn(res) {
  const { event: E, briefing: Bn, run: R } = res;
  const Bp = S.B;
  S.revealing = true; skipped = false; skipP = new Promise((r) => (skipRes = r));
  $("strip").hidden = true;
  const dest = rn(E.dest);
  const pos = (g) => { const r = E.pos ? E.pos[g] ?? E.pos[String(g)] : undefined; return r == null ? null : rn(r); };
  try {
    // 1 you walk to the chosen room
    await Promise.race([scene.walk("you", dest, 450), skipP]);
    if (!skipped) {
      // 2 hidden "?" flip to the room each guard picked
      const shown = new Set(arrowsOf(Bp).map((a) => a.g));
      for (let g = 0; g < 3; g++) {
        const top = E.top_final ? E.top_final[g] : null;
        if (!shown.has(g) && top != null) { const q = tagEls[g].querySelector(".q"); q.textContent = `→ ${rn(top)}`; q.hidden = false; }
      }
      scene.setArrows([]); oddsEls.forEach((x) => scene.untrack(x)); oddsEls = [];
      await wait(450);
    }
    // 3 guards walk together
    if (!skipped) await Promise.race([Promise.all([0, 1, 2, 3].map((g) => { const r = pos(g); return r ? scene.walk(g, r, 600) : Promise.resolve(); })), skipP]);
    // 4 result card + 5 HUD numbers tick
    const lines = cardLines(E, R);
    const card = $("card");
    card.innerHTML = "";
    lines.forEach((t, i) => { const d = document.createElement("div"); d.textContent = t; if (i) d.style.marginTop = "4px"; card.append(d); });
    const sm = document.createElement("small"); sm.textContent = "Click or press Space to continue"; card.append(sm);
    card.hidden = false;
    card.onclick = skip;
    const tick = Bn || { ...Bp, turn: R.turn, lives: R.lives, alert: R.alert, status: R.status };
    hud(tick);
    // hold the card: ~1 s (1.5 s under reduced motion, where the walk itself was instant); click/Space ends it
    if (!skipped) await Promise.race([new Promise((r) => setTimeout(r, RM ? 1500 : 1000)), skipP]);
  } finally {
    // 6 next briefing loads, moves unlock
    $("card").hidden = true;
    S.revealing = false;
  }
  if (Bn && Bn.status === "active") {
    S.busy = false; S.phase = null;
    render(Bn);
    $("strip").hidden = true;
  } else {
    S.busy = false; S.phase = null; $("strip").hidden = true;
    scene.setPeople({ you: rn(R.room) });
    scene.setLegal([]);
    S.B = { ...(Bn || Bp), status: R.status, legal: [] };
    chips(); dock();
    await showEnd(R, E);
  }
}

// ---------------------------------------------------------------- End
async function showEnd(R, E) {
  const st = R.status || E.status;
  const turns = R.turn;
  $("endTitle").textContent = st === "escaped" ? `Escaped in ${turns} turns` : st === "caught" ? `Caught on turn ${turns}` : "Out of time";
  const lives = R.lives ?? 0;
  $("endMeta").textContent = `${MODES[S.B.mode] || S.B.mode} · ${lifeWord(lives)} left · ${turns} turns`;
  $("endMemo").textContent = "";
  try {
    const c = await game.career();
    if (c.habit) $("endMemo").textContent = `The guards now expect you to ${HABIT[c.habit] || c.habit}.`;
  } catch (e) { /* memo is optional */ }
  S.mode = S.B.mode || S.mode;
  $("end").hidden = false;
  $("again").focus();
}

// ---------------------------------------------------------------- boot
(async function boot() {
  const up = await refreshStart();
  if (!up) return;
  try {
    await loadMap();
    buildTags();
    const rec = await game.recover();           // page reloaded mid-turn: resume with the stored salt
    if (rec) {
      const B0 = rec.briefing || null;
      S.mode = (B0 && B0.mode) || S.mode;
      S.B = { ...(B0 || {}), legal: [], status: "active", room: rec.run.room, pos: [], arrows: [], turn: rec.run.turn };
      screen("run");
      await afterTurn(rec);
      return;
    }
    const B = await game.briefing();            // resume a live run
    if (B && B.status === "active") { S.mode = B.mode; enterRun(B); }
  } catch (e) {
    if (e && typeof e.retry === "function") { screen("run"); showError(e); }
  }
})();
