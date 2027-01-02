<script setup lang="ts">
import { computed, nextTick, onMounted, onUnmounted, ref, useTemplateRef, watch } from "vue";
import { useRoute, useRouter } from "vue-router";
import AppHeader from "../components/AppHeader.vue";
import AskVoice from "../components/AskVoice.vue";
import ConversationItem from "../components/ConversationItem.vue";
import DayPicker from "../components/DayPicker.vue";
import DueTodos from "../components/DueTodos.vue";
import Icon from "../components/Icon.vue";
import LiveCard from "../components/LiveCard.vue";
import OwnAiTip from "../components/OwnAiTip.vue";
import RecapCard from "../components/RecapCard.vue";
import SelfVoice from "../components/SelfVoice.vue";
import { localStamp } from "../lib/time";
import SoundBar from "../components/SoundBar.vue";
import Skeleton from "../components/Skeleton.vue";
import UpdatingBar from "../components/UpdatingBar.vue";
import VoiceCheck from "../components/VoiceCheck.vue";
import { t } from "../i18n";
import { accountZone } from "../lib/accountTime";
import { timelineDays } from "../lib/timelineDays";
import { foldRecordings, invalidateRecording } from "../lib/recordings";
import { clipAnswer, reportMail, reportTo } from "../lib/app";
import {
  ApiError,
  askStream,
  convPath,
  errorTitle,
  get,
  getWithHeaders,
  isFragment,
  hhmm,
  lateBehind,
  micGap,
  onSessionEnd,
  type Conversation,
  type PhoneSpan,
  type Due,
  type Recap,
  type Status,
} from "../lib/api";
import {
  ASK_MODES,
  answerParts,
  answerView,
  formatAskProgress,
  recallAnswer,
  rememberAnswer,
  sanitizeStreamingPreview,
  shouldShowAskFab,
  type AskMode,
  type AskProgress,
  type AskResult,
} from "../lib/ask";
import { hasNative, inApp, openNative, stage } from "../lib/app";
import { calendar, dayLabel, loadCalendar, shiftDay, deviceToday, useCalendarClock, localDayBoundsUtc, localYmd } from "../lib/calendar";
import { useHeaderFollow } from "../lib/headerFollow";
import { clearTimelineSnapshot, readTimelineSnapshot, resolveScope, writeTimelineSnapshot } from "../lib/snapshot";
import { recentDue } from "../lib/todos";
import { useSocket, useWatch } from "../lib/socket";
import { SOUND_EVENTS } from "../lib/sounds";
import { toast } from "../lib/toast";

// 时间线, the home page: every conversation newest first, by day, PAGE at a time as the end scrolls into view; words,
// one tag filter it; ?day= starts it at the end of that day (older ones keep coming as it scrolls).
// Pinned on top while it shows today unfiltered: the conversation going on (the live card) and what is due. Each past
// day opens with its recap, yesterday's unfolded. Without words or a tag, a day's fragments (too little speech for a
// summary) fold into one line under its recap, a tap shows them in their places, and its sound bar (SoundBar) is
// under the day's head. With the tenant's sound on (the status says so), 有音乐 / 在交通工具上 / 安静 filter it too (?sound=).
// Until the first conversation, the steps to it from where the user is (next) instead.
const PAGE = 30;
const route = useRoute(),
  router = useRouter();
const q = ref(String(route.query.q ?? "")),
  tag = ref(String(route.query.tag ?? "")),
  sound = ref(String(route.query.sound ?? "")),
  day = ref(String(route.query.day ?? "")),
  sort = ref<"relevance" | "time">(route.query.sort === "time" ? "time" : "relevance");
// the day of the topmost card on screen, shown by the picker
const seen = ref(""),
  find = useTemplateRef<HTMLElement>("find"),
  pull = useTemplateRef<HTMLElement>("pull"),
  mark = useTemplateRef<HTMLElement>("mark");
const tags = ref<[string, number][]>([]),
  items = ref<Conversation[]>([]),
  status = ref<Status | null>(null),
  due = ref<Due[]>([]),
  recaps = ref<Record<string, Recap | null>>({}),
  gaps = ref<Record<string, PhoneSpan[]>>({});
const ready = ref(false),
  loading = ref(false),
  fromSnapshot = ref(false),
  refreshing = ref(false),
  done = ref(false),
  failed = ref<{ msg: string; title: string } | null>(null); // the list did not load: said, with 重试
const more = useTemplateRef<HTMLElement>("more"),
  selfCard = useTemplateRef<InstanceType<typeof SelfVoice>>("selfCard"),
  checkCard = useTemplateRef<InstanceType<typeof VoiceCheck>>("checkCard");
let seq = 0;

// today unfiltered: the pinned cards; no words or tag: the recaps
const top = computed(() => !q.value && !tag.value && !sound.value && !day.value);
// Hydrate the default unfiltered timeline synchronously from the account-scoped local snapshot so
// cached cards paint immediately while fresh data refreshes silently in the background.
const initialSnap = top.value ? readTimelineSnapshot() : null;
if (initialSnap && initialSnap.items.length > 0) {
  items.value = initialSnap.items;
  tags.value = initialSnap.tags;
  due.value = initialSnap.due;
  ready.value = true;
  fromSnapshot.value = true;
  refreshing.value = true;
}
function saveSnapshot() {
  if (!top.value || fromSnapshot.value) return;
  if (items.value.length > 0) {
    writeTimelineSnapshot({ items: items.value, tags: tags.value, due: recentDue(due.value) });
  } else {
    clearTimelineSnapshot();
  }
}
const byRelevance = computed(() => !!q.value && !sound.value && sort.value === "relevance");
const hasFuzzy = computed(() => !!q.value && items.value.some((c) => c.fuzzy));
const sounds = computed(() => !!status.value?.sound_events);
const going = computed(() => !!status.value?.devices?.some((d) => d.recording && d.conversation));
// late audio on the server, its conversations still to come (as /live says it)
const late = computed(() => lateBehind(status.value?.devices ?? []));
// a new user's next steps instead of the feed (lib/app.ts stage), until the first conversation; not while one goes on
const next = computed(() =>
  ready.value && !failed.value && !going.value && !late.value
    ? stage(
        !!items.value.length || !!Object.keys(calendar.value).length,
        status.value?.recorders?.length ?? 0,
        !!inApp,
      )
    : null,
);
const { clock } = useCalendarClock();
const yesterday = computed(() => shiftDay(clock.value.day, -1));
watch(clock, () => {
  recaps.value = {};
  gaps.value = {};
  seen.value = "";
  void init();
});

// 问 AI: the words in the search box (or the sheet's) as a question (POST /api/ask/stream); [c…] in the answer link
// to the conversation, [c… HH:MM:SS] to that sentence in its transcript. The answer is kept for the tab: back from a
// cited conversation it is still there
const account = () => resolveScope()?.account ?? "";
let owner = account();
const reply = ref(recallAnswer(owner)),
  question = ref(reply.value?.q ?? ""),
  askScope = ref<AskMode>("fast"),
  activeAskMode = ref<AskMode>("fast"),
  asking = ref(false),
  askStopped = ref(false),
  askProgress = ref<AskProgress | null>(null),
  streamingText = ref(""),
  askErr = ref(""),
  askErrTitle = ref("");
let asked = 0; // the newest question: an older one's answer that lands after it is dropped
let askAbort: AbortController | null = null;
watch(reply, (r) => rememberAnswer(owner, r), { flush: "sync" });
function abortAskInFlight() {
  if (askAbort) {
    askAbort.abort();
    askAbort = null;
  }
}
function stopAsk() {
  asked++;
  abortAskInFlight();
  asking.value = false;
  askProgress.value = null;
  streamingText.value = "";
  askStopped.value = true;
}
function clearAnswer() {
  asked++;
  abortAskInFlight();
  reply.value = null;
  question.value = askErr.value = askErrTitle.value = streamingText.value = "";
  askProgress.value = null;
  askStopped.value = false;
  asking.value = false;
}
function checkAccount() {
  if (account() !== owner) {
    owner = account();
    clearAnswer();
  }
}
const unsubscribe = onSessionEnd(clearAnswer);
const SCOPE_LABEL_KEY: Record<AskMode, string> = {
  fast: "timeline.askScopeFast",
  deep_30d: "timeline.askScopeDeep30d",
  deep_90d: "timeline.askScopeDeep90d",
  deep_all: "timeline.askScopeDeepAll",
};
const askProgressText = computed(() =>
  formatAskProgress(askProgress.value, activeAskMode.value, (k, params) => t(k, params ?? {})),
);
const streamingPreview = computed(() => sanitizeStreamingPreview(streamingText.value));
const askPartialNote = computed(() => {
  const n = reply.value?.meta?.skipped_conversations ?? 0;
  if (n <= 0) return "";
  return t(reply.value?.meta?.timed_out ? "timeline.askPartialNote" : "timeline.askPartialIncomplete", { n });
});
const askMetaStats = computed(() => {
  if (asking.value || !reply.value) return "";
  const r = reply.value;
  if (r.mode && r.mode !== "fast" && r.meta) {
    return (
      " · " +
      t("timeline.askDeepStats", {
        scanned: r.meta.scanned ?? 0,
        extracted: r.meta.extracted ?? 0,
        s: r.secs,
      })
    );
  }
  return " · " + t("timeline.askStats", { n: r.count, s: r.secs }, r.count);
});
async function askAI(text: string, modeOverride?: AskMode, opts?: { keepReply?: boolean }) {
  checkAccount();
  abortAskInFlight();
  const mode = modeOverride ?? askScope.value;
  const my = ++asked;
  const ac = new AbortController();
  askAbort = ac;
  activeAskMode.value = mode;
  asking.value = true;
  askStopped.value = false;
  askProgress.value = null;
  streamingText.value = "";
  askErr.value = "";
  askErrTitle.value = "";
  // UX-P1-2: keep the prior fast answer intact during one-click deep re-check so stop/error restores it cleanly.
  if (!opts?.keepReply) reply.value = null;
  question.value = text;
  const t0 = Date.now();
  try {
    const r = await askStream<AskResult>(
      { q: text, mode },
      {
        signal: ac.signal,
        onProgress(ev) {
          if (my !== asked) return;
          askProgress.value = ev as AskProgress;
          // UX-P2-1: discard any pre-tool filler text before tool search rounds begin.
          if (ev.stage === "searching") streamingText.value = "";
        },
        onDelta(piece) {
          if (my === asked) streamingText.value += piece;
        },
      },
    );
    checkAccount();
    if (my === asked) reply.value = answerView(r, text, Math.round((Date.now() - t0) / 1000));
  } catch (e) {
    if (my !== asked || ac.signal.aborted || (e as { name?: string })?.name === "AbortError") return;
    askErr.value = String((e as Error).message ?? e);
    askErrTitle.value = errorTitle(e);
  } finally {
    if (askAbort === ac) askAbort = null;
    if (my === asked) {
      asking.value = false;
      streamingText.value = "";
    }
  }
}
function reaskDeep() {
  if (!question.value || asking.value) return;
  const nextScope =
    reply.value?.suggestScope && reply.value.suggestScope !== "fast"
      ? reply.value.suggestScope
      : "deep_90d";
  void askAI(question.value, nextScope, { keepReply: true });
  void nextTick(() => askCard.value?.scrollIntoView({ block: "start" }));
}
const showAskFab = computed(() =>
  shouldShowAskFab({
    asking: asking.value,
    hasReply: !!reply.value,
    hasErr: !!askErr.value,
    stopped: askStopped.value,
  }),
);
const askCardOpen = computed(() => !showAskFab.value);
const answer = computed(() => answerParts(reply.value));

// a phone (and inside the app): asking is a round button that opens a sheet (a modal <dialog>); the answer comes up
// on top of the page
const SUGGEST = computed(() => [
  t("timeline.suggestPromises"),
  t("timeline.suggestRecap"),
  t("timeline.suggestFollowUp"),
]);
const sq = ref("");
const sheet = ref<HTMLDialogElement>(),
  input = ref<HTMLInputElement>(),
  fab = ref<HTMLButtonElement>(),
  askCard = useTemplateRef<HTMLElement>("askCard");
// the question and its answer come up where the eye is: the card at the top of the screen (the pinned cards above it
// would hold it under the fold)
function ask(text: string) {
  if (!text) return;
  sheet.value?.close();
  void askAI(text);
  void nextTick(() => askCard.value?.scrollIntoView({ block: "start" }));
}
// the sheet starts as hold-to-talk (豆包's way) on a touch screen, as the text box with a mouse; the one last picked
// stays. No microphone (a page over plain http, an old WebView), or the online demo (src/demo.ts): the text box alone
const canTalk =
  import.meta.env.MODE !== "demo" &&
  typeof AudioContext !== "undefined" &&
  !!navigator.mediaDevices?.getUserMedia;
const mode = localStorage.askMode ?? (matchMedia("(pointer: coarse)").matches ? "voice" : "text");
const talk = ref(canTalk && mode === "voice"),
  hint = ref(""),
  said = ref(""); // the words heard so far: the search box's placeholder, the sheet's top line
// focus inside the tap itself: iOS raises the keyboard only for a focus() in the user's gesture
function openSheet() {
  hint.value = "";
  sheet.value?.showModal();
  if (!talk.value) input.value?.focus();
}
function setTalk(on: boolean) {
  talk.value = on;
  localStorage.askMode = on ? "voice" : "text";
  hint.value = "";
  if (!on) void nextTick(() => input.value?.focus()); // shown first; a microtask is still inside the tap for iOS
}
// the way to one's own AI (/connect#ai), beside both places to ask: a strip until closed in this browser, then a small
// link. Not in the online demo, which has no /connect
const DEMO = import.meta.env.MODE === "demo";
const ownAiTip = ref(!DEMO && localStorage.ownAiTip !== "0");
function closeOwnAiTip() {
  ownAiTip.value = false;
  localStorage.ownAiTip = "0";
}
const heard = (text: string) => (text ? ask(text) : (hint.value = t("timeline.notHeard")));
function talkFailed(why: string, mic: boolean) {
  hint.value = why;
  if (mic) talk.value = false; // for now, not kept: the next time may have it
}

// a page; the sound filter looks at so many conversations a call and says where it stopped (X-Searched-To): on from
// there till the page is full or nothing is left
async function search(before: string, beforeId = "") {
  const out: Conversation[] = [];
  let b = before || (day.value ? localDayBoundsUtc(day.value).to : "");
  for (;;) {
    const [cs, h] = await getWithHeaders<Conversation[]>("/api/search", {
      q: q.value,
      tag: tag.value,
      ...(sound.value && { sound: sound.value }),
      ...(q.value && { sort: sort.value }),
      before: b,
      before_id: beforeId,
      ...(q.value || tag.value || sound.value ? {} : { sources: "true" }),
      limit: String(PAGE - out.length),
    });
    out.push(...cs);
    const to = h.get("X-Searched-To");
    if (!to || out.length >= PAGE) return out;
    b = to;
    beforeId = h.get("X-Searched-Id") ?? "";
  }
}
// the filters into the URL, which loads the list (below)
const sync = () =>
  router.replace({
    query: {
      ...(q.value && { q: q.value }),
      ...(tag.value && { tag: tag.value }),
      ...(sound.value && { sound: sound.value }),
      ...(day.value && { day: day.value }),
      ...(q.value && sort.value === "time" && { sort: "time" }),
    },
  });
async function restart() {
  // the old list stays on screen until the new first page is in: no blank flash
  const my = ++seq;
  loading.value = true;
  if (fromSnapshot.value) refreshing.value = true;
  if (top.value) selfCard.value?.load(); // after a reconnect too: it may have popped meanwhile
  let cs: Conversation[];
  try {
    cs = await search("");
  } catch (e) {
    if (my !== seq) return;
    // On 401 (signed out / revoked token), immediately clear hydrated in-memory snapshot data too.
    if (e instanceof ApiError && e.status === 401) {
      items.value = [];
      tags.value = [];
      due.value = [];
      done.value = false;
      fromSnapshot.value = false;
    }
    // Otherwise what is on screen stays; 重试 (or the socket's resync) loads it again
    loading.value = false;
    refreshing.value = false;
    failed.value = { msg: (e as Error).message, title: errorTitle(e) };
    return;
  }
  if (my !== seq) return; // a newer search started meanwhile
  items.value = cs;
  done.value = byRelevance.value || cs.length < PAGE;
  loading.value = false;
  fromSnapshot.value = false;
  refreshing.value = false;
  failed.value = null;
  saveSnapshot();
  spy();
}
async function page() {
  if (loading.value || done.value) return;
  const my = seq;
  loading.value = true;
  let cs: Conversation[];
  try {
    const last = items.value.at(-1);
    cs = await search(last?.start ?? "", last?.id);
  } catch (e) {
    // said where it was asked (the card is pages above); 更早 again is the retry, the pages loaded stay
    if (my === seq) {
      loading.value = false;
      toast((e as Error).message);
    }
    return;
  }
  if (my !== seq) return;
  items.value.push(...cs);
  done.value = cs.length < PAGE;
  loading.value = false;
}

const unfolded = ref<Record<string, boolean>>({});
const fold = computed(() => !q.value && !tag.value && !sound.value);
const days = computed(() => timelineDays(items.value, fold.value, day.value));
const shown = (g: (typeof days.value)[number]) => {
  if (!fold.value) return g.convs;
  const visible = unfolded.value[g.day] ? g.convs : g.convs.filter((c) => !isFragment(c));
  return foldRecordings(visible);
};
// a day's conversations with, in their places, when the phone recording with its microphone heard nothing and why
// (a call, another app holding it): not a blank stretch; newest first
const feed = (g: (typeof days.value)[number]) =>
  [
    ...shown(g).map((c) => ({ key: c.id, at: c.start, c, gap: null })),
    ...(fold.value ? (gaps.value[g.day] ?? []) : []).map((s) => ({
      key: "g" + s.from,
      at: s.from,
      c: null,
      gap: s,
    })),
  ].sort((a, b) => Date.parse(b.at) - Date.parse(a.at));
// each past day's recap, asked once as the day comes into the list (null: none, or still on its way); its silent
// stretches too, today's again with each reload of the list
watch(days, (ds) => {
  if (q.value || tag.value || sound.value) return;
  const currentGaps = gaps.value, currentRecaps = recaps.value;
  for (const { day: d } of ds)
    if (d === deviceToday() || !(d in gaps.value)) {
      const { from, to } = localDayBoundsUtc(d);
      get<PhoneSpan[]>("/api/phone-spans", { since: from, until: to })
        .then((ss) => (currentGaps[d] = ss.filter((s) => s.kind === "mic" && localYmd(s.from) === d))) // on the day it began
        .catch(() => {});
    }
  for (const { day: d } of ds)
    if (d < deviceToday() && !(d in recaps.value)) {
      recaps.value[d] = null;
      get<Recap | null>("/api/recap", { date: d, ...localDayBoundsUtc(d) })
        .then((r) => (currentRecaps[d] = r))
        .catch(() => {});
    }
});

let timer = 0;
watch(q, () => {
  clearTimeout(timer);
  timer = window.setTimeout(sync, 300);
});
watch(accountZone, () => {
  recaps.value = {};
  gaps.value = {};
  loadDue();
  void loadCalendar(true).catch(() => {});
  void restart();
});
watch([tag, sound, day, sort], sync);
watch(day, () => window.scrollTo(0, 0));
// the URL loads the list. The logo, the 时间线 tab, back and forward change it under this same page: the filters
// follow it, the list from the top (back and forward: where the browser puts it back, after this)
watch(
  () => route.query,
  (r) => {
    const [q2, tag2, sound2, day2] = [r.q, r.tag, r.sound, r.day].map((v) => String(v ?? ""));
    const sort2: "relevance" | "time" = r.sort === "time" ? "time" : "relevance";
    if (
      q2 !== q.value ||
      tag2 !== tag.value ||
      sound2 !== sound.value ||
      day2 !== day.value ||
      sort2 !== sort.value
    )
      window.scrollTo(0, 0);
    q.value = q2;
    tag.value = tag2;
    sound.value = sound2;
    day.value = day2;
    sort.value = sort2;
    void restart();
  },
);
const pick = (d: string) => (day.value = d === deviceToday() ? "" : d);

// The day picker follows the finger (useHeaderFollow). A wide screen: the pinned search bar goes up by --lift under
// the header, its picker out of sight, once it has been pinned that far. A phone (the bar scrolls away with the page):
// a second picker, fixed over the top, comes down as the page is pulled back anywhere below where the page's own one
// sits, and goes as soon as it would be no lower than that one, where both look the same: no two pickers, no jump.
// A second one, not the page's moved there, so the page under it keeps its height.
const pinned = () => getComputedStyle(find.value!).position === "sticky";
function pickerH() {
  if (!find.value) return 0;
  const row = find.value.firstElementChild as HTMLElement; // offsetTop: in the pinned bar
  return pinned() ? row.offsetTop + row.offsetHeight : (pull.value?.offsetHeight ?? 0);
}
// a pinned bar's own place is where it pins (45 px under the header): the mark, an empty line, is where it would be
const hideFrom = () =>
  mark.value
    ? mark.value.getBoundingClientRect().top + scrollY + (pinned() ? pickerH() - 45 : 0)
    : Infinity;
useHeaderFollow(pickerH, hideFrom, (h, past) => {
  for (const el of [find.value, pull.value]) el?.style.setProperty("--lift", h + "px");
  const p = pull.value; // hidden: while it would be no lower than the page's own, and all the way up
  if (p) p.style.visibility = h < past && h < p.offsetHeight ? "visible" : "hidden";
});

function spy() {
  // the last day header above the bottom of the search bar (the top of the screen once it scrolled away, or the bottom
  // of the picker come down over it) is the day being read
  const edge =
    Math.max(
      0,
      find.value?.getBoundingClientRect().bottom ?? 0,
      pull.value?.getBoundingClientRect().bottom ?? 0,
    ) + 8;
  let d = items.value[0] ? localYmd(items.value[0].start) : day.value;
  for (const el of document.querySelectorAll<HTMLElement>("[data-day]"))
    if (el.getBoundingClientRect().top < edge) d = el.dataset.day!;
  seen.value = d;
}

// 更早: the next page as the button scrolls into view (it is there once the page has loaded)
const io = new IntersectionObserver((es) => es[0].isIntersecting && page());
watch(more, (el, old) => {
  if (old) io.unobserve(old);
  if (el) io.observe(el);
});
// the page's loads (重试 again); only the list's failure is said: the socket pushes the status every 2 s, and the
// calendar only marks the picker's days
function loadDue() {
  const zone = accountZone.value;
  get<Due[]>("/api/todos/due").then(
    (d) => {
      if (zone !== accountZone.value) return;
      due.value = d;
      saveSnapshot();
    },
    () => {},
  );
}
async function init() {
  loadDue();
  get<Record<string, number>>("/api/tags").then(
    (ts) => {
      tags.value = Object.entries(ts).slice(0, 40);
      saveSnapshot();
    },
    () => {},
  );
  const [st] = await Promise.all([
    get<Status>("/api/status").catch(() => null),
    loadCalendar(true).catch(() => {}),
    restart(),
  ]);
  if (st) status.value = st;
  ready.value = true;
}
onMounted(() => {
  window.addEventListener("scroll", spy, { passive: true });
  window.addEventListener("focus", checkAccount);
  window.cookieStore?.addEventListener("change", checkAccount);
  void init();
});
onUnmounted(() => {
  clearTimeout(timer); // sync() writes the current route's query: not the next page's
  io.disconnect();
  asked++;
  abortAskInFlight();
  unsubscribe();
  window.removeEventListener("focus", checkAccount);
  window.cookieStore?.removeEventListener("change", checkAccount);
  window.removeEventListener("scroll", spy);
});
const { connected, send } = useSocket((m) => {
  // summaries arrive every few seconds while old ones are redone: patch the card, never reload the list
  if (m.type === "status") {
    checkAccount();
    status.value = m;
  }
  else if (m.type === "self") selfCard.value?.load(); // 「哪个是你？」 popped or was answered
  else if (m.type === "voicecheck") checkCard.value?.load(); // 「这是你吗？」 the same
  else if (m.type === "conversation_removed" || m.type === "conversation_deleted") {
    items.value = items.value.filter((c) => c.id !== m.id);
    invalidateRecording(items.value, m.id);
    saveSnapshot();
    void loadCalendar(true);
  }
  else if (m.type === "summary") {
    const c = items.value.find((x) => x.id === m.conversation);
    if (c) c.summary = { ...m };
  } else if (m.type === "episode" || m.type === "episode_unmerged") {
    void restart();
  } else if (m.type === "conversation") {
    const i = items.value.findIndex((c) => c.id === m.id);
    if (i >= 0) {
      invalidateRecording(items.value, m.id);
      items.value[i] = { ...items.value[i], ...m };
      saveSnapshot();
    } else if (top.value && window.scrollY < 200) restart();
  }
}, restart);
useWatch(send, connected); // the live card's analysis runs while this page is in front, as on the live page
</script>

<template>
  <AppHeader />
  <main>
    <Skeleton v-if="!ready" />
    <div v-else-if="next === 'connect'" class="card start">
      <h2>{{ t("timeline.start") }}</h2>
      <ol>
        <li>
          <b>{{ t("timeline.install") }}</b
          ><span class="muted">{{ t("timeline.installSub") }}</span>
        </li>
        <li>
          <b>{{ t("timeline.scan") }}</b
          ><span class="muted">{{ t("timeline.scanSub") }}</span>
        </li>
        <li>
          <b>{{ t("timeline.wear") }}</b
          ><span class="muted">{{ t("timeline.wearSub") }}</span>
        </li>
      </ol>
      <RouterLink class="btn btn-primary" to="/connect">{{ t("timeline.goConnect") }}</RouterLink>
    </div>
    <!-- in the app: it is installed and signed in, the recorder comes next -->
    <div v-else-if="next === 'record'" class="card start">
      <h2>{{ t("timeline.startRecord") }}</h2>
      <ol>
        <li>
          <b>{{ t("timeline.addRecorder") }}</b
          ><span class="muted">{{ t("timeline.addRecorderSub") }}</span>
        </li>
        <li>
          <b>{{ t("timeline.wear") }}</b
          ><span class="muted">{{ t("timeline.wearSub") }}</span>
        </li>
      </ol>
      <div v-if="hasNative()" class="acts">
        <button class="btn btn-primary" @click="openNative('add-recorder')">
          {{ t("timeline.addRecorder") }}
        </button>
        <button class="btn" @click="openNative('record')">{{ t("timeline.phoneRecord") }}</button>
      </div>
      <p v-else class="muted">{{ t("timeline.whereInApp") }}</p>
    </div>
    <div v-else-if="next === 'speak'" class="card start">
      <h2>{{ t("timeline.startSpeak") }}</h2>
      <p class="muted">{{ t("timeline.speakSub") }}</p>
      <RouterLink class="btn btn-primary" to="/live">{{ t("timeline.goLive") }}</RouterLink>
    </div>
    <template v-else>
      <UpdatingBar :active="refreshing && fromSnapshot" />
      <template v-if="top">
        <LiveCard v-if="going" />
        <p v-if="late" class="late">{{ late }}</p>
        <DueTodos :due="due" />
      </template>
      <div ref="mark" />
      <div ref="find" class="find">
        <DayPicker :day="seen || day || deviceToday()" @pick="pick">
          <RouterLink class="cal" to="/calendar">{{ t("title.calendar") }}</RouterLink>
        </DayPicker>
        <div class="q">
          <input v-model.trim="q" type="search" :placeholder="said || t('timeline.search')" />
          <AskVoice
            v-if="canTalk"
            toggle
            @said="(s) => (said = s)"
            @heard="(s) => (s ? askAI(s) : ((question = ''), (askErr = t('timeline.notHeard'))))"
            @fail="(why) => ((question = ''), (askErr = why))"
          />
          <button :disabled="!q || asking" @click="askAI(q)">{{ t("timeline.ask") }}</button>
          <RouterLink v-if="!DEMO && !ownAiTip" class="own-ai" to="/connect#ai">{{
            t("timeline.ownAi")
          }}</RouterLink>
        </div>
        <div class="ask-scopes wide-scopes" role="group" :aria-label="t('timeline.askScopeLabel')">
          <button
            v-for="m in ASK_MODES"
            :key="m"
            type="button"
            class="scope-pill"
            :class="{ on: askScope === m }"
            :aria-pressed="askScope === m"
            :disabled="asking"
            @click="askScope = m"
          >
            {{ t(SCOPE_LABEL_KEY[m]) }}
          </button>
        </div>
        <div class="tags">
          <template v-if="sounds || sound">
            <button
              v-for="e in SOUND_EVENTS.filter((x) => x !== 'speech')"
              :key="e"
              class="tag"
              :class="{ on: sound === e }"
              :title="t('sound.hint')"
              @click="sound = sound === e ? '' : e"
            >
              {{ t(`sound.filter.${e}`) }}
            </button>
          </template>
          <button
            v-for="[tg, n] in tags"
            :key="tg"
            class="tag"
            :class="{ on: tag === tg }"
            @click="tag = tag === tg ? '' : tg"
          >
            {{ tg }} <span class="n">{{ n }}</span>
          </button>
        </div>
        <div v-if="q && !sound" class="sort-bar">
          <div class="sort-seg" role="group" :aria-label="t('timeline.sortLabel')">
            <button
              type="button"
              class="sort-btn"
              :class="{ on: sort === 'relevance' }"
              :aria-pressed="sort === 'relevance'"
              @click="sort = 'relevance'"
            >
              {{ t("timeline.sortRelevance") }}
            </button>
            <button
              type="button"
              class="sort-btn"
              :class="{ on: sort === 'time' }"
              :aria-pressed="sort === 'time'"
              @click="sort = 'time'"
            >
              {{ t("timeline.sortTime") }}
            </button>
          </div>
          <span v-if="hasFuzzy" class="fuzzy-badge">{{ t("timeline.fuzzyMatch") }}</span>
        </div>
      </div>
      <!-- a phone: the picker again, over the top, as the page is pulled back (above) -->
      <div ref="pull" class="pull">
        <DayPicker :day="seen || day || deviceToday()" @pick="pick">
          <RouterLink class="cal" to="/calendar">{{ t("title.calendar") }}</RouterLink>
        </DayPicker>
      </div>
      <OwnAiTip v-if="ownAiTip" class="wide-tip" @close="closeOwnAiTip" />
      <div v-if="askCardOpen" ref="askCard" class="card ask">
        <div class="meta">
          {{ t("timeline.ask") }}{{ askMetaStats }}
          <button
            class="x btn-ghost"
            :title="t('timeline.close')"
            @click="clearAnswer"
          >
            <Icon name="x" :size="18" />
          </button>
        </div>
        <p v-if="question" class="said">{{ question }}</p>
        <div v-if="asking" class="ask-working">
          <div class="ask-progress-row">
            <span class="muted ask-progress-text">{{ askProgressText }}</span>
            <button type="button" class="btn ask-stop" @click="stopAsk">
              {{ t("timeline.askStop") }}
            </button>
          </div>
          <div v-if="streamingPreview" class="answer streaming">{{ streamingPreview }}</div>
        </div>
        <template v-else>
          <div v-if="askErr" class="bad" :title="askErrTitle">{{ askErr }}</div>
          <div v-else-if="askStopped" class="muted ask-stopped-note">
            {{ t("timeline.askStopped") }}
          </div>
          <div v-if="reply" class="answer">
            <div v-if="reply.memory" class="muted">{{ t("memory.searched") }}</div>
            <template v-for="(p, i) in answer" :key="i"
              ><RouterLink
                v-if="p.s"
                :to="{
                  path: convPath(p.s.id, p.s.kind),
                  query: p.s.at ? { tab: 'transcript', at: p.s.at } : {},
                }"
                :title="p.s.title ?? ''"
                >{{ localStamp(p.s.at ?? p.s.start).slice(5, p.s.at ? 19 : 16) }}</RouterLink
              ><template v-else>{{ p.t }}</template></template
            >
          </div>
          <p v-if="askPartialNote" class="muted ask-partial">{{ askPartialNote }}</p>
          <div class="ask-actions">
            <button
              v-if="reply?.suggestDeep && reply.mode === 'fast'"
              type="button"
              class="btn ask-reask"
              @click="reaskDeep"
            >
              <Icon name="sparkles" :size="15" />
              {{ t("timeline.deepReask") }}
            </button>
            <button type="button" class="btn ask-again-narrow" @click="openSheet">
              <Icon name="sparkles" :size="15" />
              {{ t("timeline.askAgain") }}
            </button>
          </div>
        </template>
        <a
          v-if="reportTo && reply && !asking && !askErr"
          class="report"
          :href="
            reportMail(
              reportTo,
              t('timeline.reportSubject'),
              t('timeline.reportBody', { q: question, a: clipAnswer(reply.answer) }),
            )
          "
          >{{ t("timeline.report") }}</a
        >
      </div>
      <SelfVoice v-if="top" ref="selfCard" />
      <VoiceCheck v-if="top" ref="checkCard" />
      <div v-if="failed" class="empty" :title="failed.title">
        <Icon name="alert-circle" :size="48" />{{ failed.msg }}
        <button class="btn" @click="init">{{ t("common.retry") }}</button>
      </div>
      <template v-if="byRelevance">
        <div v-if="items.length" class="rel-list">
          <ConversationItem v-for="c in items" :key="c.id" :c="c" dated />
        </div>
      </template>
      <section v-else v-for="g in days" :key="g.day">
        <h2 class="day" :data-day="g.day">
          {{ dayLabel(g.day) }} <span v-if="g.convs.length" class="n">{{ t("calendar.convs", g.convs.length) }}</span>
        </h2>
        <RecapCard
          v-if="!q && !tag && !sound && recaps[g.day]"
          :recap="recaps[g.day]!"
          :open="g.day === yesterday"
        />
        <SoundBar v-if="sounds && fold" :key="clock.zone + g.day" :day="g.day" />
        <button
          v-if="fold && g.frags"
          class="frags"
          :aria-expanded="!!unfolded[g.day]"
          @click="unfolded[g.day] = !unfolded[g.day]"
        >
          <Icon :name="unfolded[g.day] ? 'chevron-down' : 'chevron-right'" :size="16" />
          {{
            t(unfolded[g.day] ? "timeline.fragsHide" : "timeline.frags", { n: g.frags }, g.frags)
          }}
        </button>
        <template v-for="x in feed(g)" :key="x.key">
          <ConversationItem v-if="x.c" :c="x.c" />
          <div v-else class="gap"><Icon name="mic-off" :size="16" />{{ micGap(x.gap!) }}</div>
        </template>
        <RouterLink v-for="c in g.continuing" :key="'carry-' + c.id" class="continuation" :to="convPath(c.id, c.kind)">
          <Icon name="chevron-right" :size="16" />
          <span>{{ t("timeline.continued", { time: hhmm(c.end_local ?? c.end) }) }}</span>
          <strong>{{ c.summary?.title || t("convItem.untitled") }}</strong>
        </RouterLink>
      </section>
      <template v-if="done && !items.length && !reply && !asking">
        <div v-if="q || tag || sound || day" class="empty">
          <Icon name="search" :size="48" />{{ t("timeline.noMatch") }}
        </div>
        <div v-else-if="!going" class="empty">
          <Icon name="message-circle" :size="48" />
          <div>{{ t("timeline.none") }}</div>
        </div>
      </template>
      <!-- not while the first load failed or hydrating from snapshot: UpdatingBar shows above then -->
      <button
        v-show="!done && !fromSnapshot && !(failed && !items.length)"
        ref="more"
        class="more"
        :disabled="loading"
        @click="page"
      >
        {{ loading ? t("timeline.loading") : t("timeline.earlier") }}
      </button>
      <!-- 问 AI on a phone: a sheet from the bottom; a tap on the dim backdrop (the dialog itself) or Escape closes it -->
      <dialog
        ref="sheet"
        class="sheet"
        :aria-label="t('timeline.ask')"
        @click.self="sheet?.close()"
        @close="showAskFab && fab?.focus()"
      >
        <form @submit.prevent="ask(sq)">
          <OwnAiTip v-if="ownAiTip" @close="closeOwnAiTip" />
          <p v-if="said" class="said">{{ said }}</p>
          <div class="ask-scopes sheet-scopes" role="group" :aria-label="t('timeline.askScopeLabel')">
            <button
              v-for="m in ASK_MODES"
              :key="m"
              type="button"
              class="scope-pill"
              :class="{ on: askScope === m }"
              :aria-pressed="askScope === m"
              @click="askScope = m"
            >
              {{ t(SCOPE_LABEL_KEY[m]) }}
            </button>
          </div>
          <div class="chips">
            <button v-for="s in SUGGEST" :key="s" type="button" class="chip" @click="ask(s)">
              {{ s }}
            </button>
          </div>
          <div class="row">
            <AskVoice
              v-if="talk"
              @heard="heard"
              @said="(s) => (said = s)"
              @fail="talkFailed"
              @pointerdown="hint = ''"
            />
            <input
              v-show="!talk"
              ref="input"
              v-model.trim="sq"
              type="search"
              enterkeyhint="send"
              :placeholder="t('timeline.askToday')"
            />
            <button
              v-if="canTalk"
              type="button"
              class="btn-ghost switch"
              :aria-label="talk ? t('timeline.typeInstead') : t('timeline.talkInstead')"
              @click="setTalk(!talk)"
            >
              <Icon :name="talk ? 'keyboard' : 'mic'" :size="22" />
            </button>
            <button
              v-show="!talk"
              class="btn-primary"
              :disabled="!sq"
              :aria-label="t('timeline.ask')"
            >
              <Icon name="sparkles" :size="18" />
            </button>
          </div>
          <p v-if="hint" class="hint">{{ hint }}</p>
          <RouterLink v-if="!DEMO && !ownAiTip" class="own-ai" to="/connect#ai">{{
            t("timeline.ownAi")
          }}</RouterLink>
        </form>
      </dialog>
      <button
        ref="fab"
        v-show="showAskFab"
        class="fab btn-primary"
        :aria-label="t('timeline.ask')"
        @click="openSheet"
      >
        <Icon name="sparkles" :size="24" />
      </button>
    </template>
  </main>
</template>

<style scoped>
.late {
  color: var(--muted);
  font-size: var(--fs-xs);
  text-align: center;
  margin: 0 0 var(--space-3);
}
/* sticky under the header on a wide screen (AppHeader: 45 px), a hairline under it so cards pass under an edge; --lift:
   up under the header, the day picker out of sight */
.find {
  position: sticky;
  top: 45px;
  background: var(--bg);
  padding: var(--space-3) 0;
  box-shadow: 0 1px 0 var(--line);
  margin-bottom: var(--space-3);
  z-index: 1;
  transform: translateY(calc(-1 * var(--lift, 0px)));
  will-change: transform;
}
/* the picker over the top on a phone: its picker exactly where the page's is in .find (12 px down, the search box 8 px
   under it), so the two swap unseen; up by --lift, out of sight */
.pull {
  display: none;
  position: fixed;
  top: 0;
  left: 0;
  right: 0;
  z-index: 2;
  padding: var(--space-3) max(var(--space-4), 50% - 430px + var(--space-4)) var(--space-2);
  background: var(--bg);
  border-bottom: 1px solid var(--line);
  visibility: hidden;
  transform: translateY(calc(-1 * var(--lift, 0px)));
  will-change: transform;
}
.cal {
  margin-left: auto;
  font-size: var(--fs-sm);
}
.q {
  display: flex;
  gap: 6px;
  margin-top: 8px;
}
.q button {
  white-space: nowrap;
}
.ask-scopes {
  display: flex;
  align-items: center;
  gap: 6px;
  overflow-x: auto;
  scrollbar-width: none;
  max-width: 100%;
}
.wide-scopes {
  padding-top: 8px;
}
.sheet-scopes {
  margin-bottom: var(--space-2);
}
.scope-pill {
  flex: none;
  min-height: 30px;
  padding: 4px 10px;
  border-radius: var(--radius-pill);
  border: 1px solid var(--line);
  background: var(--surface);
  color: var(--fg-2);
  font-size: var(--fs-xs);
  line-height: 1.2;
  white-space: nowrap;
}
.scope-pill.on {
  border-color: var(--accent);
  background: var(--accent-soft);
  color: var(--accent);
  font-weight: 500;
}
.ask-progress-row {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  flex-wrap: wrap;
}
.ask-progress-text {
  flex: 1 1 auto;
  min-width: 0;
  font-size: var(--fs-sm);
}
.ask-stop {
  flex: none;
  min-height: 32px;
  padding: 4px 12px;
  font-size: var(--fs-xs);
  white-space: nowrap;
}
.ask-partial {
  margin: var(--space-2) 0 0;
  font-size: var(--fs-xs);
}
.ask-stopped-note {
  margin: 0 0 var(--space-2);
  font-size: var(--fs-xs);
}
.ask-actions {
  margin-top: var(--space-3);
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.ask-actions:not(:has(.ask-reask)) {
  display: none;
}
.ask-reask,
.ask-again-narrow {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  min-height: 34px;
  padding: 5px 12px;
  font-size: var(--fs-xs);
  white-space: nowrap;
}
.ask-reask {
  border-color: var(--accent);
  color: var(--accent);
  background: var(--accent-soft);
}
.ask-again-narrow {
  display: none;
}
/* to one's own AI once the strip is closed: quiet, after the search bar's 问 AI or under the sheet's row */
.own-ai {
  display: flex;
  align-items: center;
  justify-content: center;
  color: var(--muted);
  font-size: var(--fs-sm);
  white-space: nowrap;
}
.q .own-ai {
  padding-left: var(--space-2);
}
.sheet .own-ai {
  width: fit-content;
  min-height: 44px;
  margin: 0 auto calc(-1 * var(--space-3));
  padding: 0 var(--space-3);
}
.find input {
  flex: 1;
  min-width: 0;
  padding: 7px 12px;
}
.find input:focus {
  border-color: var(--accent);
}
.tags {
  display: flex;
  gap: 6px;
  overflow-x: auto;
  scrollbar-width: none;
  padding-top: 8px;
}
/* the filter: white chips edged like the search box and the picker's buttons, accent once picked, so the row does
   not outshout the cards under it */
.tags .tag:not(.on) {
  background: var(--surface);
  color: var(--fg-2);
  box-shadow: inset 0 0 0 1px var(--line);
}
.tags .n {
  margin-left: 2px;
  color: var(--muted);
}
.tags .on .n {
  color: inherit;
}
.sort-bar {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  padding-top: 8px;
}
.sort-seg {
  display: inline-flex;
  background: var(--surface);
  border: 1px solid var(--line);
  border-radius: var(--radius-pill);
  padding: 2px;
}
.sort-btn {
  min-height: 28px;
  padding: 2px 12px;
  border: 0;
  border-radius: var(--radius-pill);
  background: transparent;
  color: var(--fg-2);
  font-size: var(--fs-xs);
}
.sort-btn.on {
  background: var(--accent);
  color: #fff;
  font-weight: 500;
}
.fuzzy-badge {
  font-size: var(--fs-xs);
  color: var(--warn);
  background: var(--warn-soft);
  padding: 2px 8px;
  border-radius: var(--radius-pill);
}
.rel-list {
  margin-top: var(--space-3);
}
/* a day: 10月24日 周六  3 段对话 — the strongest line of its section */
.continuation {
  display: grid;
  grid-template-columns: 16px 1fr;
  gap: 2px 6px;
  padding: 10px 0;
  color: var(--accent);
  font-size: var(--fs-sm);
  align-items: center;
}
.continuation strong {
  grid-column: 2;
  color: var(--fg);
  font-weight: 500;
  overflow-wrap: anywhere;
}
.day {
  font-size: var(--fs-lg);
  font-weight: 600;
  color: var(--fg);
  margin: var(--space-6) 0 var(--space-3);
}
.day .n {
  margin-left: var(--space-1);
  font-size: var(--fs-sm);
  font-weight: 400;
  color: var(--muted);
}
/* 另有 3 段零碎对话: a quiet line, not a card */
/* a silent stretch on the conversations' rail (ConversationItem's), the rail dashed: nothing was heard */
.gap {
  position: relative;
  display: flex;
  align-items: center;
  gap: var(--space-1);
  padding: 0 0 var(--space-3) 22px;
  color: var(--muted);
  font-size: var(--fs-sm);
}
.gap::before {
  content: "";
  position: absolute;
  left: 5px;
  top: 0;
  bottom: 0;
  border-left: 2px dashed var(--line);
}
.frags {
  display: flex;
  align-items: center;
  gap: var(--space-1);
  min-height: 44px;
  margin-top: calc(-1 * var(--space-3));
  padding: 0;
  border: 0;
  background: none;
  color: var(--muted);
}
.ask .x {
  float: right;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-width: 36px;
  padding: 0;
  margin: -8px -8px 0 0;
  color: var(--muted);
}
.answer {
  white-space: pre-wrap;
  margin-top: 4px;
}
/* 举报: under the answer, quiet, only in an app built with a report address */
.report {
  display: block;
  width: fit-content;
  margin: var(--space-2) 0 0 auto;
  font-size: var(--fs-xs);
  color: var(--muted);
}
/* the question, as a bubble on the right */
.said {
  width: fit-content;
  max-width: 85%;
  margin: var(--space-2) 0 var(--space-2) auto;
  padding: var(--space-2) var(--space-3);
  border-radius: var(--radius);
  background: var(--accent-soft);
  white-space: pre-wrap;
}
.meta {
  font-size: var(--fs-xs);
  color: var(--muted);
  font-variant-numeric: tabular-nums;
}
.more {
  display: block;
  margin: 16px auto;
}
/* the three steps, numbered in circles */
.start {
  margin-top: var(--space-3);
}
.start h2 {
  margin: 0 0 var(--space-3);
}
.start p {
  margin: 0 0 var(--space-4);
}
.start .acts {
  display: grid;
  gap: var(--space-2);
}
.start ol {
  list-style: none;
  counter-reset: step;
  padding: 0;
  margin: 0 0 var(--space-4);
  display: grid;
  gap: var(--space-3);
}
.start li {
  counter-increment: step;
  display: grid;
  grid-template-columns: 28px 1fr;
  column-gap: var(--space-3);
}
.start li::before {
  content: counter(step);
  grid-row: span 2;
  width: 28px;
  height: 28px;
  border-radius: 50%;
  background: var(--accent-soft);
  color: var(--accent);
  font-weight: 600;
  display: flex;
  align-items: center;
  justify-content: center;
}
.start li span {
  font-size: var(--fs-sm);
}
.start .btn {
  width: 100%;
}
/* the ask button: over the bottom right on a phone and inside the app, where it takes the place of the search bar's
   问 AI (a wide screen asks from the search bar) */
.fab {
  display: none;
  position: fixed;
  right: var(--space-4);
  bottom: calc(var(--space-4) + var(--tabbar));
  z-index: 3;
  width: 56px;
  height: 56px;
  padding: 0;
  border-radius: 50%;
  box-shadow: var(--shadow);
  align-items: center;
  justify-content: center;
}
.sheet[open] + .fab {
  display: none;
}
.chips {
  display: flex;
  gap: var(--space-2);
  overflow-x: auto;
  scrollbar-width: none;
  margin-bottom: var(--space-2);
}
.row {
  display: flex;
  gap: var(--space-2);
}
.row input {
  flex: 1;
  min-width: 0;
  min-height: 44px;
  padding: 0 var(--space-4);
  border-radius: var(--radius-pill);
}
.row input:focus {
  outline: none;
  border-color: var(--accent);
}
.row .btn-primary,
.row .switch {
  flex: none;
  width: 44px;
  padding: 0;
  border-radius: 50%;
  display: inline-flex;
  align-items: center;
  justify-content: center;
}
.row .switch {
  align-self: center;
  color: var(--fg-2);
}
.sheet form:has(.rec) .chips,
.sheet form:has(.rec) .sheet-scopes {
  visibility: hidden; /* under 松手发送，上移取消 */
}
/* the words heard so far while it is said: the question's bubble, the sheet growing upward with them */
.sheet .said {
  font-size: var(--fs-lg);
}
.sheet .hint {
  margin: var(--space-2) 0 0;
  font-size: var(--fs-sm);
  color: var(--muted);
  text-align: center;
}
/* the sheet: from the bottom edge, full width; the form fills it, so a tap on the dialog itself is the backdrop */
.sheet {
  width: 100%;
  max-width: none;
  margin: auto 0 0;
  padding: 0;
  border: 0;
  border-radius: 16px 16px 0 0;
  background: var(--surface);
  color: var(--fg);
}
@media (prefers-reduced-motion: no-preference) {
  .sheet[open] {
    animation: up 0.2s ease-out;
  }
}
@keyframes up {
  from {
    transform: translateY(100%);
  }
}
.sheet::backdrop {
  background: rgb(0 0 0 / 0.4);
}
.sheet form {
  padding: var(--space-4) var(--space-4) max(var(--space-4), env(safe-area-inset-bottom));
}
/* a phone and inside the app: the bar scrolls away with the page (the screen is for reading), the ask button shows */
@media (max-width: 600px) {
  .find {
    position: static;
    box-shadow: none;
    margin-bottom: 0;
    transform: none;
    will-change: auto;
  }
  .pull {
    display: block;
    padding-inline: var(--space-3);
  }
  .q button,
  .q .own-ai,
  .wide-tip,
  .wide-scopes {
    display: none;
  }
  .fab {
    display: inline-flex;
  }
  .ask-actions:not(:has(.ask-reask)) {
    display: flex;
  }
  .ask-again-narrow {
    display: inline-flex;
  }
  main {
    padding-top: var(
      --space-3
    ); /* no header above on a phone: the first card off the screen's edge */
    padding-bottom: 88px; /* the last conversation scrolls clear of the button */
  }
}
:global(.in-app .find) {
  position: static;
  box-shadow: none;
  margin-bottom: 0;
  transform: none;
  will-change: auto;
}
html.in-app .pull {
  display: block;
}
html.in-app .q button,
html.in-app .q .own-ai,
html.in-app .wide-tip,
html.in-app .wide-scopes {
  display: none;
}
html.in-app .fab {
  display: inline-flex;
}
html.in-app .ask-actions:not(:has(.ask-reask)) {
  display: flex;
}
html.in-app .ask-again-narrow {
  display: inline-flex;
}
html.in-app main {
  padding-top: var(--space-3);
  padding-bottom: 88px;
}
</style>
