import { hhmm, viewerZone, localWithOffset } from "./time.ts";
export { hhmm, hhmmss, localYmd, localDayBoundsUtc } from "./time.ts";
import { i18n, t } from "../i18n.ts";
import { clearAllSnapshots } from "./snapshot.ts";
import type { ConvSounds } from "./sounds.ts";
import { notifyClientPerf, recordApiPerf } from "./webPerf.ts";

// Display labels only. Seek positions, sentence references, durations and list cursors use start/end.
interface LocalTimes {
  start_local?: string;
  end_local?: string;
  timezone_warning?: string;
}
export interface Row extends LocalTimes {
  id: string;
  start: string;
  end: string;
  speaker?: string;
  speaker_confidence?: number | null;
  text?: string;
  state?: string;
  error?: string;
  dictation?: string;
  music?: number; // 1: music may accompany a speaker
  source?: string; // the device that recorded it
  engine?: string; // the ASR that heard it
}

export interface Span {
  from: string; // starts of the first and the last row, both included
  to: string;
}
export const inSpans = (r: Row, spans?: Span[]) =>
  !!spans?.some((x) => Date.parse(x.from) <= Date.parse(r.start) && Date.parse(r.start) <= Date.parse(x.to));
// a row played aloud (media) or, in a tenant that tells them apart (media_view), broadcast; the conversation page folds
// these, its export marks them
export const mediaKind = (c: Pick<Conversation, "summary" | "media_view">, r: Row) =>
  inSpans(r, c.summary?.media_spans)
    ? ("media" as const)
    : c.media_view && inSpans(r, c.summary?.broadcast_spans)
      ? ("broadcast" as const)
      : false;
export const MOSTLY_MEDIA = 0.8; // a conversation this much media is greyed as a whole
export const MIN_SPEECH_S = 60; // server summary.MIN_SPEECH_S: a conversation is analyzed by itself from this much speech on
// a fragment: too little speech for a summary (its title is its first sentence); the time line folds a day's away
// an L2 Episode (kind === "episode") is never folded as a fragment
export const isFragment = (c: Conversation) =>
  c.kind !== "episode" && !c.summary?.important_short && (c.speech_s ?? Infinity) < MIN_SPEECH_S && (c.summary?.media_share ?? 0) < MOSTLY_MEDIA;
// Route path for a conversation or L2 Episode card / todo / recap link
export const convPath = (id: string, kind?: string) =>
  (kind === "episode" || id.startsWith("e") ? "/episode/" : "/c/") + encodeURIComponent(id);

// Rows in order, a run of min or more rows of one kind (kind(r): true or its name, "media" or "broadcast") folded into
// one line; a shorter run stays, greyed
export type Seg = { k: "row"; r: Row; media: boolean } | { k: "fold"; key: string; rows: Row[]; kind?: string };
const FOLD = 3;
export function fold(rows: Row[], kind: (r: Row) => boolean | string, min = FOLD): Seg[] {
  const out: Seg[] = [];
  let run: Row[] = [],
    at: boolean | string = false;
  const flush = () => {
    if (run.length >= min)
      out.push({ k: "fold", key: "m" + run[0].id, rows: run, kind: typeof at === "string" ? at : undefined });
    else out.push(...run.map((r) => ({ k: "row" as const, r, media: true })));
    run = [];
  };
  for (const r of rows) {
    const k = kind(r);
    if (k !== at) flush();
    at = k;
    if (k) run.push(r);
    else out.push({ k: "row", r, media: false });
  }
  flush();
  return out;
}

export interface Feedback {
  conv: string;
  at: string;
  text: string;
}
// 完成 / 不对 / 收起 on a todo (lib/todos.ts)
export type Mark = "done" | "wrong" | "dismiss";

export interface TodoGate {
  decision: "keep" | "fold";
  l0_rule?: "l0_due_now" | "l0_same_conv_dup" | "l0_cross_conv_repeat" | null;
  horizon?: "immediate" | "deferred" | null;
  status?: "open" | "closed_or_state" | null;
  audience?: "human" | "explicit_reminder" | "ai_command" | "media_or_test" | null;
  relation?: "me" | "to_me" | "third_party" | null;
  specificity?: "concrete" | "vague" | null;
  reason?: string;
  model?: string | null;
  prompt_version?: number | null;
  fail_open?: boolean;
  judged_at?: string;
  restored?: boolean;
  restored_at?: string | null;
}

export interface At {
  at: string | null;
}
export type PlaceLabel = "home" | "office" | "car" | "train" | "restaurant" | "outdoors" | "shop" | "other";
export type SoundEvent = "vehicle" | "music" | "speech" | "quiet";
export interface Place {
  label: PlaceLabel | null;
  detail?: string; // the more exact place a sentence named, "" when none did
  confidence?: "high" | "medium";
  evidence?: (
    | { kind: "line"; at: string; who?: string | null; text: string } // a sentence (its start), not media or AI speech
    | { kind: "sound"; event: SoundEvent; minutes: number } // minutes as the sound layer measured them
  )[];
}
interface ContinuationSource {
  conv_id: string;
  sentence_id: string;
  at: string;
  quote: string;
}
export interface Summary {
  important_short?: boolean;
  continuations?: { previous: ContinuationSource; resumed: ContinuationSource }[];
  conversation: string;
  status: "pending" | "done" | "failed";
  error?: string | null;
  title?: string;
  summary?: string;
  people?: { who: string; points: string[]; points_at?: (string | null)[] }[]; // points_at: each point's sentence, from prompt v9 on
  tags?: string[];
  topics?: (At & { title: string; points?: string[] })[];
  todos?: (At & {
    owner?: string;
    to?: string | null;
    text: string;
    due?: string | null;
    due_date?: string | null; // the due on the calendar (YYYY-MM-DD), from summary prompt v8 on
    due_certainty?: Certainty | null; // how sure that due is, from prompt v14 on
    quote?: string;
    unsupported?: boolean; // its quote is not in the transcript (server summary.grounded)
    id?: string; // in a conversation's summary: the todo's id (server db.todo_id) and its mark
    mark?: Mark | null;
    revised?: boolean; // user-edited wording, never the original quote
    done_hint?: DoneHint | null;
    auto?: AutoMark | null;
    gate?: TodoGate | null;
  })[];
  ai_requests?: (At & { text: string })[];
  ai_spans?: Span[];
  media_spans?: Span[]; // media played aloud (video, TV, music): greyed and folded
  broadcast_spans?: Span[]; // tenant media_view: announcements, navigation, prompts, music (their own fold)
  live_spans?: (Span & { kind?: "media" | "broadcast" })[]; // rows marked live (改回现场): out of the two above and a redo's
  media_share?: number; // of the speech, the part in media_spans and broadcast_spans
  place?: Place; // tenant "place": where I probably was (server place.py); label null: unsure, nothing shown
  decisions?: (At & { text: string; quote?: string; unsupported?: boolean })[];
  model?: string | null;
  via?: "live"; // written by the conversation's live agent at its close
  created_at?: string;
}

export interface SearchHit extends LocalTimes {
  id: string;
  start: string;
  end: string;
  speaker?: string | null;
  text: string;
  spans: [number, number][];
  fuzzy?: boolean;
}

export interface HitSegment {
  text: string;
  hit: boolean;
}

// Slice a hit sentence into plain/highlighted segments, windowing around the first match when long so a 390 px card
// always shows the matched words instead of clipping them behind an ellipsis.
export function hitSegments(text: string, spans: [number, number][] = [], maxLen = 88): HitSegment[] {
  if (!text) return [];
  const valid = spans
    .filter(([a, b]) => Number.isFinite(a) && Number.isFinite(b) && a < b && a < text.length && b > 0)
    .map(([a, b]) => [Math.max(0, a), Math.min(text.length, b)] as [number, number])
    .sort((x, y) => x[0] - y[0]);
  let winStart = 0;
  let winEnd = text.length;
  if (text.length > maxLen) {
    if (valid.length && valid[0][0] > Math.floor(maxLen * 0.45)) {
      winStart = Math.max(0, valid[0][0] - 18);
    }
    winEnd = Math.min(text.length, winStart + maxLen);
    if (valid.length && valid[0][1] > winEnd) {
      winEnd = Math.min(text.length, Math.max(valid[0][1] + 12, winStart + maxLen));
    }
  }
  const out: HitSegment[] = [];
  if (winStart > 0) out.push({ text: "…", hit: false });
  let cur = winStart;
  for (const [a, b] of valid) {
    if (b <= cur || a >= winEnd) continue;
    const s = Math.max(a, cur);
    const e = Math.min(b, winEnd);
    if (s > cur) out.push({ text: text.slice(cur, s), hit: false });
    if (e > s) out.push({ text: text.slice(s, e), hit: true });
    cur = e;
  }
  if (cur < winEnd) out.push({ text: text.slice(cur, winEnd), hit: false });
  if (winEnd < text.length) out.push({ text: "…", hit: false });
  return out;
}

export interface CutMarker {
  kind: "interruption" | "silence_gap";
  after_conv: string;
  before_conv: string;
  from: string;
  to: string;
  duration_s: number;
  conv_id?: string;
  title?: string;
  call_kind?: string;
  gap_min?: number;
}

export interface EpisodeMember extends LocalTimes {
  device?: string | null;
  id: string;
  start: string;
  end: string;
  speech_s?: number;
  sentences?: number;
  participants: string[];
  title?: string;
  summary?: string;
}

export interface EpisodeSegment extends LocalTimes {
  device?: string | null;
  conv_id: string;
  start: string;
  end: string;
  title?: string;
  rows: (Row & { conv_id?: string })[];
}

export interface Conversation extends LocalTimes {
  audio_available?: boolean; // absent on older servers
  id: string;
  kind?: "episode";
  episode_id?: string;
  start: string;
  end: string;
  state?: "open" | "closed";
  participants: string[];
  sentences: number;
  speech_s?: number; // seconds of speech in it
  device?: string | null; // its rows' source; none: from before per-device pipelines
  summary?: Summary | null;
  other_recordings?: { id: string; device: string }[]; // independent captures, not episode members
  standby?: string[]; // other recorders that stood by in its time (same place): their audio of it is kept
  sounds?: ConvSounds; // its sound tags (lib/sounds.ts); none while the tenant's sound is off, or it has none
  media_view?: boolean; // GET /api/conversation/{id}: the tenant tells media, broadcasts and live apart (each run folded)
  todo_gate?: "on"; // GET /api/conversation/{id}: todo_gate is 'on' (conversation page folds gated todos with restore)
  hits?: SearchHit[]; // GET /api/search?q=...: Top-2 matched sentences with application-layer highlight spans
  fuzzy?: boolean; // true when strict match returned 0 and soft bigram recall was used
  member_ids?: string[];
  member_count?: number;
  interruption_count?: number;
  cut_markers?: CutMarker[];
}

export interface EpisodeDetail extends Conversation {
  kind: "episode";
  episode_id: string;
  status: "active" | "unmerged";
  reason?: string;
  unmerged_at?: string | null;
  members: EpisodeMember[];
  segments: EpisodeSegment[];
  rows: (Row & { conv_id?: string })[];
  cut_markers: CutMarker[];
}

export interface LiveTopic {
  id?: number; // the agent's handle; timelines kept before it have none
  title: string;
  start: string; // the row it starts at
  points: string[];
  decisions: string[];
  todos: { who?: string; what: string }[];
  open_questions: string[];
}
// the live analysis of an open conversation; kept as the conversation's timeline once it closes
export interface LiveState {
  participants?: string[]; // actual labels from the analyzed rows; absent: prose stays verbatim
  device: string;
  start: string;
  topics: LiveTopic[];
  at: string;
  upto: string;
  sentences: number;
  speech_s: number; // the conversation's speech it has seen
}

export interface DeviceStatus {
  late?: Partial<Record<"waiting" | "deferred" | "processing" | "failed" | "done", { spans: number; minutes: number; note?: string }>>;
  // late audio on the server not transcribed yet (late_store.pending): eta_s none when unknown (lateBehind)
  late_pending?: { spans: [string, string][]; eta_s: number | null; deferred: boolean } | null;
  device: string;
  import_progress?: { done_s: number; total_s: number } | null; // stored audio, overlaps once and gaps excluded
  audio_end: string | null;
  received_to: string | null;
  done_to: string | null;
  left_s: number;
  rate: number | null;
  eta_s: number | null;
  hold?: string | null; // finals wait here for older audio the phone is still sending
  hold_seen?: string | null; // when its phone last said the hold
  hold_until?: string | null; // absolute deadline: 12 h from this hold boundary's first set
  hold_expired?: { reason: "stale"; seconds: number } | null;
  recording?: boolean; // its newest audio came in the last 2 min: behind_s and latency_s are about now
  queued: number;
  latency_s: number | null; // its newest draft row's end to its showing (the final rows' while no page watches)
  latency_med_s?: number | null; // the same over its last 10 rows, the median
  final_latency_s?: number | null; // its newest final row's end to its showing
  drafting?: boolean; // a page watches: drafts come up
  standby?: string | null; // in the same place as this device, which transcribes: its audio kept, not transcribed
  refine?: { at: string; ms: number; error?: string; backlog_s?: number } | null;
  conversation?: { start: string; end: string; sentences: number; speech_s: number } | null; // the one going on
  analyzing?: boolean; // its live analysis is running
  hw?: RecorderStatus | null; // a BLE recorder, as its phone last read it
  arrival?: { at: number; lag_s: number } | null; // its newest audio: when it came (unix ms), how long after its end
  sound?: { s: number; zero_s: number; full: number } | null; // its last 10 min of audio: s of it, s in zero runs, full-scale samples
}

// a device with audio (Status.recorders, Status.imports): where its stored audio starts and ends, its recorder as its
// phone last read it
export type Recorder = Pick<DeviceStatus, "device" | "audio_end" | "hw"> & { audio_start?: string };

export type Charge = "battery" | "charging" | "full" | "usb_idle";
export const chargeText = (c: Charge) => t(`api.charge.${c}`);
// a D3200 bean's charging case, as the bean last read it: out of the case it keeps the level the case had then
export const caseText = (h?: RecorderStatus | null) =>
  h?.case_battery != null ? t("api.caseBattery", { n: h.case_battery }) : "";

export interface RecorderStatus {
  at: string;
  model?: string;
  fw?: string;
  battery?: number;
  charge?: Charge; // what it runs on (firmware lr_power.h); none from an older firmware
  store?: number; // 0 recording to the card; an errno otherwise: with total_kb 0 no card (-19, -116), -28 full, -16 lent
  free_kb?: number;
  total_kb?: number;
  card?: "ok" | "none" | "failing" | "blank" | "formatting" | "foreign" | null; // the card as the board says it (App's Ble.card)
  backlog_kb?: number; // left on the card for the phone to read in the background
  backlog_eta_s?: number; // at the phone's own reading rate
  backlog_s?: number; // a D3200 bean: seconds of its recording not on the phone yet (beanBehind)
  backlog_held?: "live" | "recording" | null; // why they wait: a live page is open, until the bean stops; none: being read
  rssi?: number | null; // the link's signal, dBm
  case_battery?: number; // a D3200 bean's charging case (caseText)
  case_charging?: boolean; // that case on USB power
  // its phone (App 1.4.6 on): the build (1.4.6+21), system, model identifier; its battery, power saving and heat
  // (the system slows or ends apps then), the app's memory; this recorder's pieces waiting to go up and how uploads go
  app?: string;
  store_build?: boolean; // an app-store build (App LR_STORE): its store updates it, not /app.apk
  os?: string;
  phone?: string;
  phone_battery?: number | null;
  phone_charging?: boolean | null;
  low_power?: boolean;
  thermal?: string | null; // Android none..shutdown, iOS nominal..critical
  app_mb?: number;
  queue_n?: number;
  queue_kb?: number;
  queue_age_s?: number | null; // its oldest piece's start, s before `at`
  upload_fails?: number; // in a row
  upload_ok_s?: number | null; // the last upload the server took, s before `at` (null: none since the app started)
}

// the system's heat levels that slow or end apps, both platforms' words
const THERMAL: Record<string, "warm" | "hot" | "overheated"> = {
  light: "warm",
  fair: "warm",
  moderate: "hot",
  serious: "hot",
  severe: "overheated",
  critical: "overheated",
  emergency: "overheated",
  shutdown: "overheated",
};
export const build = (app?: string) => Number(app?.split("+")[1] ?? 0);
const clock = (h: RecorderStatus, s: number) =>
  new Date(Date.parse(h.at) - s * 1000).toTimeString().slice(0, 8);
// its phone as it said with the status: the build, system and model; battery, power saving, heat and the app's memory
export const phoneLine = (h: RecorderStatus) =>
  [`App ${h.app}`, h.os, h.phone].filter(Boolean).join(" · ");
export const phoneState = (h: RecorderStatus) =>
  [
    h.phone_battery != null &&
      t(h.phone_charging ? "api.phoneBatteryCharging" : "api.phoneBattery", { n: h.phone_battery }),
    h.low_power && t("api.lowPower"),
    h.thermal && THERMAL[h.thermal] && t(`api.thermal.${THERMAL[h.thermal]}`),
    h.app_mb != null && t("api.appMemory", { n: h.app_mb }),
  ]
    .filter(Boolean)
    .join(" · ");
export const hot = (h: RecorderStatus) => !!h.low_power || !!(h.thermal && THERMAL[h.thermal]);
// the recorder's pieces still on the phone and how uploads go, at the status's time; a piece waiting over 2 min is a
// backlog, as the app's notification says it (RecorderService.BACKLOG_MS)
export const queueLine = (h: RecorderStatus) =>
  [
    h.queue_n && (h.queue_age_s ?? 0) > 120
      ? t("api.queued", {
          n: h.queue_n,
          mb: ((h.queue_kb ?? 0) / 1024).toFixed(1),
          at: clock(h, h.queue_age_s ?? 0),
        })
      : t("api.noBacklog"),
    h.upload_fails && t("api.uploadFails", { n: h.upload_fails }, h.upload_fails),
    h.upload_ok_s != null && t("api.lastUpload", { at: clock(h, h.upload_ok_s) }),
  ]
    .filter(Boolean)
    .join(" · ");

// GET /api/device-log: a device's events and the status reports its phones sent, in a time range
export interface DeviceEvent {
  src: string; // "rec": a record of the recorder's own event log (lib/recorderLog.ts); else the app that wrote it
  seq: number;
  at: string | null; // null: the phone could not put it on the clock
  data: Record<string, unknown>;
}
export interface DeviceLog {
  events: DeviceEvent[];
  status: RecorderStatus[];
  audio: AudioMinute[];
}
// a minute of a device's audio, how it sounded and arrived (the server's audio.health() of each piece; no content)
export interface AudioMinute {
  t: string; // the minute
  s: number; // seconds of audio in it
  rms: number; // dBFS
  hum: number; // dBFS: mains hum, 50..250 Hz
  zero_s: number; // in runs of exact zeros >= 10 ms: the mic sent nothing
  full: number; // full-scale samples: clipping
  lag_s: number | null; // how long after its end it arrived (null: before 10-07)
}

// GET /api/quality: a device's speech quality by day (QUALITY=1 on the server; days with scores only, newest first)
export interface QualityStats {
  windows: number; // ~9 s windows of speech scored
  speech_min: number;
  p808: number; // DNSMOS P.808's median
  low: number; // share of the speech in windows under low
  clip_min: number; // minutes of speech in windows over clip clipped
}
export interface QualityDay {
  day: string;
  all: QualityStats;
  live: QualityStats | null; // not media played aloud
  media: QualityStats | null; // media and broadcasts played aloud (the summaries' spans)
}
export interface Quality {
  on: boolean;
  low: number; // provisional
  clip: number;
  days: QualityDay[];
}

// GET /api/upgrades: a device's firmware updates, an app's "dfu" events joined with the recorder's DFU and BOOT records
export interface Upgrade {
  at: string; // begun: the app's start, else the recorder's DFU
  app: boolean; // an app logged it (DfuLog); else only the recorder's records tell (lr_dfu.py, apps before 1.4.1)
  from: string | null; // the app's revisions, else the BOOT records' firmware hashes
  to: string | null;
  ms: number | null; // to done or fail, else to the recorder's next BOOT
  ok: boolean | null; // null: no end and no BOOT yet; with no app, back on the same firmware (why says so)
  why: string | null;
  via?: string | null; // the bootloader the recorder went to: ota (Bluetooth), usb (UF2, lr.sh flash)
  stage?: string; // where a failure was: start (before the bootloader), boot (in it), send (with pct)
  pct?: number;
  back_ms?: number; // the end to the app's first status of the recorder
}

export interface Status {
  memory_capture?: boolean; // opt-in recording memories
  balance?: Balance | null; // StepFun's prepaid account
  sound_events?: true; // the tenant's sound is on: sound tags, bars and the sound filter (lib/sounds.ts)
  client_perf?: true; // opt-in client profiling enabled for this tenant (lib/webPerf.ts)
  device?: string | null;
  behind_s?: number | null;
  queued?: number; // uploaded pieces the server has not fed yet, all devices'
  latency_s?: number | null; // to arrival: of the device whose audio came in last, as its DeviceStatus
  latency_med_s?: number | null;
  final_latency_s?: number | null;
  drafting?: boolean;
  arrival?: { at: number; lag_s: number } | null;
  recording?: boolean; // some device's audio came in the last 2 min; false: behind_s is how long ago it last did
  last_audio?: string | null; // where the newest stored audio of any device ends
  refine?: { at: string; ms: number; error?: string } | null;
  conversation?: { start: string; sentences: number } | null;
  engine?: string; // the speech engines: the final layer's, the drafts', the one a failed window goes to (engines())
  draft_engine?: string;
  fallback_engine?: string | null;
  commit?: string;
  devices?: DeviceStatus[]; // the devices whose pipeline runs
  recorders?: Recorder[]; // every device with audio, its newest recording first (我的)
  imports?: Recorder[]; // the batches 导入录音 sent (import-*), apart from the recorders
  summaries_pending?: number;
  lang?: "zh" | "en"; // what the models write in (GET/PUT /api/lang)
}

export const engines = (s: Status) =>
  [
    s.engine,
    s.draft_engine && t("api.draftEngine", { e: s.draft_engine }),
    s.fallback_engine && t("api.fallbackEngine", { e: s.fallback_engine }),
  ]
    .filter(Boolean)
    .join(" · ");

// GET /api/calls: the ASR and LLM calls since a time, by kind and engine, and the StepFun balance
export interface CallSum {
  kind: string; // final, draft (ASR); summary, split, hints, profile, recap, resolve, live, ask (LLM)
  engine: string;
  n: number;
  failed: Record<string, number>; // by HTTP code, else exception class
  ms50: number | null; // of the answered ones
  ms90: number | null;
  sent_h: number; // audio hours sent (ASR)
  prompt_tokens: number;
  completion_tokens: number;
}
export interface Balance {
  at: string;
  cny: number;
  per_day: number | null; // spent a day over the last 7 days, top-ups left out
  days_left: number | null;
}
export interface Calls {
  calls: CallSum[];
  usage?: {
    operations: number;
    calls: number;
    attempts: number;
    failures: number;
    submitted_ms: number;
    input_tokens: number;
    output_tokens: number;
    first_ms: number | null;
    last_ms: number | null;
  };
  balance: Balance | null;
}

// GET /api/recap: the newest daily recap (server recap.py, written each morning for the day before)
export interface RecapTopic {
  title: string;
  at: string | null; // the sentence the topic starts at
}
// One conversation in the day's light L1 index (from conversations + summaries, no LLM call)
export interface RecapIndexEntry extends LocalTimes {
  id: string;
  start: string;
  end: string;
  title: string; // empty when its summary is not written yet
  participants: string[];
  topics: RecapTopic[];
}
// seconds no device recorded while a phone's microphone heard nothing; seconds here not transcribed yet
export interface RecapMissing {
  mic_s?: number;
  pending_s?: number;
}
export interface Recap {
  date: string;
  conversations: number;
  headline: string;
  highlights: { text: string; conv: string | null; participants?: string[]; at?: string | null }[];
  todos: TodoView[];
  people: { who: string; note: string }[];
  auto?: { closed: number; due: number }; // todos closed automatically that day, mine due the day after
  missing?: RecapMissing | null; // what of the day it cannot have, as far as the server knows
  index?: RecapIndexEntry[]; // the day's directory; also there on a day without an LLM recap yet (headline empty)
}
// One of my todos with where it came from (server db.todo_view): GET /api/todos/due, a recap's todos
// a todo's due as said: confirmed (that day, for sure) or tentative (大概, 争取, 看情况)
export type Certainty = "confirmed" | "tentative";
// an automatic mark (server db.auto_view, todo_auto.py): done / dropped (a quote closed it), stale (past due, no
// mention since: its last mention as at), hint (only maybe done: shown, closes nothing); the sentence it rests on in conv
export interface AutoMark {
  kind: "done" | "dropped" | "stale" | "hint";
  reason: string;
  conv: string | null;
  at: string | null;
  sentence?: string | null;
  speaker?: string | null;
  quote?: string | null;
  model?: string | null;
  judged_at: string;
}
export type DoneHint = AutoMark;
// where one todo of a group of the same todo said several times was said (server db.sources)
export interface Source {
  id: string;
  conv: string;
  episode_id?: string;
  at?: string | null;
  quote?: string | null;
  title?: string | null;
  start: string;
}
export interface TodoView {
  id?: string; // none: a recap's todo from before ids whose text names no todo of a summary (no marks then)
  mark?: Mark | null;
  revised?: boolean;
  done_hint?: DoneHint | null;
  auto?: AutoMark | null; // closed automatically (GET /api/todos/auto)
  sources?: Source[]; // the same todo said several times: each
  owner?: string; // in GET /api/todos/auto (anyone's)
  conv: string;
  episode_id?: string | null;
  source_conv?: string | null;
  text: string; // the summary's
  short?: string; // a recap's wording
  to?: string | null;
  due?: string | null; // as said
  due_date?: string | null;
  due_certainty?: Certainty | null;
  at?: string | null; // when it was said
  quote?: string | null; // the sentence
  title?: string | null; // the conversation's, and its start
  start?: string;
  with?: string[]; // whom it is to, else the others in the conversation
  age_days?: number; // in the due list (Due)
  stale?: boolean;
}
// GET /api/todos/due: my todos due today or before (summary prompt v8 dates them), not marked done, wrong or dismissed; age_days
// past due, stale: over 7 days, over 3 for one said as 待会儿, 晚上, 明天… (server db.SAME_DAY)
export interface Due extends TodoView {
  id: string;
  due_date: string;
  age_days: number;
  stale: boolean;
}

// A recorder's storage in its own unit: MB under 1 GB in all (a 16 MB flash is 0.0 GB), the free part never less than
// none or more than all; null when it reports no such numbers.
const storage = (free?: number | null, total?: number | null) => {
  if (!Number.isFinite(free) || !Number.isFinite(total) || total! <= 0) return null;
  const mb = total! < 1048576;
  const text = (kb: number) => (kb / (mb ? 1024 : 1048576)).toFixed(1);
  return { free: text(Math.min(Math.max(free!, 0), total!)), total: text(total!), unit: mb ? "MB" : "GB" };
};
export const storageText = (free?: number | null, total?: number | null) => {
  const s = storage(free, total);
  return s ? `${s.free} ${s.unit}` : "—";
};

// Short finalization windows are normal. A recorder with no pipeline has no outstanding audio.
export const caughtUp = (d: { left_s?: number }) => (d.left_s ?? 0) < 3 * 60;
export const delayed = (seconds?: number | null) => (seconds ?? 0) >= 10 * 60;
const cardFree = (h: RecorderStatus) => {
  const s = storage(h.free_kb, h.total_kb);
  return s ? t("api.card.free", s) : "—";
};
// its recorder's card: store is an errno; with nothing mounted this boot (total_kb 0) no card or one not seated (-19,
// -116: a mount that timed out), as the app's cardState says it; a newer firmware says when it has no file system, or
// one it cannot use (foreign: GPT, a damaged volume; never formatted from the app)
export const card = (h: RecorderStatus) =>
  h.store === -28
    ? t("api.card.full")
    : h.store === -16
      ? t("api.card.usb")
      : h.store && (h.card === "blank" || h.card === "formatting")
        ? t("api.card.blank")
        : h.store && h.card === "foreign"
          ? t("api.card.foreign")
          : h.store && !h.total_kb
          ? t("api.card.none")
          : h.store
            ? t("api.card.error")
            : cardFree(h);

export interface LogEvent {
  at: string;
  text: string;
  kind: string;
}

// A failed request in words for the page (401, 5xx and no network said plainly; another refusal says the server's
// own detail when that is Chinese, many are English for scripts); what actually came back is in `detail`, for a title.
// A detail may start with a stable code, "[no_summaries] 那天没有摘要": the message leaves it out, `code` keeps it, and
// a code locales/*.json know (err.code.*) is said in the page's language
export class ApiError extends Error {
  detail: string;
  code: string;
  status: number; // 0: no answer (the network)
  constructor(message: string, detail: string, code = "", status = 0) {
    super(message);
    this.detail = detail;
    this.code = code;
    this.status = status;
  }
}
export const errorTitle = (e: unknown) => (e instanceof ApiError ? e.detail : "");

export interface AudioRetentionPolicy {
  audio_retention_days: number | null;
  mode?: string;
  allowed?: (number | null)[];
}

export interface VoiceprintLearningState {
  state?: string;
  voice_learning_state?: string;
  allowed?: boolean;
  enabled?: boolean;
  geo_blocked?: boolean;
  allow_other?: boolean;
}

export interface VoiceprintClearResult {
  ok?: boolean;
  [key: string]: unknown;
}

export interface AuthSessionHooks {
  /** A native host aborts outstanding requests before clearing cookies and local snapshots. */
  signal?: AbortSignal;
  /** Optional bearer token provider for managed SPA sessions. */
  getAccessToken?: () => string | null | undefined;
  /** Optional custom single-flight session refresher invoked on HTTP 401. */
  refreshSession?: () => Promise<boolean>;
  /** Optional callback fired when a 401 cannot be recovered by refresh. */
  onUnauthorized?: () => void;
  /** Whether to automatically attempt POST /api/auth/refresh on 401 (default: true when authHooks is configured, false in unconfigured self-hosted mode). */
  autoRefreshOn401?: boolean;
}

let authHooks: AuthSessionHooks | null = null;
let inFlightRefresh: Promise<boolean> | null = null;
let authRevision = 0;

// In-memory views of private data must also disappear before a WebView is reused.
const sessionListeners = new Set<() => void>();
export function onSessionEnd(listener: () => void) {
  sessionListeners.add(listener);
  return () => sessionListeners.delete(listener);
}
function endSessionViews() {
  for (const clear of sessionListeners) clear();
}

export function configureAuthHooks(hooks: AuthSessionHooks | null): void {
  authHooks?.signal?.removeEventListener("abort", endSessionViews);
  if (hooks !== authHooks) endSessionViews();
  hooks?.signal?.addEventListener("abort", endSessionViews, { once: true });
  authHooks = hooks;
  inFlightRefresh = null;
  authRevision = 0;
}

async function defaultRefreshSession(): Promise<boolean> {
  try {
    const r = await fetch("/api/auth/refresh", {
      method: "POST",
      credentials: "same-origin",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ set_cookies: true }),
    });
    return r.ok;
  } catch {
    return false;
  }
}

async function tryRefreshSession(): Promise<boolean> {
  if (inFlightRefresh) return inFlightRefresh;
  const run = (authHooks?.refreshSession ?? defaultRefreshSession)()
    .then((ok) => {
      if (ok && inFlightRefresh === run) authRevision++;
      return ok;
    })
    .catch(() => false)
    .finally(() => {
      if (inFlightRefresh === run) inFlightRefresh = null;
    });
  inFlightRefresh = run;
  return run;
}

function withAuthHeader(init?: RequestInit): RequestInit | undefined {
  const token = authHooks?.getAccessToken?.()?.trim();
  if (!token) return init;
  const headers = new Headers(init?.headers ?? undefined);
  if (!headers.has("Authorization")) {
    headers.set("Authorization", `Bearer ${token}`);
  }
  return { ...init, headers };
}

export async function logoutSession(refreshToken?: string): Promise<void> {
  endSessionViews();
  try {
    await fetch(
      "/api/auth/logout",
      withAuthHeader({
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(refreshToken ? { refresh_token: refreshToken } : {}),
      }),
    );
  } catch {
    // best-effort logout
  } finally {
    clearAllSnapshots();
  }
}

export async function call<T>(path: string, init?: RequestInit): Promise<T> {
  return (await request<T>(path, init))[0];
}

function combineSignals(a?: AbortSignal, b?: AbortSignal): AbortSignal | undefined {
  if (!a) return b;
  if (!b) return a;
  if (typeof AbortSignal !== "undefined" && "any" in AbortSignal) {
    return (AbortSignal as unknown as { any: (ss: AbortSignal[]) => AbortSignal }).any([a, b]);
  }
  const ac = new AbortController();
  const onAbort = () => ac.abort();
  if (a.aborted || b.aborted) ac.abort();
  else {
    a.addEventListener("abort", onAbort, { once: true });
    b.addEventListener("abort", onAbort, { once: true });
  }
  return ac.signal;
}

function isAbortError(e: unknown): boolean {
  return !!e && typeof e === "object" && (e as { name?: string }).name === "AbortError";
}

function withCalendarZone(path: string): string {
  const calendar = /^\/api\/(?:days|calendar|sentences|conversations|sounds\/day|recap|search|ask(?:\/stream)?|phone-spans|device-log|calls|upgrades|todos\/due)(?:\?|$)/.test(path);
  return calendar ? path + (path.includes("?") ? "&" : "?") + new URLSearchParams(viewerZone()) : path;
}

function makeApiError(path: string, status: number, raw: string): ApiError {
  const code = /^\[([a-z_]+)\] /.exec(raw)?.[1] ?? "";
  const said = code ? raw.slice(code.length + 3) : raw;
  return new ApiError(
    status === 401
      ? t("err.auth")
      : status >= 500
        ? t("err.server")
        : code && i18n.global.te(`err.code.${code}`)
          ? t(`err.code.${code}`)
          : /\p{Script=Han}/u.test(said)
            ? said
            : t("err.http", { status }),
    `${path}: HTTP ${status}${raw && " " + raw}`,
    code,
    status,
  );
}

// call(), with the response's headers (a list that says in one where it stopped)
async function request<T>(path: string, init?: RequestInit, retried = false): Promise<[T, Headers]> {
  const t0 = typeof performance !== "undefined" ? performance.now() : Date.now();
  const method = init?.method ?? "GET";
  const elapsed = () => (typeof performance !== "undefined" ? performance.now() : Date.now()) - t0;
  const hooks = authHooks;
  const revision = authRevision;
  const current = () => hooks === authHooks && !hooks?.signal?.aborted;
  if (!current()) throw new ApiError(t("err.auth"), "Session changed", "session_changed", 401);
  let r: Response;
  try {
    const signal = combineSignals(hooks?.signal, init?.signal ?? undefined);
    const options = signal ? { ...init, signal } : init;
    const headers = new Headers(options?.headers);
    headers.set("X-Time-Format", "utc");
    const url = withCalendarZone(path);
    r = await fetch(url, withAuthHeader({ ...options, headers }));
  } catch (e) {
    if (init?.signal?.aborted || isAbortError(e)) {
      if (!current()) throw new ApiError(t("err.auth"), "Session changed", "session_changed", 401);
      throw e;
    }
    recordApiPerf(path, method, 0, elapsed(), "network");
    throw new ApiError(t("err.network"), `${path}: ${e}`);
  }
  if (
    r.status === 401 &&
    !retried &&
    current() &&
    path.startsWith("/api/") &&
    !path.startsWith("/api/auth/") &&
    (hooks?.autoRefreshOn401 ?? Boolean(hooks))
  ) {
    // A late 401 may belong to a request sent before another caller refreshed.
    const refreshed = revision !== authRevision || await tryRefreshSession();
    if (refreshed && current()) {
      return request<T>(path, init, true);
    }
  }
  const j = await r.json().catch(() => ({}));
  if (!current()) throw new ApiError(t("err.auth"), "Session changed", "session_changed", 401);
  if (r.ok) {
    if (path.startsWith("/api/status") && j && typeof j === "object") {
      notifyClientPerf((j as { client_perf?: boolean }).client_perf === true);
    }
    recordApiPerf(path, method, r.status, elapsed());
    // These lists also use the date prefix in links. Preserve the offset through navigation.
    if ((path === "/api/stars" || path === "/api/reports") && Array.isArray(j)) {
      for (const item of j) if (item.start) item.start = localWithOffset(item.start);
    }
    return [j, r.headers];
  }
  if (r.status === 401) {
    // A managed host clears snapshots only on confirmed revocation/sign-out.
    if (!hooks?.signal) {
      endSessionViews();
      clearAllSnapshots();
    }
    authHooks?.onUnauthorized?.();
  }
  const raw = typeof j.detail === "string" ? j.detail : "";
  const err = makeApiError(path, r.status, raw);
  recordApiPerf(path, method, r.status, elapsed(), err.code);
  throw err;
}

export interface AskStreamOptions {
  signal?: AbortSignal;
  onProgress?: (ev: Record<string, unknown>) => void;
  onDelta?: (delta: string) => void;
}

// Streaming SSE client for POST /api/ask/stream: relays progress/delta events and supports true AbortController cancel.
export async function askStream<T>(
  body: { q: string; mode?: string },
  opts: AskStreamOptions = {},
  retried = false,
): Promise<T> {
  const path = "/api/ask/stream";
  const t0 = typeof performance !== "undefined" ? performance.now() : Date.now();
  const elapsed = () => (typeof performance !== "undefined" ? performance.now() : Date.now()) - t0;
  const hooks = authHooks;
  const revision = authRevision;
  const current = () => hooks === authHooks && !hooks?.signal?.aborted;
  if (!current()) throw new ApiError(t("err.auth"), "Session changed", "session_changed", 401);

  const signal = combineSignals(hooks?.signal, opts.signal);
  const headers = new Headers({ "Content-Type": "application/json", Accept: "text/event-stream" });
  headers.set("X-Time-Format", "utc");
  let r: Response;
  try {
    r = await fetch(
      withCalendarZone(path),
      withAuthHeader({
        method: "POST",
        headers,
        body: JSON.stringify(body),
        signal,
      }),
    );
  } catch (e) {
    if (opts.signal?.aborted || isAbortError(e)) {
      if (!current()) throw new ApiError(t("err.auth"), "Session changed", "session_changed", 401);
      throw e;
    }
    recordApiPerf(path, "POST", 0, elapsed(), "network");
    throw new ApiError(t("err.network"), `${path}: ${e}`);
  }
  if (
    r.status === 401 &&
    !retried &&
    current() &&
    (hooks?.autoRefreshOn401 ?? Boolean(hooks))
  ) {
    const refreshed = revision !== authRevision || await tryRefreshSession();
    if (refreshed && current()) {
      return askStream<T>(body, opts, true);
    }
  }
  if (!r.ok) {
    const j = await r.json().catch(() => ({}));
    if (!current()) throw new ApiError(t("err.auth"), "Session changed", "session_changed", 401);
    if (r.status === 401) {
      if (!hooks?.signal) {
        endSessionViews();
        clearAllSnapshots();
      }
      authHooks?.onUnauthorized?.();
    }
    const raw = typeof j.detail === "string" ? j.detail : "";
    const err = makeApiError(path, r.status, raw);
    recordApiPerf(path, "POST", r.status, elapsed(), err.code);
    throw err;
  }
  if (!r.body) {
    // Non-streaming fallback if a mock returns a plain JSON response.
    const j = await r.json();
    recordApiPerf(path, "POST", r.status, elapsed());
    return j as T;
  }

  const reader = r.body.getReader();
  const dec = new TextDecoder("utf-8");
  let buf = "";
  let doneValue: T | undefined;
  let streamErr: ApiError | null = null;

  const dispatchBlock = (block: string) => {
    let evName = "message";
    const dataLines: string[] = [];
    for (const rawLine of block.split(/\r?\n/)) {
      if (rawLine.startsWith("event:")) evName = rawLine.slice(6).trim();
      else if (rawLine.startsWith("data:")) dataLines.push(rawLine.slice(5).trimStart());
    }
    if (!dataLines.length) return;
    let payload: Record<string, unknown>;
    try {
      payload = JSON.parse(dataLines.join("\n"));
    } catch {
      return;
    }
    if (evName === "progress") opts.onProgress?.(payload);
    else if (evName === "delta" && typeof payload.delta === "string") opts.onDelta?.(payload.delta);
    else if (evName === "done") doneValue = payload as unknown as T;
    else if (evName === "error") {
      const raw = typeof payload.error === "string" ? payload.error : "";
      streamErr = makeApiError(path, 502, raw);
    }
  };

  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      buf += dec.decode(value, { stream: true });
      for (;;) {
        const idx = buf.search(/\r?\n\r?\n/);
        if (idx === -1) break;
        const sepLen = buf.slice(idx).startsWith("\r\n\r\n") ? 4 : 2;
        const block = buf.slice(0, idx);
        buf = buf.slice(idx + sepLen);
        dispatchBlock(block);
      }
    }
    buf += dec.decode();
    if (buf.trim()) dispatchBlock(buf);
  } catch (e) {
    if (opts.signal?.aborted || isAbortError(e)) {
      if (!current()) throw new ApiError(t("err.auth"), "Session changed", "session_changed", 401);
      throw e;
    }
    recordApiPerf(path, "POST", 0, elapsed(), "network");
    throw new ApiError(t("err.network"), `${path}: ${e}`);
  } finally {
    try {
      reader.releaseLock();
    } catch {}
  }
  if (!current()) throw new ApiError(t("err.auth"), "Session changed", "session_changed", 401);
  if (streamErr) {
    recordApiPerf(path, "POST", 502, elapsed(), (streamErr as ApiError).code);
    throw streamErr;
  }
  if (doneValue === undefined) {
    if (opts.signal?.aborted) {
      const ab = new Error("Aborted");
      ab.name = "AbortError";
      throw ab;
    }
    recordApiPerf(path, "POST", 502, elapsed(), "stream_eof");
    throw new ApiError(t("err.server"), `${path}: stream ended without result`, "stream_eof", 502);
  }
  recordApiPerf(path, "POST", r.status, elapsed());
  return doneValue;
}

export function get<T>(path: string, params: Record<string, string> = {}): Promise<T> {
  const q = new URLSearchParams(params).toString();
  return call<T>(path + (q ? "?" + q : ""));
}

export function getWithHeaders<T>(path: string, params: Record<string, string> = {}): Promise<[T, Headers]> {
  const q = new URLSearchParams(params).toString();
  return request<T>(path + (q ? "?" + q : ""));
}

export function post<T>(path: string, body?: unknown, method = "POST", init?: { signal?: AbortSignal }): Promise<T> {
  return call<T>(path, {
    method,
    signal: init?.signal,
    headers: body === undefined ? {} : { "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
}

export const getAudioRetention = () => get<AudioRetentionPolicy>("/api/audio-retention");
export const setAudioRetention = (days: number | null) =>
  post<AudioRetentionPolicy>("/api/audio-retention", { audio_retention_days: days }, "PUT");
export const getVoiceprintState = () => get<VoiceprintLearningState>("/api/voiceprints/state");
export const clearVoiceprints = () => post<VoiceprintClearResult>("/api/voiceprints", undefined, "DELETE");

// GET /api/phone-spans: a phone recording with its microphone heard nothing (kind mic, reason: why) or played media
// aloud (kind media); to null: still going
export interface PhoneSpan {
  from_local?: string;
  to_local?: string | null;
  device: string;
  kind: "mic" | "media";
  reason: string | null;
  from: string;
  to: string | null;
}
const WHY = ["call", "other_app", "interrupted", "route"]; // interrupted: iOS, which cannot tell a call
// short: without "the phone heard nothing" (进度's row says it)
export const micGap = (s: PhoneSpan, short = false) =>
  t(`api.micGap${short ? "Short" : ""}${s.to ? "" : "Open"}`, {
    from: hhmm(s.from_local ?? s.from),
    to: s.to ? hhmm(s.to_local ?? s.to) : "",
    why: t(`api.micWhy.${WHY.includes(s.reason ?? "") ? s.reason : "system"}`),
  });
// A persisted no-progress expiry, or a hold its phone has not said for 5 min: the phone went away with older audio still on the recorder's card
// (10-07: LR-P3-116C, unbound at 17:58); the queue waits for it until hold_until, then finalizes what it has
export const holdLeft = (d: DeviceStatus) =>
  d.hold_expired?.reason === "stale"
    ? t("api.holdStale", { minutes: d.hold_expired.seconds / 60 })
    : d.hold && d.hold_seen && Date.now() - +new Date(d.hold_seen) > 5 * 60_000
      ? t("api.holdLeft", { seen: hhmm(d.hold_seen), until: hhmm(d.hold_until ?? "") })
      : "";
// a D3200 bean's recording not on its phone yet, as the phone last said (the app's BeanSync.owe()): held back by a
// live page being open (this one, likely), until the bean stops, or being read; none once that is over 3 min old (the
// phone says it each minute)
export const beanBehind = (d: Pick<DeviceStatus, "device" | "hw">, now = Date.now()) => {
  const h = d.hw;
  if (!h?.backlog_s || now - Date.parse(h.at) > 180_000) return "";
  const eta = h.backlog_eta_s ? t("live.catchup.eta", { n: Math.round(h.backlog_eta_s / 60) }) : "";
  return t(`api.beanBehind.${h.backlog_held ?? "reading"}`, {
    device: d.device,
    n: Math.round(h.backlog_s / 60),
    eta,
  });
};
// Use actual audio lengths. Older servers only have stretches (which can include short gaps).
export function lateBehind(devices: Pick<DeviceStatus, "late" | "late_pending">[]) {
  let minutes = 0;
  for (const { late, late_pending } of devices) {
    if (late) {
      minutes += (late.waiting?.minutes ?? 0) + (late.processing?.minutes ?? 0) + (late.deferred?.minutes ?? 0);
    } else {
      for (const [a, b] of late_pending?.spans ?? []) {
        const ms = Date.parse(b) - Date.parse(a);
        if (ms > 0) minutes += ms / 60_000;
      }
    }
  }
  return minutes > 0 ? t("api.lateBehind", { n: Math.max(1, Math.round(minutes)) }) : "";
}

export const requeueLate = (device?: string) =>
  post<{ requeued: number }>(`/api/late-requeue${device ? "?device=" + encodeURIComponent(device) : ""}`);
// a closed conversation's link text: its summary's title, or how the summary is going
export const convLink = (c: Conversation) =>
  c.summary?.status === "done"
    ? c.summary.title || t("api.view")
    : c.summary?.status === "failed"
      ? t("api.summaryFailed")
      : t("api.summaryPending");
export const minutes = (c: Conversation) =>
  Math.max(1, Math.round((+new Date(c.end) - +new Date(c.start)) / 60000));

export interface Voice {
  conv: string;
  label: string;
  start: string;
  n: number;
  speech_s: number;
  clip?: string | null;
  clip_start?: string | null;
  clip_end?: string | null;
  clip_text?: string | null;
  title?: string | null;
  points: string[];
  with: string[];
}
// GET /api/speakers: each group as its card shows it (GET /api/speakers/{id} has the group whole, its members too); a
// sample is a voice with its clip and first point
export type Sample = Pick<
  Voice,
  "conv" | "label" | "start" | "clip" | "clip_start" | "clip_end" | "clip_text" | "title" | "points"
>;
export interface VoiceSet {
  count: number;
  speech_s: number;
  last: string | null;
  samples: Sample[];
  co: string[];
  called: { name: string; n: number }[]; // what its voices were called (aliases resolved), in n conversations
}
export interface Speaker extends VoiceSet {
  id: string;
  name: string | null;
  suggested: (VoiceSet & { id: string; score: number })[];
}
export interface SpeechQuote {
  conv: string;
  at: string;
  quote: string;
}
export interface NameCandidate {
  person_id: string;
  name_match: boolean;
  voice_matches: 0 | 1 | 2 | null;
  previous: string | null;
}
export interface NameEvidence {
  candidates?: NameCandidate[];
  id: string;
  name: string;
  pair: (SpeechQuote & { label: string; kind: NameHint["kind"] })[];
}
// the people's cards and how many voices are folded into 其他声音; ?others=1 has the cards of those
export interface SpeakerList {
  evidence?: NameEvidence[];
  cards: Speaker[];
  others: number;
}

export interface Todo {
  id?: string; // the todo's id (server db.todo_ids) for 完成 / 不对
  mark?: Mark | null;
  revised?: boolean;
  owner?: string;
  to?: string | null;
  text: string;
  due?: string | null;
  quote?: string;
  at: string | null;
  conversation: string;
  title?: string | null;
}
// GET /api/conversation/{id}/speakers: suggestions for its labels; each is applied only by a rename the owner clicks
export interface NameHint {
  who: string; // the label it was called
  name: string; // as said
  canon: string; // the person it is an alias of, else the name
  kind: "addressed" | "self" | "referred";
  by: string; // who said it
  at: string;
  quote: string;
}
export interface LabelSuggestions {
  asked: boolean; // the hints were asked for this conversation
  names: NameHint[];
  merge: { from: string; to: string; score?: number; name?: string }[];
  like: { who: string; name: string; score: number }[]; // voice near a named speaker
  elsewhere: { who: string; name: string; convs: number }[]; // its voice was called so in other conversations
  clips: Record<
    string,
    { clip?: string | null; clip_start?: string | null; clip_end?: string | null }
  >;
}
// POST rename / speakers/name with check (a name typed in): the person it may be already, when there is one (nothing
// renamed yet). same: the name in use (convs: other conversations; alike: the voice near its voiceprint, null without
// one; free: a name for another person of it); like: other names the voice is near
export interface NameCheck {
  same?: { name: string; convs: number; alike: boolean | null; free: string };
  like?: { name: string; score: number }[];
}
// one conversation's (the speaker sheet's 可能是, the conversation page's ⋯ 建议); none when it fails
export const labelSuggestions = (id: string) =>
  get<LabelSuggestions>(`/api/conversation/${encodeURIComponent(id)}/speakers`).catch(() => null);

// a profile line with the evidence it came from (a conversation, a todo in it, a row that mentions the person)
export interface ProfileLine {
  text: string;
  src: { id: string; conv: string; at: string | null; start: string; title?: string | null }[];
}
export interface Profile {
  at: string;
  model?: string | null;
  upto: string | null; // the newest conversation it saw
  inputs: { conversations: number; todos: number; mentions: number };
  who: string;
  facts: ProfileLine[];
  recent: ProfileLine[];
  mentions: ProfileLine[]; // what others said about them
  open: ProfileLine[];
}

export interface Person {
  speech?: SpeechQuote[];
  name: string;
  count: number;
  aliases: string[];
  profile: Profile | null;
  profile_newer: number; // their conversations after the profile was made
  first: string;
  last: string;
  with: string[];
  tags: string[];
  theirs: Todo[];
  mine: Todo[];
  conversations: {
    id: string;
    start: string;
    end: string;
    title?: string | null;
    summary?: string | null;
    points: string[];
    participants: string[];
    speech_s?: number;
  }[];
}
