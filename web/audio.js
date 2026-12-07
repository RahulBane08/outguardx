// audio.js - every sound in Outguard X, synthesized live with Web Audio. No audio files: nothing to download, nothing extra to store on chain.
// createSfx(storage) -> { unlock, toggle, muted, on(name, arg) ... }. Every call is safe before unlock, when muted, or where Web Audio is missing.
const KEY = "ogx:sfx";
const NOTE = (n) => 440 * 2 ** ((n - 69) / 12);          // MIDI note -> Hz
const GUARD_NOTE = [64, 69, 76];                         // G1 E4, G2 A4, G3 E5: the three guards each have a voice

export function createSfx(storage) {
  let ctx = null, out = null, nz = null, muted = false, amb = null, beat = null, thinkTimer = null, lastAlert = 0, alertRun;
  // Loops are DESIRED state, not fire-and-forget: `want` says what should be sounding and the timers/oscillators are derived from it by
  // applyLoops(). Muting, unmuting, unlocking and the page asking for a loop all change `want` and re-apply, so a loop never stacks timers,
  // never outlives its screen, and comes back after unmute if (and only if) the game still wants it.
  const want = { think: false, beat: 0, amb: -1 };   // beat: bpm or 0; amb: alert level or -1 (off)
  try { muted = storage?.getItem(KEY) === "off"; } catch (e) { /* default on */ }
  const listeners = new Set();

  function ensure() {
    if (ctx) return ctx;
    const AC = globalThis.AudioContext || globalThis.webkitAudioContext;
    if (!AC) return null;
    try {
      ctx = new AC();
      const comp = ctx.createDynamicsCompressor();
      comp.threshold.value = -14; comp.ratio.value = 6; comp.attack.value = 0.003; comp.release.value = 0.2;
      out = ctx.createGain(); out.gain.value = muted ? 0 : 0.9;
      ctx.onstatechange = () => applyLoops();
      out.connect(comp); comp.connect(ctx.destination);
      const len = ctx.sampleRate * 2, buf = ctx.createBuffer(1, len, ctx.sampleRate), d = buf.getChannelData(0);
      for (let i = 0; i < len; i++) d[i] = Math.random() * 2 - 1;
      nz = buf;
    } catch (e) { ctx = null; }
    return ctx;
  }
  const live = () => !muted && ensure() && ctx.state === "running";

  // one oscillator voice: pitch glide f -> f2, attack/decay envelope, optional filter and detune stack
  function tone({ f = 440, f2 = f, dur = 0.2, type = "sine", g = 0.2, at = 0, atk = 0.005, lp = 0, det = 0, to = out }) {
    const t = ctx.currentTime + at, o = ctx.createOscillator(), v = ctx.createGain();
    o.type = type; o.frequency.setValueAtTime(f, t);
    if (f2 !== f) o.frequency.exponentialRampToValueAtTime(Math.max(1, f2), t + dur);
    if (det) o.detune.value = det;
    v.gain.setValueAtTime(0.0001, t); v.gain.linearRampToValueAtTime(g, t + atk); v.gain.exponentialRampToValueAtTime(0.0001, t + dur);
    let node = o;
    if (lp) { const b = ctx.createBiquadFilter(); b.type = "lowpass"; b.frequency.value = lp; o.connect(b); node = b; }
    node.connect(v); v.connect(to); o.start(t); o.stop(t + dur + 0.05);
  }
  // filtered noise burst with a sweepable filter
  function noise({ dur = 0.2, g = 0.2, at = 0, kind = "lowpass", f = 1000, f2 = f, q = 1, atk = 0.005, to = out }) {
    const t = ctx.currentTime + at, s = ctx.createBufferSource(), b = ctx.createBiquadFilter(), v = ctx.createGain();
    s.buffer = nz; s.loop = true; b.type = kind; b.Q.value = q;
    b.frequency.setValueAtTime(f, t);
    if (f2 !== f) b.frequency.exponentialRampToValueAtTime(Math.max(20, f2), t + dur);
    v.gain.setValueAtTime(0.0001, t); v.gain.linearRampToValueAtTime(g, t + atk); v.gain.exponentialRampToValueAtTime(0.0001, t + dur);
    s.connect(b); b.connect(v); v.connect(to); s.start(t, Math.random()); s.stop(t + dur + 0.05);
  }
  const step = (at = 0, g = 0.28) => { noise({ dur: 0.09, g, at, f: 900 + Math.random() * 300, f2: 180, q: 2 }); tone({ f: 110, f2: 45, dur: 0.1, g: g * 0.9, at, type: "triangle" }); };
  const clang = (at = 0, f = 520, g = 0.16) => { for (const r of [1, 2.76, 5.4, 8.93]) tone({ f: f * r, dur: 0.9 / r ** 0.35, g: g / r ** 0.6, at, type: "square", lp: 5200 }); noise({ dur: 0.05, g: 0.2, at, kind: "highpass", f: 3000 }); };
  const boom = (at = 0, g = 0.7, f = 90) => { tone({ f, f2: 26, dur: 0.9, g, at, atk: 0.002 }); noise({ dur: 0.45, g: g * 0.5, at, f: 900, f2: 60 }); };
  const siren = (at = 0, dur = 1.2, lo = 520, hi = 980, g = 0.12) => {
    const t = ctx.currentTime + at, o = ctx.createOscillator(), v = ctx.createGain(), b = ctx.createBiquadFilter();
    o.type = "sawtooth"; b.type = "lowpass"; b.frequency.value = 2400;
    for (let i = 0; i * 0.3 < dur; i++) { o.frequency.setValueAtTime(lo, t + i * 0.3); o.frequency.exponentialRampToValueAtTime(hi, t + i * 0.3 + 0.15); o.frequency.exponentialRampToValueAtTime(lo, t + i * 0.3 + 0.3); }
    v.gain.setValueAtTime(0.0001, t); v.gain.linearRampToValueAtTime(g, t + 0.03); v.gain.setValueAtTime(g, t + dur - 0.1); v.gain.exponentialRampToValueAtTime(0.0001, t + dur);
    o.connect(b); b.connect(v); v.connect(out); o.start(t); o.stop(t + dur + 0.05);
  };
  const riser = (dur = 0.8, from = 200, to2 = 2400, g = 0.12) => { noise({ dur, g, kind: "bandpass", f: from, f2: to2, q: 4, atk: dur * 0.8 }); tone({ f: from / 2, f2: to2 / 3, dur, g: g * 0.8, type: "sawtooth", lp: 1800, atk: dur * 0.9 }); };
  const arp = (notes, gap, o = {}) => notes.forEach((n, i) => tone({ f: NOTE(n), dur: o.dur ?? 0.5, g: o.g ?? 0.15, at: (o.at ?? 0) + i * gap, type: o.type ?? "triangle", lp: 4200, atk: 0.008 }));

  // looping prison hum: low drone + slow tremolo; alert level opens the filter and adds a second detuned voice
  function applyAmb() {
    if (want.amb < 0 || !live()) {
      if (amb) { const o = amb, t = ctx.currentTime; amb = null; o.v.gain.cancelScheduledValues(t); o.v.gain.setTargetAtTime(0.0001, t, 0.4); setTimeout(() => o.stop(), 2000); }
      return;
    }
    if (!amb) {
      const v = ctx.createGain(), b = ctx.createBiquadFilter(), lfo = ctx.createOscillator(), lg = ctx.createGain();
      v.gain.value = 0.0001; b.type = "lowpass"; b.frequency.value = 220; b.Q.value = 3;
      const o1 = ctx.createOscillator(), o2 = ctx.createOscillator();
      o1.type = "sawtooth"; o1.frequency.value = 55; o2.type = "sawtooth"; o2.frequency.value = 55.7;
      lfo.frequency.value = 0.18; lg.gain.value = 70; lfo.connect(lg); lg.connect(b.frequency);
      o1.connect(b); o2.connect(b); b.connect(v); v.connect(out);
      [o1, o2, lfo].forEach((o) => o.start());
      amb = { v, b, o1, o2, stop() { [o1, o2, lfo].forEach((o) => { try { o.stop(); } catch (e) { /* stopped */ } }); } };
    }
    const alert = want.amb, t = ctx.currentTime;
    amb.v.gain.setTargetAtTime(0.045 + alert * 0.02, t, 0.8);
    amb.b.frequency.setTargetAtTime(200 + alert * 260, t, 0.8);
    amb.o2.frequency.setTargetAtTime(55 + 0.7 + alert * 3.1, t, 0.8);   // beating grows with the alert
    amb.o1.frequency.setTargetAtTime(55 * (1 + alert * 0.06), t, 1.5);
  }
  // guard-thinking blips: about 5 a second with random rests, quieter (was a fixed 10 a second: tiring on a slow guard turn)
  const THINK_MS = 190;
  function thinkBlip() {
    if (!live() || Math.random() < 0.3) return;
    const n = 72 + [0, 3, 5, 7, 10, 12, 15][(Math.random() * 7) | 0];
    tone({ f: NOTE(n), dur: 0.05, g: 0.03, type: "square", lp: 3000 });
    if (Math.random() < 0.35) tone({ f: NOTE(n + 12), dur: 0.03, g: 0.02, at: 0.05, type: "sine" });
  }
  function thump() { if (!live()) return; tone({ f: 62, f2: 40, dur: 0.16, g: 0.24 }); tone({ f: 58, f2: 38, dur: 0.14, g: 0.16, at: 0.17 }); }
  // make the timers match `want`; idempotent, call it as often as you like
  function applyLoops() {
    const ok = !!ctx && live();
    if (want.think && ok) { if (!thinkTimer) { thinkBlip(); thinkTimer = setInterval(thinkBlip, THINK_MS); } }
    else if (thinkTimer) { clearInterval(thinkTimer); thinkTimer = null; }
    if (want.beat > 0 && ok) { if (!beat || beat.bpm !== want.beat) { if (beat) clearInterval(beat.id); thump(); beat = { bpm: want.beat, id: setInterval(thump, 60000 / want.beat) }; } }
    else if (beat) { clearInterval(beat.id); beat = null; }
    applyAmb();
  }

  const SOUNDS = {
    // ---- interface
    hover: () => tone({ f: 1500, f2: 1900, dur: 0.04, g: 0.03, type: "sine" }),
    click: () => { tone({ f: 900, f2: 380, dur: 0.07, g: 0.12, type: "square", lp: 2600 }); noise({ dur: 0.03, g: 0.08, kind: "highpass", f: 4000 }); },
    back: () => tone({ f: 600, f2: 240, dur: 0.12, g: 0.12, type: "square", lp: 1800 }),
    theme: () => arp([72, 79, 84], 0.05, { g: 0.08, dur: 0.25, type: "sine" }),
    unmute: () => arp([67, 72, 76, 79], 0.06, { g: 0.12, dur: 0.3 }),
    // ---- run start: cell door, bolt, siren sting
    start: () => { clang(0, 330, 0.2); boom(0.02, 0.5, 70); step(0.45); step(0.7); clang(0.95, 440, 0.12); riser(0.9, 150, 1800, 0.1); tone({ f: NOTE(45), f2: NOTE(33), dur: 1.2, g: 0.2, at: 0.1, type: "sawtooth", lp: 600 }); },
    // ---- your move: each letter has its own footwork
    A: () => { step(0); step(0.14, 0.34); tone({ f: 300, f2: 700, dur: 0.18, g: 0.06, at: 0.02, type: "triangle" }); },
    S: () => { noise({ dur: 0.22, g: 0.16, kind: "bandpass", f: 500, f2: 1900, q: 3 }); step(0.05, 0.2); step(0.17, 0.2); },
    R: () => { step(0, 0.2); step(0.12, 0.2); noise({ dur: 0.25, g: 0.1, kind: "bandpass", f: 1800, f2: 300, q: 2, at: 0.05 }); tone({ f: 600, f2: 200, dur: 0.22, g: 0.05, type: "triangle" }); },
    H: () => { tone({ f: 70, f2: 50, dur: 0.3, g: 0.35 }); tone({ f: 200, f2: 100, dur: 0.12, g: 0.08, type: "triangle", at: 0.02 }); },
    // ---- turn pipeline
    seal: () => { clang(0, 700, 0.1); tone({ f: 180, f2: 90, dur: 0.12, g: 0.3, type: "square", lp: 700, at: 0.03 }); tone({ f: 1400, f2: 2100, dur: 0.08, g: 0.07, at: 0.12 }); },
    ready: (g = 0) => { tone({ f: NOTE(GUARD_NOTE[g] ?? 69), dur: 0.55, g: 0.17, type: "triangle", lp: 3800 }); tone({ f: NOTE((GUARD_NOTE[g] ?? 69) + 7), dur: 0.35, g: 0.06, at: 0.04, type: "sine" }); },
    reveal: () => { riser(0.7, 180, 3200, 0.14); for (let i = 0; i < 6; i++) tone({ f: 120 + i * 18, f2: 70, dur: 0.07, g: 0.1 + i * 0.015, at: i * 0.1, type: "triangle" }); },
    // ---- outcomes
    clean: () => { noise({ dur: 0.35, g: 0.1, kind: "bandpass", f: 300, f2: 2400, q: 1.5 }); arp([67, 74], 0.08, { g: 0.08, dur: 0.3, type: "sine" }); },
    caught: (left = 2) => {
      boom(0, 0.8, 80); siren(0.02, 1.3, 460, 1050, 0.13); clang(0.05, 260, 0.2);
      noise({ dur: 0.5, g: 0.18, kind: "highpass", f: 2000, f2: 6000, at: 0.02 });
      tone({ f: NOTE(52), f2: NOTE(36), dur: 1.1, g: 0.22, at: 0.1, type: "sawtooth", lp: 900 });
      if (left === 1) { for (let i = 0; i < 3; i++) tone({ f: 880, dur: 0.12, g: 0.1, at: 0.9 + i * 0.2, type: "square", lp: 2000 }); }
    },
    stun: () => { for (let i = 0; i < 7; i++) { noise({ dur: 0.04, g: 0.14, kind: "bandpass", f: 2500 + Math.random() * 3000, q: 8, at: i * 0.035 }); tone({ f: 200 + Math.random() * 1200, f2: 90, dur: 0.05, g: 0.06, at: i * 0.035, type: "sawtooth" }); } tone({ f: 60, f2: 40, dur: 0.4, g: 0.2, at: 0.05 }); },
    gate: () => { noise({ dur: 0.9, g: 0.16, f: 700, f2: 120, q: 4 }); tone({ f: 70, f2: 48, dur: 0.9, g: 0.25, type: "sawtooth", lp: 300 }); clang(0.8, 880, 0.14); arp([72, 76, 79, 84], 0.08, { at: 0.85, g: 0.1, dur: 0.5 }); },
    lockdown: () => { boom(0, 0.9, 60); for (let i = 0; i < 4; i++) { siren(i * 0.55, 0.5, 400, 1200, 0.12); tone({ f: 110, f2: 55, dur: 0.4, g: 0.25, at: i * 0.55, type: "square", lp: 500 }); } riser(1.8, 80, 900, 0.12); },
    alert: (level = 1) => { riser(0.6, 120 * level, 900 * level, 0.1); tone({ f: NOTE(40 + level * 2), dur: 0.7, g: 0.2, at: 0.5, type: "sawtooth", lp: 700 }); },
    escape: () => {
      boom(0, 0.6, 100); clang(0.05, 400, 0.16); noise({ dur: 1.2, g: 0.12, f: 400, f2: 5000, q: 1 });
      arp([60, 64, 67, 72, 76, 79, 84], 0.09, { at: 0.35, g: 0.17, dur: 0.9, type: "triangle" });
      arp([72, 76, 79, 84], 0.0, { at: 1.1, g: 0.14, dur: 1.8, type: "sawtooth" });
      for (let i = 0; i < 14; i++) noise({ dur: 0.08, g: 0.07, kind: "highpass", f: 3500 + Math.random() * 3000, at: 1.1 + Math.random() * 1.3 });   // crowd sparkle
    },
    over: () => { tone({ f: NOTE(48), f2: NOTE(31), dur: 2.2, g: 0.25, type: "sawtooth", lp: 700 }); arp([60, 58, 55, 51], 0.28, { g: 0.14, dur: 0.9, type: "sawtooth" }); clang(1.2, 200, 0.12); },
    rescue: () => { for (let i = 0; i < 5; i++) tone({ f: 80, f2: 50, dur: 0.18, g: 0.28, at: i * 0.55 }), tone({ f: 100, f2: 55, dur: 0.14, g: 0.2, at: i * 0.55 + 0.17 }); tone({ f: NOTE(43), dur: 2.6, g: 0.08, type: "sawtooth", lp: 500 }); },
    coins: () => { for (let i = 0; i < 9; i++) { const at = i * 0.055 + Math.random() * 0.02, f = 2200 + Math.random() * 1800; tone({ f, f2: f * 1.02, dur: 0.35, g: 0.09, at, type: "square", lp: 7000 }); tone({ f: f * 1.5, dur: 0.25, g: 0.04, at, type: "sine" }); } clang(0.5, 1000, 0.06); },
    declined: () => { tone({ f: 300, f2: 90, dur: 0.6, g: 0.18, type: "sawtooth", lp: 600 }); clang(0.1, 150, 0.1); },
    error: () => { tone({ f: 220, dur: 0.12, g: 0.12, type: "square", lp: 1500 }); tone({ f: 165, dur: 0.2, g: 0.12, at: 0.13, type: "square", lp: 1500 }); },
    tick: () => { tone({ f: 1800, dur: 0.03, g: 0.06, type: "square", lp: 3000 }); },   // low-turns clock
  };

  function on(name, arg) {
    try {
      if (!live()) return;
      SOUNDS[name]?.(arg);
    } catch (e) { /* sound never breaks the game */ }
  }
  const safeApply = () => { try { applyLoops(); } catch (e) { /* sound never breaks the game */ } };
  // loops: state setters. loop("think", bool), heartbeat(bpm | 0), setAmbience(bool, alert)
  function loop(name, v) { if (name === "think") want.think = !!v; safeApply(); }
  function heartbeat(bpm) { want.beat = bpm > 0 ? bpm : 0; safeApply(); }
  function setAmbience(v, alert = 0) { want.amb = v ? alert | 0 : -1; if (!v) { lastAlert = 0; alertRun = undefined; } safeApply(); }
  // alert level: a rise sounds a stinger and darkens the hum; level 3 is lockdown
  // run: the board's run id. The first board of a run (a resumed run included) only seeds the level: the sting is for a rise you just caused.
  // A board without a run id (the "still preparing" placeholder) neither stings nor changes what we remember.
  // quiet: this rise was already sounded by the reveal (lockdown_started plays its own timed lockdown sting).
  function setAlert(level, run, quiet = false) {
    level = level | 0;
    if (run !== undefined) {
      if (run !== alertRun) alertRun = run;
      else if (level > lastAlert && !quiet) on(level >= 3 ? "lockdown" : "alert", level);
      lastAlert = level;
    }
    if (want.amb >= 0) { want.amb = level; safeApply(); }
  }
  function unlock() {
    if (!ensure()) return;
    if (ctx.state !== "running") ctx.resume().then(() => { safeApply(); listeners.forEach((f) => f()); }).catch(() => {});
  }
  function setMuted(m) {
    muted = !!m;
    try { storage?.setItem(KEY, muted ? "off" : "on"); } catch (e) { /* not persisted */ }
    if (ensure()) {
      const t = ctx.currentTime;
      out.gain.cancelScheduledValues(t); out.gain.setTargetAtTime(muted ? 0 : 0.9, t, 0.05);
    }
    safeApply();   // muted: every loop stops (want is kept); unmuted: every loop the game still wants resumes, once
    if (!muted) { unlock(); setTimeout(() => on("unmute"), 60); }
    return muted;
  }
  return {
    on, unlock, setAlert, loop, heartbeat, setAmbience,
    get muted() { return muted; },
    // test/diagnostics only: what is wanted and what is actually running
    get state() { return { want: { ...want }, thinkTimer: !!thinkTimer, beatBpm: beat ? beat.bpm : 0, amb: !!amb, running: ctx?.state === "running" }; },
    setMuted, toggle: () => setMuted(!muted),
    afterUnlock: (f) => listeners.add(f),
  };
}
