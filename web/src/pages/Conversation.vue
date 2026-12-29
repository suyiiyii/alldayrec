<script setup lang="ts">
// One conversation: its title, time and people, its tags and sound tags (SoundTags, each with 不对), then two tabs. 摘要 (the default): how much recording it rests on, the
// summary (one sentence since prompt v11, the lead), topics with their points (a tap on a title folds it), todos,
// decisions, each person's points, 让 AI 做的事 (folded under its heading); speaker labels in what the model wrote read
// like the header's (labelText); ▶ on them plays about 10 s of the sentence they cite, its time opens 原文 there
// (QuoteAt). 原文: who spoke how much, the sentences, a player at the bottom that keeps the sentence playing lit and in
// view. The tab is in the query (?tab=transcript) so back and forward step through it; ?at=<time> or #<time> from
// another page opens 原文 there. A tap on a speaker's name (the header, 各人要点, a sentence's) opens their sheet: who
// they may be, a bit of their voice, a name to give them; ⋯ 改名 opens it from a list of them. The speaker
// suggestions, a new summary, 导出原文 (copy it all, a TXT or an SRT: lib/export.ts) and a correction are in the ⋯
// menu; a long press on a sentence copies it, stars it or fixes its speaker (RowMenu)
import {
  computed,
  nextTick,
  onMounted,
  onUnmounted,
  reactive,
  ref,
  useTemplateRef,
  watch,
} from "vue";
import { useRoute, useRouter } from "vue-router";
import AppHeader from "../components/AppHeader.vue";
import Avatar from "../components/Avatar.vue";
import Icon from "../components/Icon.vue";
import MediaFold from "../components/MediaFold.vue";
import PlayerBar from "../components/PlayerBar.vue";
import QuoteAt from "../components/QuoteAt.vue";
import RowMenu from "../components/RowMenu.vue";
import Scrubber, { type Stop } from "../components/Scrubber.vue";
import SoundTags from "../components/SoundTags.vue";
import SpeakerSheet from "../components/SpeakerSheet.vue";
import Timeline from "../components/Timeline.vue";
import TodoMarks from "../components/TodoMarks.vue";
import TranscriptRow from "../components/TranscriptRow.vue";
import { t } from "../i18n";
import {
  ApiError,
  errorTitle,
  fold,
  get,
  hhmm,
  hhmmss,
  labelSuggestions,
  mediaKind,
  minutes,
  post,
  type Conversation,
  type Feedback,
  type LabelSuggestions,
  type LiveState,
  type Row,
} from "../lib/api";
import { player, track, trackClose, trackOpen, trackSeek } from "../lib/audio";
import { accountZone } from "../lib/accountTime";
import { dayLabel } from "../lib/calendar";
import { hasNative, shareAudio } from "../lib/app";
import {
  AUDIO_MAX_MS,
  audioProgressText,
  audioSignal,
  audioUrl,
  audioWay,
  copyAll,
  download,
  fileName,
  hasWords,
  readAudio,
  save,
  toSrt,
  toTxt,
  type AudioFmt,
  type AudioProgress,
} from "../lib/export";
import { useDismiss } from "../lib/dismiss";
import { useSocket } from "../lib/socket";
import { useMutation } from "../lib/mutation";
import { personLink } from "../lib/people";
import { timeWeights } from "../lib/scrub";
import { labelText, likeness, speakerColor, speakerLabel } from "../lib/speakers";
import { loadStars } from "../lib/stars";
import { toast } from "../lib/toast";
import { gateReasonKey, isFolded, markConflict, markOf, restoreWithUndo, showGateReason } from "../lib/todos";
import { foldShare, rowAt, talkShare } from "../lib/track";

const props = defineProps<{ id: string }>();
const route = useRoute(),
  router = useRouter();
const c = ref<
    (Conversation & { rows: Row[]; timeline?: LiveState | null; feedback: Feedback[] }) | null
  >(null),
  missing = ref(false), // the server says there is none (404); not a load that failed
  failed = ref<{ msg: string; title: string } | null>(null); // the first load failed: the page has nothing to show
const s = computed(() => c.value?.summary ?? null);
// tenant media_view: a run played aloud (外放) or broadcast (广播/提示音) folded whatever its length, with 改回现场;
// else media rows as before
const view = computed(() => !!c.value?.media_view);
const kind = (r: Row) => (c.value ? mediaKind(c.value, r) : false);
const media = (r: Row) => !!kind(r);
const segs = computed(() => (view.value ? fold(c.value?.rows ?? [], kind, 1) : fold(c.value?.rows ?? [], media)));
// 改回现场 (on: the run's kind, media or broadcast) or its undo, 恢复为外放 (off: DELETE the mark), from..to the run's
// first and last row
async function setLive(from: string, to: string, on?: string) {
  try {
    const path = `/api/conversation/${encodeURIComponent(props.id)}/live`;
    await post(path, on ? { from, to, kind: on } : { from, to }, on ? "POST" : "DELETE");
    toast(t(on ? "conv.toLive" : "conv.unLive"));
    await reload();
  } catch (e) {
    toast((e as Error).message);
  }
}
const toLive = (rows: Row[], kind: string) => setLive(rows[0].start, rows.at(-1)!.start, kind);
// a mark shows where its run was, at its first row, with its undo.
// shortcut: found by its first row's exact start; a split, late merge or new transcript that moves it hides the undo
// (the mark still holds over redos): match the nearest row if that happens
const markAt = (r: Row) => (view.value ? s.value?.live_spans?.find((x) => x.from === r.start) : undefined);

// a reload that fails (the server restarting, the network) keeps what is shown; the socket's resync loads it again
watch(markConflict, load);
watch(accountZone, () => { if (c.value) void load(); });
async function load(): Promise<void> {
  const id = props.id, zone = accountZone.value;
  try {
    const x = await get<NonNullable<typeof c.value>>(`/api/conversation/${encodeURIComponent(id)}`);
    if (id !== props.id) return; // another conversation opened meanwhile (back/forward): not its
    if (zone !== accountZone.value) return load();
    c.value = x;
    if (x.id !== id) {
      await router.replace({ path: `/c/${encodeURIComponent(x.id)}`, query: route.query, hash: route.hash });
      return;
    }
    missing.value = false;
    failed.value = null;
    trackOpen(Date.parse(x.start), Date.parse(x.end), source.value || own.value);
  } catch (e) {
    if (id !== props.id) return;
    if (e instanceof ApiError && e.status === 404) missing.value = true;
    else if (!c.value) failed.value = { msg: (e as Error).message, title: errorTitle(e) };
  }
}

// the device whose audio the player plays: its own, or one that stood by in the same place (colocate.py: its audio
// is kept, not transcribed), from where the player is
const own = computed(() => c.value?.device ?? c.value?.rows.find((r) => r.source)?.source ?? "");
const source = ref("");
function playOf(d: string) {
  const at = track.at;
  source.value = d === own.value ? "" : d;
  trackOpen(track.from, track.to, d);
  trackSeek(at, true);
}

// 让 AI 做的事 folds to its heading. The summary's topics ("s<i>") show their points until a tap folds them, the live
// ones ("l<i>") fold to their time and title until a tap opens them; flipped: the ones tapped, which stay so across
// the tabs, until another conversation
const aiOpen = ref(false);
const foldedOpen = ref(false);
const gateOn = computed(() => c.value?.todo_gate === "on");
const visibleTodos = computed(() => (s.value?.todos ?? []).filter((td) => !isFolded(td, gateOn.value)));
const foldedTodos = computed(() => (s.value?.todos ?? []).filter((td) => isFolded(td, gateOn.value)));
const restoring = reactive(new Set<string>());
async function restoreTodo(id: string) {
  if (restoring.has(id)) return;
  restoring.add(id);
  try {
    await restoreWithUndo(id, t("conv.gate.restoredToast"));
  } catch (e) {
    toast((e as Error).message);
  } finally {
    restoring.delete(id);
  }
}
const flipped = reactive(new Set<string>());
const shown = (k: string) => flipped.has(k) !== k.startsWith("s");
const flip = (k: string) => void (flipped.has(k) ? flipped.delete(k) : flipped.add(k));
const allOpen = (p: string, n: number) => [...Array(n).keys()].every((i) => shown(p + i));
function flipAll(p: string, n: number) {
  const open = !allOpen(p, n);
  for (let i = 0; i < n; i++) if (shown(p + i) !== open) flip(p + i);
}
// what the model wrote, its S<n> as the header says them
const said = (x: string) => labelText(x, c.value?.participants);
const clip = (x: string) => (x.length > 16 ? x.slice(0, 15) + "…" : x); // a place's quote: one line with its time at 390 px

// the tabs
type Tab = "summary" | "transcript";
const tab = computed<Tab>(() =>
  route.query.tab === "transcript" || (!route.query.tab && route.hash) ? "transcript" : "summary",
);
const setTab = (t: Tab) =>
  t === tab.value ? Promise.resolve() : router.push({ query: t === "transcript" ? { tab: t } : {} });

// the sentence the player is at (lit): once it has played or been moved, or jumped to (the first one too, where the
// player starts)
const starts = computed(() => (c.value?.rows ?? []).map((r) => Date.parse(r.start)));
const jumped = ref(false);
const hit = computed(() =>
  track.playing || track.at !== track.from || jumped.value
    ? (c.value?.rows[Math.max(0, rowAt(starts.value, track.at))]?.start ?? "")
    : "",
);
const rowEl = (start: string) => document.querySelector(`[data-start="${CSS.escape(start)}"]`);
const seekRow = (r: Row) => trackSeek(Date.parse(r.start), true);
const rowMenu = useTemplateRef("rowMenu");
const press = (r: Row, x: number, y: number) => rowMenu.value?.open(r, x, y, c.value);
const reload = () => Promise.all([load(), loadSug()]); // a sentence's speaker fixed or put back
// a time on the summary (or a suggestion): 原文 at that sentence, playing from it (a summary item's, or a link from
// another page: only standing there, lit)
async function listen(at: string | null, start = true) {
  if (!at) return;
  trackSeek(Date.parse(at), start); // first: inside the tap, where iOS lets the audio start
  if (import.meta.env.MODE === "demo" && start) return; // no recordings (src/demo.ts): it said so, the page stays
  jumped.value = true;
  await setTab("transcript");
  await nextTick();
  if (hit.value) rowEl(hit.value)?.scrollIntoView({ block: "center", behavior: start ? "smooth" : "auto" });
}
const jump = (at: string) => listen(at, false);
watch(hit, async (h) => {
  if (!h || !track.playing || !track.follow || tab.value !== "transcript") return;
  await nextTick();
  rowEl(h)?.scrollIntoView({ block: "center", behavior: "smooth" });
});
// a scroll by hand stops the page following the player, until the next seek (the slider is not one)
const byHand = (e: Event) => {
  if (!(e.target as Element | null)?.closest?.(".player")) track.follow = false;
};
onMounted(() => {
  void loadStars().catch(() => {});
  addEventListener("wheel", byHand, { passive: true });
  addEventListener("touchmove", byHand, { passive: true });
});
onUnmounted(() => {
  removeEventListener("wheel", byHand);
  removeEventListener("touchmove", byHand);
  stopAudioExport();
  trackClose();
});

// the fast-scroll rail on 原文: a stop per sentence (a fold of media rows: one), each as long as the time to the next,
// so the rail reads as the conversation's clock; drawn in 5-minute segments. Not by speaker turns: a monologue would be
// one stop and a quick exchange hundreds, and one remembers "about twenty minutes in" more than "the 37th turn"
const scrubStops = computed<Stop[]>(() => {
  const from = Date.parse(c.value?.start ?? ""),
    firsts = segs.value.map((g) => (g.k === "row" ? g.r : g.rows[0])),
    at = firsts.map((r) => Date.parse(r.start)),
    ws = timeWeights(at, Date.parse(c.value?.end ?? ""));
  return firsts.map((r, i) => ({
    start: r.start,
    w: ws[i],
    group: Math.floor((at[i] - from) / 300_000),
    time: hhmmss(r.start_local ?? r.start),
    title: r.text,
    sub: r.speaker ? speakerLabel(r.speaker) : undefined,
  }));
});
function scrubTo(s: Stop) {
  track.follow = false; // the player no longer pulls the page back to its sentence
  const el = rowEl(s.start),
    head = document.querySelector("header")?.getBoundingClientRect().bottom ?? 0;
  if (el)
    scrollTo({ top: el.getBoundingClientRect().top + scrollY - Math.max(0, head) - 8, behavior: "instant" });
}

// who spoke how much (not counting media played aloud); tiny anonymous labels fold into one 其他
const share = computed(() => foldShare(talkShare((c.value?.rows ?? []).filter((r) => !media(r)))));
const pct = (x: number) => `${Math.max(1, Math.round(x * 100))}%`;

// suggestions for the labels (names they were called, merges, voices like a named speaker): applied only by a click
const sug = ref<LabelSuggestions | null>(null);
async function loadSug() {
  sug.value = await labelSuggestions(props.id);
}
const anon = (p: string) => /^S(\d+|\?)$/.test(p);
const allMerges = ref(false);
const sugCount = computed(() =>
  sug.value
    ? sug.value.names.length + sug.value.merge.length + sug.value.like.length + sug.value.elsewhere.length
    : 0,
);

// the ⋯ menu and the panel it opened
const menu = ref(false),
  panel = ref<"" | "sug" | "note" | "export" | "audio">("");
useDismiss(menu, useTemplateRef("more"));
function open(p: typeof panel.value) {
  menu.value = false;
  panel.value = p;
}

const speaker = useTemplateRef("speaker"); // a speaker's sheet (SpeakerSheet)

// 导出音频 (lib/export.ts audioWay): in an older iOS app over https the file is fetched first (audio.file), then shared
const audioTo = audioWay(navigator.userAgent, location.protocol === "https:", hasNative());
const audio = ref<{ fmt: AudioFmt; file?: File; progress?: AudioProgress } | null>(null);
// The export going on (one at a time): its wait's timer and its abort. Leaving the conversation or the page stops it;
// its late answers then clear or report nothing.
let audioRun: { abort: AbortController; ticker: number } | null = null;
function stopAudioExport() {
  if (!audioRun) return;
  clearInterval(audioRun.ticker);
  audioRun.abort.abort();
  audioRun = null;
}
async function exportAudio(fmt: AudioFmt) {
  const x = c.value!;
  if (import.meta.env.MODE === "demo") return toast(t("err.code.demo")); // the online demo has no recordings
  if (x.audio_available === false) return toast(t("exportAudio.unavailable"));
  if (Date.parse(x.end) - Date.parse(x.start) > AUDIO_MAX_MS) return toast(t("exportAudio.tooLong"));
  const url = audioUrl(x.id, fmt);
  if (audioTo === "download") {
    toast(t("exportAudio.downloading"), { ms: 6000 }); // the m4a is encoded whole before the first byte: nothing shows meanwhile
    return download(url, fileName(x, fmt));
  }
  if (audioTo === "app") return shareAudio(x.id, fmt);
  if (audioTo === "browser") return toast(t("export.openInBrowser"), { ms: 6000 });
  if (audioTo === "update") return toast(t("exportAudio.update"), { ms: 6000 });
  stopAudioExport();
  audio.value = { fmt, progress: { phase: "generating", seconds: 0 } };
  const run = { abort: new AbortController(), ticker: 0 };
  audioRun = run;
  const mine = () => audioRun === run;
  const started = Date.now();
  const stopTick = () => clearInterval(run.ticker);
  run.ticker = window.setInterval(() => {
    if (mine() && audio.value?.fmt === fmt && audio.value.progress?.phase === "generating")
      audio.value.progress = { phase: "generating", seconds: Math.floor((Date.now() - started) / 1000) };
  }, 1000);
  try {
    const r = await fetch(url, { signal: audioSignal(run.abort) });
    if (!r.ok) throw new Error(String(r.status));
    stopTick(); // headers arrived: the bytes now, no more seconds
    const blob = await readAudio(r, (bytes, total) => {
      if (mine() && audio.value?.fmt === fmt && x.id === c.value?.id)
        audio.value.progress = { phase: "downloading", bytes, total };
    });
    const file = new File([blob], fileName(x, fmt), { type: r.headers.get("content-type") ?? "" });
    if (mine() && audio.value?.fmt === fmt && x.id === c.value?.id) audio.value = { fmt, file };
  } catch (e) {
    if (!mine()) return; // left the conversation or the page: its own abort says nothing here
    audio.value = null;
    const code = (e as Error).message;
    toast(t(code === "410" ? "exportAudio.unavailable" : code === "413" ? "exportAudio.tooLong" : "exportAudio.failed"));
  } finally {
    stopTick();
    if (mine()) audioRun = null;
  }
}
async function shareFile(file: File) {
  try {
    await navigator.share({ files: [file] });
    audio.value = null;
  } catch (e) {
    if ((e as Error).name !== "AbortError") toast(t("exportAudio.failed"));
  }
}

watch(
  () => props.id,
  async () => {
    c.value = null;
    missing.value = false;
    failed.value = null;
    jumped.value = false;
    source.value = "";
    aiOpen.value = false;
    foldedOpen.value = false;
    flipped.clear();
    sug.value = null;
    allMerges.value = false;
    panel.value = "";
    stopAudioExport();
    audio.value = null;
    speaker.value?.close();
    void loadSug();
    await load();
    await nextTick();
    const at = route.query.at || decodeURIComponent(route.hash.slice(1)); // ?at= (a todo's sentence) or #<time>
    if (typeof at === "string" && at) void listen(at, false);
  },
  { immediate: true },
);
useSocket((m) => {
  if (m.type === "conversation_removed" && m.id === props.id) {
    void router.replace({ path: `/c/${encodeURIComponent(m.new)}`, query: route.query, hash: route.hash });
  } else if (m.type === "conversation" && m.id === props.id) {
    void reload();
  }
  if (m.type === "summary" && m.conversation === props.id) {
    load();
    loadSug();
  }
}, load);

const { busy: regenerating, error: regenError, detail: regenDetail, run: runRegen } = useMutation();
async function regen() {
  menu.value = false;
  await runRegen(async () => {
    await post(`/api/conversation/${props.id}/summarize`);
    toast(t("conv.regenerating"));
    await load();
  });
}
// who wrote the summary, when: on 重新生成's title, not on the page
const made = computed(() =>
  s.value?.model
    ? t(s.value.via === "live" ? "conv.madeLive" : "conv.made", {
        at: (s.value.created_at ?? "").slice(5, 16).replace("T", " "),
        model: s.value.model,
      })
    : "",
);

// a correction in the owner's words, kept for a later read-back across many of them
const note = ref("");
const { busy: sending, error: noteError, detail: noteDetail, run: runNote } = useMutation();
async function sendNote() {
  if (!note.value.trim()) return;
  await runNote(async () => {
    c.value!.feedback = await post<Feedback[]>(`/api/conversation/${props.id}/feedback`, {
      text: note.value.trim(),
    });
    note.value = "";
    toast(t("conv.noteThanks"));
  });
}

const named = (p: string) => p !== "我" && !anon(p);
// A bad recording splits into dozens of speakers: past 8 the row folds to the named ones and the first few
const FOLD = 8;
const allPeople = ref(false);
const people = computed(() => {
  const all = c.value?.participants ?? [];
  if (all.length <= FOLD || allPeople.value) return { shown: all, more: 0 };
  const shown = [...all.filter(named), ...all.filter((p) => !named(p))].slice(0, 6);
  return { shown, more: all.length - shown.length };
});
const labels = computed(() =>
  (c.value?.participants ?? []).filter((p) => p !== "我" && p !== "S?"),
);
const canEdit = (p?: string | null) => !!p && labels.value.includes(p);
// a speaker's sheet, for the label tapped, or "" for the list ⋯ 改名 opens
function edit(label: string) {
  menu.value = false;
  void speaker.value?.open(label);
}
</script>

<template>
  <AppHeader />
  <main :class="{ playing: tab === 'transcript' || track.playing }">
    <div class="top">
      <RouterLink class="back" to="/"><Icon name="chevron-left" :size="18" />{{ t("conv.all") }}</RouterLink>
      <div v-if="c" ref="more" class="more">
        <button
          class="btn-ghost"
          :aria-label="t('conv.more')"
          aria-haspopup="menu"
          :aria-expanded="menu"
          @click="menu = !menu"
        >
          <Icon name="more-horizontal" />
        </button>
        <div v-if="menu" class="menu" role="menu">
          <button role="menuitem" :disabled="!labels.length" @click="edit('')">
            <Icon name="user" :size="18" />{{ t("conv.rename") }}
          </button>
          <button role="menuitem" :disabled="!sugCount" @click="open('sug')">
            <Icon name="users" :size="18" />{{ t("conv.sug")
            }}<span class="n">{{ sugCount || t("conv.none") }}</span>
          </button>
          <button role="menuitem" :disabled="regenerating" :title="made" @click="regen">
            <Icon name="sparkles" :size="18" />{{ t("conv.regen") }}
          </button>
          <button role="menuitem" @click="open('export')">
            <Icon name="upload" :size="18" />{{ t("export.menu") }}
          </button>
          <button role="menuitem" @click="open('audio')">
            <Icon name="music" :size="18" />{{ t("exportAudio.menu") }}
          </button>
          <button role="menuitem" @click="open('note')">
            <Icon name="alert-circle" :size="18" />{{ t("conv.note") }}
          </button>
        </div>
      </div>
    </div>
    <div v-if="missing" class="empty">
      <Icon name="message-circle" :size="48" />{{ t("conv.missing") }}
      <RouterLink class="btn btn-primary" to="/">{{ t("conv.seeAll") }}</RouterLink>
    </div>
    <template v-else-if="c">
      <h1>
        {{ s?.status === "done" ? s.title || t("conv.untitled") : t("conv.at", { t: hhmm(c.start_local ?? c.start) }) }}
      </h1>
      <div class="muted meta">
        {{ dayLabel((c.start_local ?? c.start).slice(0, 10)) }} {{ hhmm(c.start_local ?? c.start) }}–{{ hhmm(c.end_local ?? c.end) }} ·
        {{ t("common.min", { n: minutes(c) }) }}
        <span v-if="c.timezone_warning"> · {{ t("convItem.timezoneWarning") }}</span>
      </div>
      <div v-if="c.participants.length" class="people">
        <template v-for="p in people.shown" :key="p">
          <button v-if="canEdit(p)" class="person" :class="{ named: named(p) }" @click="edit(p)">
            <Avatar :name="p" :size="32" />{{ speakerLabel(p) }}
          </button>
          <span v-else class="person"><Avatar :name="p" :size="32" />{{ speakerLabel(p) }}</span>
        </template>
        <button v-if="people.more" class="btn-ghost more" @click="allPeople = true">
          {{ t("conv.morePeople", { n: people.more }) }}
        </button>
        <button v-else-if="allPeople" class="btn-ghost more" @click="allPeople = false">
          {{ t("conv.less") }}
        </button>
      </div>
      <div v-if="s?.tags?.length" class="tags">
        <RouterLink
          v-for="t in s.tags"
          :key="t"
          class="chip"
          :to="{ path: '/', query: { tag: t } }"
          >{{ t }}</RouterLink
        >
      </div>
      <SoundTags v-if="c.sounds" :s="c.sounds" :conv="c.id" editable />

      <section v-if="panel === 'sug' && sug" class="card panel sug">
        <div class="phead">
          <h3>
            {{ t("conv.sug") }} <span class="hint">{{ t("conv.sugHint") }}</span>
          </h3>
          <button class="btn-ghost x" :aria-label="t('conv.close')" @click="panel = ''"><Icon name="x" /></button>
        </div>
        <ul class="items">
          <li v-for="h in sug.names" :key="`n${h.who}${h.name}${h.at}`">
            <span class="who">{{ speakerLabel(h.who) }}</span
            >{{ t(`conv.hint.${h.kind}`, { by: speakerLabel(h.by), name: h.name }) }}<template
              v-if="h.canon !== h.name"
              >{{ t("conv.aliasOf", { name: h.name, canon: h.canon }) }}</template
            >
            <a class="at" :href="'#' + h.at" @click.prevent="listen(h.at)"
              ><Icon name="play" :size="12" />{{ hhmmss(c.rows.find((r) => r.start === h.at)?.start_local ?? h.at) }}</a
            >
            <button v-if="anon(h.who)" :disabled="speaker?.saving" @click="speaker?.suggest(h.who, h.canon)">
              {{ t("conv.renameTo", { name: h.canon }) }}
            </button>
            <button v-else-if="h.canon === h.name" :disabled="speaker?.saving" @click="speaker?.alias(h.name, h.who)">
              {{ t("conv.saveAlias", { who: h.who }) }}
            </button>
            <div class="quote">{{ t("conv.quote", { q: h.quote }) }}</div>
          </li>
          <li v-for="l in sug.like" :key="`l${l.who}`">
            <button v-if="sug.clips[l.who]" class="play" :title="t('conv.hear')" @click="speaker?.hear(l.who)">
              <Icon :name="player.playing === `${id}|${l.who}` ? 'square' : 'play'" :size="14" /></button
            ><span class="who">{{ speakerLabel(l.who) }}</span
            >{{ t("conv.like", { likeness: likeness(l.score), name: l.name }) }}
            <button :disabled="speaker?.saving" @click="speaker?.suggest(l.who, l.name)">
              {{ t("conv.isName", { name: l.name }) }}
            </button>
          </li>
          <li v-for="e in sug.elsewhere" :key="`e${e.who}${e.name}`">
            <button v-if="sug.clips[e.who]" class="play" :title="t('conv.hear')" @click="speaker?.hear(e.who)">
              <Icon :name="player.playing === `${id}|${e.who}` ? 'square' : 'play'" :size="14" /></button
            ><span class="who">{{ speakerLabel(e.who) }}</span
            >{{ t("conv.elsewhere", { n: e.convs, name: e.name }, e.convs) }}
            <button :disabled="speaker?.saving" @click="speaker?.suggest(e.who, e.name)">
              {{ t("conv.renameTo", { name: e.name }) }}
            </button>
          </li>
          <li v-for="m in allMerges ? sug.merge : sug.merge.slice(0, 5)" :key="`m${m.from}${m.to}`">
            <span class="who"
              ><template v-for="(l, j) in [m.from, m.to]" :key="l"
                >{{ j ? t("conv.and") : "" }}<button
                  v-if="sug.clips[l]"
                  class="play"
                  :title="t('conv.hearWho', { who: speakerLabel(l) })"
                  @click="speaker?.hear(l)"
                >
                  <Icon :name="player.playing === `${id}|${l}` ? 'square' : 'play'" :size="14" /></button
                >{{ speakerLabel(l) }}</template
              ></span
            >{{
              t("conv.same", {
                why: m.name
                  ? t("conv.sameName", { name: m.name })
                  : t("conv.sameVoice", { likeness: likeness(m.score ?? 0) }),
              })
            }}
            <button :disabled="speaker?.saving" @click="speaker?.rename(m.from, m.to)">
              {{ t("conv.mergeInto", { to: speakerLabel(m.to) }) }}
            </button>
          </li>
          <li v-if="sug.merge.length > 5 && !allMerges">
            <button class="btn-ghost" @click="allMerges = true">
              {{ t("conv.moreMerges", sug.merge.length - 5) }}
            </button>
          </li>
        </ul>
      </section>

      <section v-if="panel === 'export'" class="card panel export">
        <div class="phead">
          <h3>{{ t("export.menu") }}</h3>
          <button class="btn-ghost x" :aria-label="t('conv.close')" @click="panel = ''"><Icon name="x" /></button>
        </div>
        <button class="btn-primary" :disabled="!hasWords(c)" @click="copyAll(toTxt(c))">
          <Icon name="copy" :size="18" />{{ t("export.copyAll") }}
        </button>
        <button class="btn" :disabled="!hasWords(c)" @click="save(fileName(c, 'txt'), toTxt(c))">
          <Icon name="upload" :size="18" />{{ t("export.txt") }}
        </button>
        <button class="btn" :disabled="!hasWords(c)" @click="save(fileName(c, 'srt'), toSrt(c))">
          <Icon name="captions" :size="18" />{{ t("export.srt") }}
        </button>
        <p class="muted">{{ t(hasWords(c) ? "export.hint" : "export.nothing") }}</p>
      </section>

      <section v-if="panel === 'audio'" class="card panel export">
        <div class="phead">
          <h3>{{ t("exportAudio.menu") }}</h3>
          <button class="btn-ghost x" :aria-label="t('conv.close')" @click="panel = ''"><Icon name="x" /></button>
        </div>
        <button v-if="audio?.file" class="btn-primary" @click="shareFile(audio.file)">
          <Icon name="upload" :size="18" />{{ t("exportAudio.ready") }}
        </button>
        <template v-else>
          <button class="btn-primary" :disabled="!!audio" @click="exportAudio('m4a')">
            <Icon name="music" :size="18" />{{ t(audio?.fmt === "m4a" ? "exportAudio.preparing" : "exportAudio.m4a") }}
          </button>
          <button v-if="audioTo !== 'share'" class="btn" :disabled="!!audio" @click="exportAudio('wav')">
            {{ t(audio?.fmt === "wav" ? "exportAudio.preparing" : "exportAudio.wav") }}
          </button>
        </template>
        <p v-if="audio?.progress" class="audio-progress" role="status" aria-live="polite">{{ audioProgressText(audio.progress) }}</p>
        <p class="muted">{{ t("exportAudio.hint") }}</p>
      </section>

      <section v-if="panel === 'note'" class="card panel note">
        <div class="phead">
          <h3>{{ t("conv.note") }}</h3>
          <button class="btn-ghost x" :aria-label="t('conv.close')" @click="panel = ''"><Icon name="x" /></button>
        </div>
        <textarea
          v-model="note"
          rows="3"
          :placeholder="t('conv.notePlaceholder')"
        ></textarea>
        <button class="btn-primary" :disabled="sending || !note.trim()" @click="sendNote">
          {{ t("conv.noteSend") }}
        </button>
        <p v-if="noteError" class="bad" role="alert" :title="noteDetail">{{ noteError }}</p>
        <div v-for="(f, i) in c.feedback" :key="i" class="muted said">
          {{ f.at.slice(5, 16).replace("T", " ") }} {{ f.text }}
        </div>
      </section>

      <p v-if="speaker?.error" class="bad" role="alert" :title="speaker.detail">{{ speaker.error }}</p>
      <p v-if="regenError" class="bad" role="alert" :title="regenDetail">{{ regenError }}</p>

      <div class="tabs" role="tablist">
        <button role="tab" :aria-selected="tab === 'summary'" @click="setTab('summary')">
          {{ t("conv.summary") }}
        </button>
        <button role="tab" :aria-selected="tab === 'transcript'" @click="setTab('transcript')">
          {{ t("conv.transcript")
          }}<span class="n">{{ t("conv.sentences", c.rows.length) }}</span>
        </button>
      </div>

      <template v-if="tab === 'summary'">
        <button v-if="c.speech_s != null" class="chip origin" @click="setTab('transcript')">
          <Icon name="volume-2" :size="14" />{{
            t("conv.origin", { min: Math.max(1, Math.round(c.speech_s / 60)), n: c.sentences }, c.sentences)
          }}
        </button>
        <template v-if="s?.status === 'done'">
          <section v-if="s.place?.label" class="card place">
            <div class="where">
              <Icon name="map-pin" :size="16" />{{
                t("conv.place.maybe", {
                  place:
                    t(`conv.place.labels.${s.place.label}`) +
                    (s.place.detail ? ` · ${s.place.detail}` : ""),
                })
              }}
            </div>
            <ul class="why">
              <li v-for="(e, i) in s.place.evidence" :key="i">
                <template v-if="e.kind === 'sound'">{{
                  t(`conv.place.sound.${e.event}`, { n: e.minutes })
                }}</template>
                <template v-else
                  >{{
                    e.who === "我" ? t("conv.place.you") : t("conv.place.said", { who: speakerLabel(e.who) })
                  }}「{{ clip(said(e.text)) }}」<QuoteAt :at="e.at" :c="c" @jump="jump"
                /></template>
              </li>
            </ul>
            <div class="hint">{{ t("conv.place.hint") }}</div>
          </section>
          <div v-if="s.summary" class="card summary">{{ said(s.summary) }}</div>
          <div v-else-if="!s.model" class="card muted">{{ t("conv.tooShort") }}</div>
          <section v-if="s.topics?.length" class="card">
            <div class="hrow">
              <h3>{{ t("conv.topics") }}</h3>
              <button
                v-if="s.topics.length > 1"
                class="btn-ghost all"
                @click="flipAll('s', s.topics.length)"
              >
                {{ allOpen("s", s.topics.length) ? t("conv.foldAll") : t("conv.openAll") }}
              </button>
            </div>
            <div v-for="(tp, i) in s.topics" :key="i" class="topic">
              <button class="fold" :aria-expanded="shown('s' + i)" @click="flip('s' + i)">
                <Icon
                  :name="shown('s' + i) ? 'chevron-down' : 'chevron-right'"
                  :size="16"
                /><b>{{ said(tp.title) }}</b></button
              ><QuoteAt :at="tp.at" :c="c" @jump="jump" />
              <ul v-if="shown('s' + i)" class="points">
                <li v-for="p in tp.points" :key="p">{{ said(p) }}</li>
              </ul>
            </div>
          </section>
          <section v-if="s.todos?.length" class="card">
            <h3>{{ t("conv.todos") }}</h3>
            <ul v-if="visibleTodos.length" class="items">
              <li v-for="(td, i) in visibleTodos" :key="td.id ?? i" class="todo">
                <TodoMarks v-if="td.id" :id="td.id" :mark="td.mark" />
                <div class="body">
                  <div><small v-if="td.revised" class="muted">{{ t("common.revised") }} · </small>{{ td.revised ? td.text : said(td.text) }}</div>
                  <div class="sub">
                    <span class="who"
                      ><Avatar :name="td.owner" :size="20" />{{
                        td.owner ? speakerLabel(td.owner) : t("common.unknown")
                      }}{{ td.to ? ` → ${speakerLabel(td.to)}` : "" }}</span
                    ><span v-if="td.due" class="due"
                      >{{ td.due }}{{ td.due_date ? " · " + td.due_date.slice(5) : ""
                      }}{{ td.due_certainty === "tentative" ? " · " + t("todoItem.tentative") : "" }}</span
                    ><QuoteAt :at="td.at" :c="c" @jump="jump" /><span v-if="markOf(td)" :class="{ done: markOf(td) === 'done' }">{{ t(`conv.marked.${markOf(td)}`) }}</span>
                  </div>
                  <div v-if="td.quote" class="quote">{{ t("conv.quote", { q: td.quote }) }}</div>
                  <div v-if="td.unsupported" class="unsupported">{{ t("conv.unsupported") }}</div>
                  <RouterLink
                    v-if="td.done_hint && !markOf(td)"
                    class="hint"
                    :to="{ path: `/c/${td.done_hint.conv}`, query: { tab: 'transcript', at: td.done_hint.at } }"
                    >{{ t("todoItem.maybeDone", { q: t("conv.quote", { q: td.done_hint.quote ?? "" }) }) }}</RouterLink
                  >
                  <RouterLink
                    v-if="td.auto && (!markOf(td) || markOf(td) === 'dismiss')"
                    class="hint"
                    :to="td.auto.conv ? { path: `/c/${td.auto.conv}`, query: td.auto.at ? { tab: 'transcript', at: td.auto.at } : {} } : '/todos'"
                    >{{ t("autoTodos.why", { kind: t(`autoTodos.${td.auto.kind}`), reason: td.auto.reason }) }}</RouterLink
                  >
                </div>
              </li>
            </ul>
            <div v-if="foldedTodos.length" class="folded-todos" :class="{ alone: !visibleTodos.length }">
              <button class="fold folded-toggle" :aria-expanded="foldedOpen" @click="foldedOpen = !foldedOpen">
                <Icon :name="foldedOpen ? 'chevron-down' : 'chevron-right'" :size="16" />{{
                  t("conv.gate.foldedCount", { n: foldedTodos.length }, foldedTodos.length)
                }}
              </button>
              <ul v-if="foldedOpen" class="items folded-list">
                <li v-for="(td, i) in foldedTodos" :key="td.id ?? i" class="todo folded-item">
                  <div class="body">
                    <div class="folded-top">
                      <div class="folded-text"><small v-if="td.revised" class="muted">{{ t("common.revised") }} · </small>{{ td.revised ? td.text : said(td.text) }}</div>
                      <button
                        v-if="td.id"
                        class="btn-ghost restore-btn"
                        :disabled="restoring.has(td.id)"
                        @click="restoreTodo(td.id)"
                      >
                        {{ t("conv.gate.restore") }}
                      </button>
                    </div>
                    <div class="sub">
                      <span v-if="td.gate" class="gate-tag">{{ t(gateReasonKey(td.gate)) }}</span>
                      <span
                        v-if="showGateReason(td.gate, t(gateReasonKey(td.gate)))"
                        class="gate-reason"
                        >{{ td.gate!.reason }}</span
                      >
                      <span class="who"
                        ><Avatar :name="td.owner" :size="18" />{{
                          td.owner ? speakerLabel(td.owner) : t("common.unknown")
                        }}{{ td.to ? ` → ${speakerLabel(td.to)}` : "" }}</span
                      ><span v-if="td.due" class="due">{{ td.due }}</span><QuoteAt :at="td.at" :c="c" @jump="jump" />
                    </div>
                    <div v-if="td.quote" class="quote">{{ t("conv.quote", { q: td.quote }) }}</div>
                  </div>
                </li>
              </ul>
            </div>
          </section>
          <section v-if="s.decisions?.length" class="card">
            <h3>{{ t("conv.decisions") }}</h3>
            <ul class="items">
              <li v-for="(d, i) in s.decisions" :key="i">
                {{ said(d.text) }}<QuoteAt :at="d.at" :c="c" @jump="jump" />
                <div v-if="d.quote" class="quote">{{ t("conv.quote", { q: d.quote }) }}</div>
                <div v-if="d.unsupported" class="unsupported">{{ t("conv.unsupported") }}</div>
              </li>
            </ul>
          </section>
          <section v-if="s.people?.length" class="card">
            <h3>{{ t("conv.people") }}</h3>
            <div v-for="p in s.people" :key="p.who" class="points-of">
              <div class="who">
                <Avatar :name="p.who" />
                <button v-if="canEdit(p.who)" class="name" @click="edit(p.who)">{{ speakerLabel(p.who) }}</button>
                <RouterLink v-else-if="named(p.who)" :to="personLink(p.who)">{{ p.who }}</RouterLink>
                <span v-else>{{ speakerLabel(p.who) }}</span>
              </div>
              <ul class="points">
                <li v-for="(x, i) in p.points" :key="x">
                  {{ said(x) }}<QuoteAt :at="p.points_at?.[i]" :c="c" @jump="jump" />
                </li>
              </ul>
            </div>
          </section>
          <section v-if="s.ai_requests?.length" class="card">
            <h3>
              <button class="fold" :aria-expanded="aiOpen" @click="aiOpen = !aiOpen">
                <Icon :name="aiOpen ? 'chevron-down' : 'chevron-right'" :size="16" />{{
                  t("conv.aiRequests", { n: s.ai_requests.length })
                }}
              </button>
            </h3>
            <ul v-if="aiOpen" class="items ai">
              <li v-for="(r, i) in s.ai_requests" :key="i">
                {{ said(r.text) }}<QuoteAt :at="r.at" :c="c" @jump="jump" />
              </li>
            </ul>
          </section>
        </template>
        <div v-else-if="s?.status === 'failed'" class="card bad failed">
          <span :title="s.error ?? ''">{{ t("conv.failed") }}</span>
          <button :disabled="regenerating" @click="regen">{{ t("conv.regenShort") }}</button>
        </div>
        <div v-else class="card muted">{{ t("api.summaryPending") }}</div>
        <section v-if="c.timeline?.topics.length" class="card">
          <div class="hrow">
            <h3>{{ t("conv.liveTopics") }}</h3>
            <button
              v-if="c.timeline.topics.length > 1"
              class="btn-ghost all"
              @click="flipAll('l', c.timeline.topics.length)"
            >
              {{ allOpen("l", c.timeline.topics.length) ? t("conv.foldAll") : t("conv.openAll") }}
            </button>
          </div>
          <Timeline
            :topics="c.timeline.topics"
            :labels="c.participants"
            :shown="(i: number) => shown('l' + i)"
            @flip="(i: number) => flip('l' + i)"
            @jump="listen"
          />
        </section>
      </template>

      <template v-else>
        <div v-for="d in c.standby" :key="d" class="other">
          <span>{{ t(source === d ? "conv.otherNow" : "conv.other", { d }) }}</span>
          <button class="btn" @click="playOf(source === d ? own : d)">
            <Icon name="smartphone" :size="16" />{{
              source === d ? t("conv.otherBack", { d: own }) : t("conv.otherListen", { d })
            }}
          </button>
        </div>
        <div v-if="share.length" class="card share">
          <div class="bar" aria-hidden="true">
            <span
              v-for="x in share"
              :key="'who' in x ? x.who : 'other'"
              :style="{
                flexGrow: x.share,
                background: 'who' in x ? speakerColor(x.who) : 'var(--muted)',
              }"
            ></span>
          </div>
          <ul>
            <li v-for="x in share" :key="'who' in x ? x.who : 'other'">
              <template v-if="'who' in x">
                <Avatar :name="x.who" :size="20" />{{ speakerLabel(x.who) }}<b>{{ pct(x.share) }}</b>
              </template>
              <template v-else
                >{{ t("conv.otherShare", { n: x.other }, x.other) }}<b>{{ pct(x.share) }}</b></template
              >
            </li>
          </ul>
        </div>
        <div class="rows">
          <template v-for="g in segs" :key="g.k === 'row' ? g.r.id : g.key">
            <div v-if="g.k === 'row' && markAt(g.r)" class="livemark">
              <span>{{ t("mediaFold.marked") }}</span>
              <button @click="setLive(markAt(g.r)!.from, markAt(g.r)!.to)">
                {{ t(markAt(g.r)!.kind === "broadcast" ? "mediaFold.unBroadcast" : "mediaFold.unMedia") }}
              </button>
            </div>
            <TranscriptRow
              v-if="g.k === 'row'"
              :row="g.r"
              :media="g.media"
              :hit="hit === g.r.start"
              :seek="seekRow"
              :menu="press"
              :who="edit"
            />
            <MediaFold
              v-else
              :rows="g.rows"
              :kind="g.kind"
              :live="view && g.kind ? (rows: Row[]) => toLive(rows, g.kind!) : undefined"
              :hit="hit"
              :seek="seekRow"
              :menu="press"
              :who="edit"
            />
          </template>
          <Scrubber
            :stops="scrubStops"
            :label="t('scrub.conv')"
            avoid="header, .nav-tabs, .player"
            :go="scrubTo"
          />
        </div>
      </template>
      <SpeakerSheet ref="speaker" :conv="c" :sug="sug" :reload="reload" />
      <!-- on 摘要 too: a fix's 撤销, tapped after a switch to it, still reloads the page -->
      <RowMenu ref="rowMenu" @changed="reload" />
      <!-- on 摘要 too while it plays: what plays can always be stopped -->
      <PlayerBar v-if="tab === 'transcript' || track.playing" />
    </template>
    <div v-else-if="failed" class="empty" :title="failed.title">
      <Icon name="alert-circle" :size="48" />{{ failed.msg }}
      <button class="btn" @click="load">{{ t("common.retry") }}</button>
    </div>
  </main>
</template>

<style scoped>
.livemark {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  border-bottom: 1px solid var(--line);
  color: var(--muted);
  font-size: var(--fs-sm);
  padding: var(--space-1) 0;
}
.livemark button {
  font-size: var(--fs-sm);
  min-height: 32px;
  padding: 0 var(--space-2);
}
main.playing {
  padding-bottom: 120px; /* the last sentence clears the player */
}
.top {
  display: flex;
  align-items: center;
  justify-content: space-between;
}
.back {
  display: inline-flex;
  align-items: center;
  min-height: 36px;
  margin-left: -4px;
}
.more {
  position: relative;
}
.more > .btn-ghost {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 44px;
  min-height: 44px;
  padding: 0;
  margin-right: -10px;
  color: var(--fg-2);
}
.menu {
  position: absolute;
  right: 0;
  top: 100%;
  z-index: 5;
  min-width: 200px;
  padding: var(--space-1) 0;
  background: var(--surface);
  border: 1px solid var(--line);
  border-radius: var(--radius);
  box-shadow: 0 4px 16px rgb(0 0 0 / 0.12);
}
.menu button {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  width: 100%;
  min-height: 44px;
  padding: 0 var(--space-4);
  border: 0;
  border-radius: 0;
  background: none;
  color: var(--fg);
  font-size: var(--fs-sm);
  text-align: left;
}
.menu button:disabled {
  color: var(--muted);
}
.menu .n {
  margin-left: auto;
  color: var(--muted);
  font-size: var(--fs-xs);
}
h1 {
  margin: var(--space-2) 0 var(--space-1);
}
.meta {
  font-size: var(--fs-sm);
}
.people {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-2) var(--space-4);
  margin-top: var(--space-3);
}
.person {
  display: inline-flex;
  align-items: center;
  gap: var(--space-2);
  font-size: var(--fs-sm);
  color: var(--fg-2);
}
/* a name: a button that reads as the name (a tap opens their sheet) */
button.person,
.points-of .name {
  min-height: 32px;
  padding: 0;
  border: 0;
  border-radius: 0;
  background: none;
  font: inherit;
  text-align: left;
}
.points-of .name {
  color: inherit;
}
.person.named {
  color: var(--fg);
}
.people .more {
  font-size: var(--fs-sm);
  padding: 0 var(--space-2);
  min-height: 32px;
}
.tags {
  display: flex;
  gap: 6px;
  overflow-x: auto;
  scrollbar-width: none;
  padding-top: var(--space-3);
}
.panel {
  margin-top: var(--space-4);
}
.phead {
  display: flex;
  align-items: center;
  justify-content: space-between;
  margin: calc(-1 * var(--space-2)) calc(-1 * var(--space-2)) var(--space-2) 0;
}
.phead h3 {
  margin: 0;
}
.phead .x {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 36px;
  padding: 0;
  color: var(--muted);
}
.export {
  display: flex;
  flex-direction: column;
  gap: var(--space-2);
}
.export .btn,
.export .btn-primary {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: var(--space-2);
  min-height: 44px;
}
.export p {
  margin: 0;
  font-size: var(--fs-xs);
}
.export .audio-progress {
  color: var(--fg-2);
  font-size: var(--fs-sm);
  font-variant-numeric: tabular-nums;
}
.note textarea {
  display: block;
  width: 100%;
  padding: var(--space-2) 10px;
  resize: vertical;
  margin-bottom: var(--space-2);
}
.note .said {
  font-size: var(--fs-sm);
  margin-top: var(--space-2);
}
.tabs {
  display: flex;
  gap: var(--space-5);
  margin: var(--space-4) 0 var(--space-3);
  border-bottom: 1px solid var(--line);
}
.tabs button {
  min-height: 44px;
  padding: 0 2px;
  margin-bottom: -1px;
  border: 0;
  border-bottom: 2px solid transparent;
  border-radius: 0;
  background: none;
  color: var(--muted);
  font-size: var(--fs-md);
}
.tabs button[aria-selected="true"] {
  color: var(--fg);
  font-weight: 600;
  border-bottom-color: var(--accent);
}
.tabs .n {
  margin-left: var(--space-1);
  font-size: var(--fs-xs);
  font-weight: 400;
  color: var(--muted);
}
.card h3 {
  margin: 0 0 var(--space-2);
}
.place .where {
  display: flex;
  align-items: center;
  gap: var(--space-1);
  font-weight: 500;
}
.place .hint {
  margin-top: var(--space-1);
  font-size: var(--fs-xs);
  color: var(--muted);
}
.place .why {
  list-style: none;
  margin: var(--space-1) 0 0;
  padding: 0;
  font-size: var(--fs-sm);
  color: var(--muted);
}
.summary {
  font-size: var(--fs-md);
  font-weight: 500; /* the lead: one sentence, what mattered most */
}
ul.items {
  list-style: none;
  padding: 0;
  margin: 0;
}
ul.items > li {
  padding: var(--space-2) 0;
  border-bottom: 1px solid var(--line);
}
ul.items > li:last-child {
  border-bottom: 0;
  padding-bottom: 0;
}
/* the todo's tick (TodoMarks) on its left */
.todo {
  display: flex;
  align-items: flex-start;
  gap: var(--space-2);
}
.todo > .marks {
  margin: -3px 0 0;
}
.todo .body {
  flex: 1;
  min-width: 0;
}
.folded-todos {
  margin-top: var(--space-3);
  padding-top: var(--space-2);
  border-top: 1px solid var(--line);
}
.folded-todos.alone {
  margin-top: 0;
  padding-top: 0;
  border-top: 0;
}
.folded-toggle {
  width: 100%;
  font-size: var(--fs-sm);
  color: var(--muted);
}
.folded-list {
  margin-top: var(--space-1);
}
.folded-item .folded-text {
  flex: 1;
  min-width: 0;
  color: var(--fg-2);
  overflow-wrap: anywhere;
}
.folded-top {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: var(--space-2);
}
.restore-btn {
  flex: none;
  min-height: 32px;
  padding: 0 var(--space-2);
  border: 1px solid var(--line);
  border-radius: var(--radius-sm);
  color: var(--accent);
  font-size: var(--fs-xs);
  white-space: nowrap;
}
.restore-btn:hover:not(:disabled) {
  background: var(--accent-soft);
  border-color: var(--accent);
}
.gate-tag {
  display: inline-flex;
  align-items: center;
  padding: 1px 6px;
  border-radius: var(--radius-sm);
  background: var(--bg);
  border: 1px solid var(--line);
  color: var(--fg-2);
  font-size: var(--fs-xs);
}
.gate-reason {
  color: var(--muted);
  overflow-wrap: anywhere;
}
.sub {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  column-gap: var(--space-3);
  font-size: var(--fs-xs);
  color: var(--muted);
}
.who {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  color: var(--fg-2);
  font-size: var(--fs-sm);
  margin-right: 6px;
}
.sub .who {
  font-size: var(--fs-xs);
  margin: 0;
}
.due {
  color: var(--warn);
}
.done {
  color: var(--ok);
}
.quote {
  font-size: var(--fs-xs);
  color: var(--muted);
}
/* its quote is not in the transcript (server summary.grounded) */
.unsupported {
  font-size: var(--fs-xs);
  color: var(--warn);
}
.hint {
  display: block;
  font-size: var(--fs-xs);
  color: var(--ok);
}
/* a time to listen from: a finger-sized target around a small label */
.at {
  display: inline-flex;
  align-items: center;
  gap: 2px;
  min-height: 32px;
  padding: 0 var(--space-1);
  font-size: var(--fs-xs);
  font-variant-numeric: tabular-nums;
  white-space: nowrap;
}
.items .at,
.topic .at {
  margin-left: var(--space-1);
}
.origin {
  gap: var(--space-1);
  margin-bottom: var(--space-3);
}
.points-of + .points-of {
  margin-top: var(--space-3);
}
.points {
  margin: 2px 0 0;
  padding-left: 22px;
  font-size: var(--fs-sm);
}
.topic + .topic {
  margin-top: var(--space-2);
}
/* 让 AI 做的事's heading and a topic's title: a tap on the line opens what is folded under it, or folds it again */
.fold {
  display: flex;
  align-items: center;
  gap: var(--space-1);
  min-height: 32px;
  padding: 0;
  border: 0;
  border-radius: 0;
  background: none;
  color: inherit;
  font: inherit;
  text-align: left;
}
.fold svg {
  flex: none;
  color: var(--muted);
}
h3 .fold {
  width: 100%;
}
.card h3:last-child {
  margin-bottom: 0;
}
/* a topic: its title (the rest of the line) and its time on one line, its points under them */
.topic {
  display: grid;
  grid-template-columns: minmax(0, 1fr) auto;
  align-items: center;
}
.topic > .points {
  grid-column: 1 / -1;
}
/* 议题's heading, with the one control that opens or folds every topic */
.hrow {
  display: flex;
  align-items: center;
  justify-content: space-between;
  margin-bottom: var(--space-1);
}
.hrow h3 {
  margin: 0;
}
.hrow .all {
  min-height: 32px;
  padding: 0 var(--space-2);
  margin-right: calc(-1 * var(--space-2));
}
.items.ai li {
  color: var(--muted);
}
.failed {
  display: flex;
  align-items: center;
  justify-content: space-between;
}
.sug .items {
  font-size: var(--fs-sm);
}
.sug button {
  margin-left: 6px;
}
.sug button.play {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  vertical-align: middle;
  margin: 0 4px 0 0;
  min-width: 32px;
  min-height: 32px;
  padding: 0;
}
.hint {
  font-weight: 400;
  font-size: var(--fs-xs);
  color: var(--muted);
}
.other {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  margin-bottom: var(--space-3);
  font-size: var(--fs-sm);
  color: var(--fg-2);
}
.other .btn {
  display: inline-flex;
  align-items: center;
  gap: 6px;
}
.share .bar {
  display: flex;
  gap: 2px;
  height: 8px;
  border-radius: var(--radius-pill);
  overflow: hidden;
}
.share .bar span {
  flex-basis: 0;
  min-width: 2px;
}
.share ul {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-1) var(--space-4);
  list-style: none;
  margin: var(--space-3) 0 0;
  padding: 0;
  font-size: var(--fs-sm);
  color: var(--fg-2);
}
.share li {
  display: inline-flex;
  align-items: center;
  gap: 6px;
}
.share b {
  font-weight: 600;
  color: var(--fg);
  font-variant-numeric: tabular-nums;
}
</style>
