import { reactive } from "vue";
import { t } from "../i18n";
import type { Row } from "./api";
import { toast } from "./toast";
import { windowAsk, windowLen, windowStart } from "./track";

// one sound at a time, on every page: a clip (play) stops the conversation player (track), and it a clip;
// heard: the clips played to their end (「这是你吗？」 is answered only after)
export const player = reactive({
  playing: "",
  failed: new Set<string>(),
  heard: new Set<string>(),
});
let audio: HTMLAudioElement | null = null;
let clipRequest = 0;

// the online demo has no recordings: a play says so
const DEMO = import.meta.env.MODE === "demo";

export function stopClip() {
  clipRequest++;
  audio?.pause();
  audio = null;
  player.playing = "";
}

export function play(id: string, src: string) {
  if (DEMO) return toast(t("err.code.demo"));
  const stop = player.playing === id;
  stopClip();
  trackPause();
  if (stop) return;
  const a = (audio = new Audio(src));
  player.failed.delete(id);
  player.playing = id;
  a.onended = () => {
    if (audio !== a) return;
    player.heard.add(id);
    player.playing = "";
  };
  const failed = () => {
    if (audio !== a) return;
    player.failed.add(id);
    player.playing = "";
  };
  a.onerror = failed;
  void a.play().catch((e) => {
    if (audio !== a) return;
    if (e?.name !== "NotAllowedError") return failed();
    // The first tap loaded the row. Some browsers require a fresh tap to play it.
    player.playing = "";
    toast(t("evidence.tapAgain"));
  });
}

export const toggle = (r: Row) =>
  play(
    r.id,
    `/api/audio?${new URLSearchParams({ start: r.start, end: r.end, ...(r.source && { device: r.source }) })}`,
  );

// Recent speech needs the original row first. A later tap or hiding the app wins.
export async function playWhenReady(row: Promise<Row | undefined>) {
  stopClip();
  const request = clipRequest;
  const r = await row;
  if (request === clipRequest && r) toggle(r);
}

// The conversation page's player: [from, to] of one device (unix ms) as back-to-back /api/audio windows
// (track.ts), each fetched whole (the next while one plays) and played by one <audio>: iOS lets an element play on
// by itself, as the next window after `ended`, only once a tap has started it. at: where it is; follow: the page
// keeps the sentence playing in view (a scroll by hand turns it off, the next seek on)
export const track = reactive({
  from: 0,
  to: 0,
  device: "",
  at: 0,
  playing: false,
  rate: 1,
  failed: false,
  follow: true,
});
const SILENT =
  "data:audio/wav;base64,UklGRkQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YSAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==";
let el: HTMLAudioElement | null = null,
  unlocked = false,
  base = 0, // the anchor: where play last started, the windows count from it
  k = -1, // the window in el
  gen = 0, // the latest seek: a window fetched for an older one is dropped
  miss = 0; // windows in a row without a recording
const got = new Map<number, Promise<string | false | null>>(); // window → object URL of its WAV; false: no recording there (404); null: it did not come

function element() {
  if (el) return el;
  const a = (el = new Audio());
  a.ontimeupdate = () => {
    if (k >= 0) track.at = Math.min(track.to, base + windowStart(k) + a.currentTime * 1000);
  };
  a.onended = () => k >= 0 && void load(k + 1, gen);
  // paused or played from outside (the lock screen, a call, headphones out); not the pause at a window's end, nor
  // one while the next window is on its way (k -1) or loading
  a.onpause = () => {
    if (k >= 0 && !a.ended && a.readyState > 1) track.playing = false;
  };
  a.onplay = () => (track.playing = true);
  return a;
}

function fetchWindow(w: number) {
  let p = got.get(w);
  if (!p) {
    const ask = windowAsk(base, track.to, w);
    const q = ask && { start: ask[0], end: ask[1], ...(track.device && { device: track.device }) };
    p = !q
      ? Promise.resolve(null)
      : fetch(`/api/audio?${new URLSearchParams(q)}`)
          .then(async (r) =>
            r.ok ? URL.createObjectURL(await r.blob()) : r.status !== 404 && null,
          )
          .catch(() => null);
    got.set(w, p);
  }
  return p;
}

function drop(keep: (w: number) => boolean) {
  for (const [w, p] of got)
    if (!keep(w)) {
      got.delete(w);
      void p.then((u) => u && URL.revokeObjectURL(u));
    }
}

async function load(w: number, my: number) {
  const a = element();
  drop((j) => j === w || j === w + 1);
  if (!windowAsk(base, track.to, w)) {
    // the end
    track.playing = false;
    track.at = track.to;
    return;
  }
  const u = await fetchWindow(w);
  if (my !== gen) return;
  if (u === false) {
    // no recording covers this window (a gap, or silence trimmed away on the server): on to the next, up to the end
    track.at = Math.min(track.to, base + windowStart(w + 1));
    return load(w + 1, my);
  }
  if (!u) {
    // it did not come: on to the next, three such in a row is the end
    if (++miss < 3) return load(w + 1, my);
    miss = 0;
    track.playing = false;
    track.failed = true;
    return;
  }
  miss = 0;
  track.failed = false;
  k = w;
  a.src = u;
  a.playbackRate = a.defaultPlaybackRate = track.rate; // a new src resets the rate to the default
  if (track.playing) await a.play().catch(() => (track.playing = false));
  void fetchWindow(w + 1);
}

// The player of a conversation's span; the same span again (the page reloaded it) keeps where it is, an open
// conversation's growing end too
export function trackOpen(from: number, to: number, device: string) {
  if (from === track.from && device === track.device) {
    track.to = to;
    return;
  }
  trackClose();
  Object.assign(track, { from, to, device, at: from, failed: false, follow: true });
}

export function trackClose() {
  trackPause();
  gen++;
  k = -1;
  drop(() => false);
  el?.removeAttribute("src");
  el?.load();
  Object.assign(track, { from: 0, to: 0, device: "" });
}

export function trackPause() {
  track.playing = false;
  el?.pause();
}

// To ms, and play from there (or only stand there, paused). Called in a tap: that is where iOS lets it start.
// Inside the window the element holds it is a currentTime; anywhere else the windows start over from ms (a short
// first one, so the sound comes fast)
export function trackSeek(ms: number, start: boolean) {
  if (DEMO && start) return toast(t("err.code.demo"));
  ms = Math.max(track.from, Math.min(ms, track.to - 500));
  stopClip();
  track.at = ms;
  track.follow = true;
  const a = element(),
    inside = k >= 0 && ms >= base + windowStart(k) && ms < base + windowStart(k) + windowLen(k);
  if (!start) {
    trackPause();
    gen++; // a window on its way plays nothing
    if (inside) a.currentTime = (ms - base - windowStart(k)) / 1000;
    else k = -1;
    return;
  }
  track.playing = true;
  if (inside) {
    a.currentTime = (ms - base - windowStart(k)) / 1000;
    void a.play().catch(() => (track.playing = false));
    return;
  }
  k = -1; // nothing of the old window plays or moves `at` while the new one comes
  a.pause();
  if (!unlocked) {
    unlocked = true;
    a.src = SILENT;
    void a.play().catch(() => {});
  }
  base = ms;
  drop(() => false);
  void load(0, ++gen);
}

export function trackToggle() {
  if (track.playing) trackPause();
  else trackSeek(track.at >= track.to - 1000 ? track.from : track.at, true);
}

const RATES = [1, 1.5, 2];
export function trackRate() {
  track.rate = RATES[(RATES.indexOf(track.rate) + 1) % RATES.length];
  if (el) el.playbackRate = el.defaultPlaybackRate = track.rate;
}

// Sound stops when the page goes out of sight: the browser's visibilitychange (another tab, the lock screen) and the
// app's own 'app-hidden' (its bottom tabs keep every page alive and visible to the browser, so it says so itself).
const hidden = () => {
  stopClip();
  trackPause();
};
document.addEventListener("visibilitychange", () => document.hidden && hidden());
window.addEventListener("app-hidden", hidden);
