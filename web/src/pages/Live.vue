<script setup lang="ts">
import { computed, nextTick, onMounted, onUnmounted, ref, useTemplateRef, watch } from "vue";
import { I18nT } from "vue-i18n";
import { useRoute, useRouter } from "vue-router";
import AppHeader from "../components/AppHeader.vue";
import DayPicker from "../components/DayPicker.vue";
import Icon from "../components/Icon.vue";
import LivePanel from "../components/LivePanel.vue";
import MediaFold from "../components/MediaFold.vue";
import RowMenu from "../components/RowMenu.vue";
import Scrubber, { type Stop } from "../components/Scrubber.vue";
import SpeakerSheet from "../components/SpeakerSheet.vue";
import TranscriptRow from "../components/TranscriptRow.vue";
import {
  beanBehind,
  convLink,
  fold,
  inSpans,
  hhmm,
  hhmmss,
  holdLeft,
  labelSuggestions,
  lateBehind,
  type Conversation,
  type LabelSuggestions,
  type Row,
} from "../lib/api";
import { t } from "../i18n";
import { hasNative, inApp, openNative } from "../lib/app";
import { loadCalendar, localYmd } from "../lib/calendar";
import { useHeaderFollow } from "../lib/headerFollow";
import { useLive } from "../lib/live";
import { recordingNow } from "../lib/progress";
import { atTarget, convWeights, ownerOf, runsOf } from "../lib/scrub";
import { speakerLabel } from "../lib/speakers";
import { loadStars } from "../lib/stars";

// One day at a time (?day=YYYY-MM-DD; none: today, which follows the live stream)
const GAP_MS = 5 * 60 * 1000; // a quiet stretch this long gets a mark, so conversations separate
const CATCHUP_MS = 2 * 60 * 1000; // final rows this far short of a device's drafts (or newest audio): a backlog being finalized
const route = useRoute(),
  router = useRouter();
const selected = computed(() => route.query.at ? localYmd(String(route.query.at)) : String(route.query.day || ""));
const { live, rows, partials, convs, status, lives, ready, going, connected, doneTo, reload, shownDay: day, clock } =
  useLive(selected, true);
const today = computed(() => clock.value.day);
const now = computed(() => recordingNow(status.value?.devices ?? []));
const said = computed(() => new Set(Object.values(partials.value))); // the sentences being said now
// the summary card while a conversation goes on; with none, the idle card under the captions says what the
// recorders are doing, the last conversation today and how to start one
const side = computed(() => live.value && going.value);
const idle = computed(() => live.value && ready.value && !going.value && !said.value.size);
const framed = window.top !== window.self; // the captions inside /record
const last = computed(() =>
  convs.value.reduce<Conversation | null>((a, c) => (a && Date.parse(a.end) > Date.parse(c.end) ? a : c), null),
);
const hit = ref("");
const follow = ref(true);

type Item =
  | { k: "row"; key: string; r: Row; media?: boolean }
  | { k: "fold"; key: string; rows: Row[] }
  | { k: "conv"; key: string; c: Conversation }
  | { k: "gap"; key: string; at: string }
  | { k: "catchup"; key: string; text: string };
// Per device, the time between its final rows and its drafts (or, with none, its newest audio): the drafts follow
// what is said now while a backlog (a phone back after hours offline) is finalized in order, so this time is not lost.
// Held: the phone still reads older audio off the recorder's card in the background; finals wait for it.
// An import batch (status.imports) is no backlog of now: 导入录音 shows its progress
const imported = computed(() => new Set((status.value?.imports ?? []).map((r) => r.device)));
const catchups = computed(() =>
  (live.value ? (status.value?.devices ?? []) : []).flatMap((d) => {
    const from = doneTo(d.device);
    if (!from || imported.value.has(d.device)) return [];
    const to =
      rows.value
        .filter((r) => r.state === "draft" && r.source === d.device && Date.parse(r.start) >= Date.parse(from))
        .reduce<string | null>((a, r) => (a && Date.parse(a) < Date.parse(r.start) ? a : r.start), null) ?? d.received_to;
    if (!to || (!d.hold && +new Date(to) - +new Date(from) <= CATCHUP_MS)) return [];
    const kb = d.hw?.backlog_kb,
      eta = d.hold ? d.hw?.backlog_eta_s : d.eta_s;
    const p = {
      device: d.device,
      from: hhmm(from),
      to: hhmm(to),
      eta: eta ? t("live.catchup.eta", { n: Math.ceil(eta / 60) }) : "",
      hold: holdLeft(d),
      mb: kb ? (kb / 1024).toFixed(kb >= 10240 ? 0 : 1) : "",
    };
    const it: Item = {
      k: "catchup",
      key: "u" + d.device,
      text: t(
        !d.hold
          ? "live.catchup.plain"
          : p.hold // the phone went away: what it said of the card's backlog then is out of date
            ? "live.catchup.held"
            : kb
              ? "live.catchup.card"
              : "live.catchup.phone",
        p,
      ),
    };
    return [{ s: from, it }];
  }),
);
// a bean with its recording not all on the phone: this page open is likely why it waits (the app reads only live then);
// late audio on the server, its sentences still to come
const behind = computed(() =>
  (live.value ? (status.value?.devices ?? []) : [])
    .flatMap((d) => [beanBehind(d), lateBehind(d)])
    .filter(Boolean),
);
const timeline = computed(() => {
  const ev = [
    ...rows.value.map((r) => ({ s: r.start, it: { k: "row", key: "s" + r.id, r } as Item })),
    ...Object.values(partials.value).map((r) => ({
      s: r.start,
      it: { k: "row", key: r.id, r } as Item,
    })),
    ...convs.value.map((c) => ({ s: c.end, it: { k: "conv", key: "c" + c.id, c } as Item })),
    ...catchups.value,
  ].sort((a, b) => Date.parse(a.s) - Date.parse(b.s)); // stable: a divider stays after rows starting at its end
  const out: Item[] = [];
  let lastEnd = 0;
  for (const { s, it } of ev) {
    if (it.k === "row") {
      if (lastEnd && +new Date(s) - lastEnd > GAP_MS) out.push({ k: "gap", key: "g" + s, at: it.r.start_local ?? s });
      lastEnd = +new Date(it.r.end);
    }
    out.push(it);
  }
  // media rows, known once their conversation is summarized, fold run by run between dividers
  const res: Item[] = [];
  let rs: Row[] = [];
  const flush = () => {
    for (const g of fold(rs, mediaOf))
      res.push(g.k === "row" ? { k: "row", key: "s" + g.r.id, r: g.r, media: g.media } : g);
    rs = [];
  };
  for (const it of out) {
    if (it.k === "row") rs.push(it.r);
    else {
      flush();
      res.push(it);
    }
  }
  flush();
  return res;
});
// the fast-scroll rail: one stop per conversation (runsOf): each row by the closed conversation it is in (convOf), the
// one going on (open: not among convs) from where its device's started; a run of rows in none of them (the gap between
// two, some words never made a conversation) is a stop of its own, said so, not the next conversation's start. Quiet
// time takes no rail
const stops = computed<Stop[]>(() => {
  const going = new Map(
    (status.value?.devices ?? []).flatMap((d) =>
      live.value && d.recording && d.conversation ? [[d.device, d.conversation.start]] : [],
    ),
  );
  const runs = runsOf(timeline.value, convOf, (r) => going.get(r.source ?? ""));
  const ws = convWeights(runs.map((r) => r.rows.length)),
    list = t("common.list");
  return runs.map(({ key, target, rows, c }, i) => ({
    start: target,
    w: ws[i],
    group: i,
    time: c
      ? `${hhmm(c.start_local ?? c.start)}–${hhmm(c.end_local ?? c.end)}`
      : key[0] === "g"
        ? `${hhmm(rows[0].start_local ?? rows[0].start)} · ${t("scrub.going")}`
        : `${hhmm(rows[0].start_local ?? rows[0].start)}–${hhmm(rows.at(-1)!.end_local ?? rows.at(-1)!.end)} · ${t("scrub.loose")}`,
    title: c?.summary?.status === "done" ? c.summary.title : undefined,
    sub:
      (c?.participants ?? [...new Set(rows.map((r) => r.speaker).filter((x) => x !== undefined))])
        .map(speakerLabel)
        .join(list) || undefined,
  }));
});
// the closed conversation a row is in (none while its conversation goes on)
const owner = computed(() => ownerOf(convs.value)); // its device's, or one with no device
const convOf = (r: Row) => owner.value(r);
const mediaOf = (r: Row) =>
  inSpans(r, convOf(r)?.summary?.media_spans) || inSpans(r, convOf(r)?.summary?.broadcast_spans);
// a long press on a row: copied or reported; a final row starred; its speaker fixed once its conversation has closed (RowMenu). A tap
// on its speaker, by the same rule: their sheet (SpeakerSheet), as on the conversation page
const rowMenu = useTemplateRef("rowMenu");
const press = (r: Row, x: number, y: number) => rowMenu.value?.open(r, x, y, convOf(r));
const closed = (r: Row) => (r.state === "final" ? convOf(r) : undefined);
const speaker = useTemplateRef("speaker");
const picked = ref(""),
  sug = ref<LabelSuggestions | null>(null);
const sheetConv = computed(() => {
  const c = convs.value.find((x) => x.id === picked.value);
  return c ? { ...c, rows: rows.value.filter((r) => closed(r) === c) } : null;
});
async function edit(label: string, r: Row) {
  const c = closed(r);
  if (!c) return;
  if (picked.value !== c.id) [picked.value, sug.value] = [c.id, null];
  await nextTick(); // the sheet has this conversation
  void speaker.value?.open(label);
  await loadSug();
}
async function loadSug() {
  const id = picked.value,
    s = await labelSuggestions(id);
  if (picked.value === id) sug.value = s; // not another conversation's sheet opened meanwhile
}
const refresh = () => Promise.all([reload(), picked.value && loadSug()]);

const go = (d: string) => router.push({ query: d === today.value ? {} : { day: d } });
watch(day, () => {
  follow.value = live.value;
  window.scrollTo(0, 0);
});

// Following the captions stops as soon as the reader goes up, by any amount, and starts again only at the very bottom
// or from the button. By direction: a phone's toolbars coming and going (innerHeight) and new captions (a longer
// page) move no one up; iOS bouncing past the end, or the page getting shorter under a reader there (a caption redone
// shorter pulls scrollY back), settles at the bottom, so it follows again.
let lastY = 0;
const bottom = () => document.documentElement.scrollHeight - window.innerHeight;
const scrolled = () => Math.max(0, Math.min(window.scrollY, bottom())); // iOS bounces past both ends: no scroll
const atBottom = () => window.scrollY >= bottom() - 2;
function onScroll() {
  const y = scrolled();
  follow.value = atBottom() || (follow.value && y >= lastY);
  lastY = y;
}
function toBottom() {
  follow.value = true;
  window.scrollTo(0, document.documentElement.scrollHeight);
}
watch(timeline, async () => {
  if (!follow.value || !live.value) return;
  await nextTick();
  if (follow.value) toBottom(); // a finger may have gone up meanwhile
});

// the header's height: the summary card sticks right under it
const headH = ref(0);
// the day picker follows the finger (useHeaderFollow) where it has the header's line to itself (a phone, the app:
// nothing beside it); the header and the summary card under it go up by --lift, and stay put in the first rows of the
// page. A tap on what is left of the header brings it back (kept while the captions follow), and only that (its status
// line is a link)
const head = useTemplateRef<HTMLElement>("head"),
  aside = useTemplateRef<HTMLElement>("aside");
const phone = matchMedia("(max-width: 600px)");
let header: HTMLElement | null = null;
const pickerH = () => {
  const row = head.value?.firstElementChild as HTMLElement | null | undefined; // offsetTop: in the header
  return row && (phone.matches || document.documentElement.classList.contains("in-app"))
    ? row.offsetTop + row.offsetHeight
    : 0;
};
const { show, repaint } = useHeaderFollow(pickerH, pickerH, (h) => {
  for (const el of [header, aside.value]) el?.style.setProperty("--lift", h + "px");
});
watch(aside, repaint, { flush: "post" }); // a conversation starting, the picker out of sight
function reveal(e: Event) {
  if (!show()) return;
  e.preventDefault();
  e.stopPropagation();
}
let sizer: ResizeObserver | undefined;
onMounted(() => {
  void loadStars().catch(() => {});
  window.addEventListener("scroll", onScroll);
  loadCalendar();
  follow.value = live.value;
  lastY = scrolled();
  const h = (header = document.querySelector("header"));
  if (h) (sizer = new ResizeObserver(() => (headH.value = h.offsetHeight))).observe(h);
});
onUnmounted(() => {
  window.removeEventListener("scroll", onScroll);
  sizer?.disconnect();
});

// ?at= (我的: a star or report while its conversation went on): the shown row starting at it, the sentence being said
// too, as soon as it shows; then dropped, so a reconnect does not jump again. A draft's report whose row has since
// changed: the nearest, once AT_WAIT_MS after the rows came gave the socket's (the sentence being said) time to come
const AT_WAIT_MS = 3000;
let atWait = 0,
  settled = false;
async function toAt() {
  const at = route.query.at;
  if (!ready.value || typeof at !== "string") return;
  const best = atTarget(
    timeline.value.flatMap((it) => (it.k === "row" ? [it.r.start] : it.k === "fold" ? [it.rows[0].start] : [])),
    at,
    settled,
  );
  if (!best) {
    atWait ||= window.setTimeout(() => {
      settled = true;
      void toAt();
    }, AT_WAIT_MS);
    return;
  }
  clearTimeout(atWait);
  await nextTick();
  jump(best);
  void router.replace({ query: { ...route.query, day: localYmd(at), at: undefined } });
}
watch(() => ready.value && route.query.at && timeline.value.length, () => void toAt(), { immediate: true });
// scrub: from the rail, at once and nothing lit (lighting a row paints the whole day's list again, at every stop)
function jump(start: string, scrub = false) {
  if (!scrub) hit.value = start;
  follow.value = false; // the next words would pull the page back down before it gets there
  const el = document.querySelector(`[data-start="${CSS.escape(start)}"]`);
  if (!el) return;
  // just under what stays on top: the header, and on a phone the summary card stuck under it (wide: beside the row)
  const r = el.getBoundingClientRect(),
    s = document.querySelector(".side")?.getBoundingClientRect();
  const cover = headH.value + (s && s.left < r.right && r.left < s.right ? s.height : 0);
  window.scrollTo({
    top: r.top + window.scrollY - cover - 8,
    behavior: scrub ? "instant" : "smooth",
  });
}
</script>

<template>
  <AppHeader in-app>
    <div ref="head" class="head" @click.capture="reveal">
      <DayPicker :day="day" @pick="go">
        <button v-if="!live" class="back" @click="go(today)">{{ t("live.backToday") }}</button>
      </DayPicker>
      <!-- recording or not, on which recorders (one standing by for another in the same place: +1 备用, its name on
           hover and on the progress page a tap opens), and how far behind their newest sentence came up (each status, every 2 s); the rest is on the
           progress page -->
      <RouterLink class="status" to="/progress" :title="t('title.progress')">
        <template v-if="!connected">{{ t("live.reconnecting") }}</template>
        <template v-else-if="status">
          <span v-if="status.recording === false">{{ t("live.notRecording") }}</span>
          <I18nT
            v-else
            keypath="live.recordingLag"
            tag="span"
            scope="global"
            :class="{ bad: (now.lag ?? 0) > 30 }"
          >
            <template #d
              >{{ now.main.join(t("common.list"))
              }}<small
                v-if="now.spare.length"
                :title="t('live.standbyOf', { d: now.spare.join(t('common.list')) })"
              >
                {{ t("live.standbyMore", { n: now.spare.length }) }}</small
              ></template
            >
            <template #v>{{ now.lag == null ? "—" : t("common.sec", { n: now.lag }) }}</template>
          </I18nT>
        </template>
        <template v-else>{{ t("live.connecting") }}</template>
      </RouterLink>
    </div>
  </AppHeader>
  <!-- any day: the captions large; today, the summary card on top (a phone) or on the right (a wide screen) -->
  <main :class="{ cols: side }" :style="{ '--head': headH + 'px' }">
    <aside v-if="side" ref="aside" class="side">
      <LivePanel :status="status" :lives="lives" :done-to="doneTo" @jump="jump" />
    </aside>
    <div class="caps">
      <template v-for="it in timeline" :key="it.key">
        <TranscriptRow
          v-if="it.k === 'row'"
          :row="it.r"
          :media="it.media"
          :hit="hit === it.r.start"
          caption
          :now="said.has(it.r)"
          :menu="press"
          :who="closed(it.r) ? edit : undefined"
        />
        <MediaFold
          v-else-if="it.k === 'fold'"
          :rows="it.rows"
          :hit="hit"
          caption
          :menu="press"
          :who="edit"
        />
        <div v-else-if="it.k === 'conv'" class="conv">
          {{
            t(
              "live.convEnd",
              {
                from: hhmmss(it.c.start_local ?? it.c.start),
                to: hhmmss(it.c.end_local ?? it.c.end),
                who: it.c.participants.map(speakerLabel).join(t("common.list")) || "—",
                n: it.c.sentences,
              },
              it.c.sentences,
            )
          }}
          <RouterLink :to="'/c/' + it.c.id">{{ convLink(it.c) }}</RouterLink>
        </div>
        <div v-else-if="it.k === 'catchup'" class="gap">{{ it.text }}</div>
        <div v-else class="gap">— {{ hhmm(it.at) }} —</div>
      </template>
      <div v-for="b in behind" :key="b" class="gap">{{ b }}</div>
      <!-- nothing being said: where the next words will come up, under today's earlier ones -->
      <section v-if="idle" class="idle">
        <div class="none">
          <Icon name="mic" :size="28" />
          <div>
            <b>{{ t("live.idle") }}</b>
            <div class="muted">
              {{
                t(
                  status?.recorders?.length
                    ? "live.idleWear"
                    : inApp
                      ? "live.idleStart"
                      : "live.idleConnect",
                )
              }}
            </div>
          </div>
        </div>
        <RouterLink v-if="last" class="card last" :to="'/c/' + last.id">
          <span class="muted">{{ t("live.last", { at: hhmm(last.end_local ?? last.end) }) }}</span>
          <b>{{ convLink(last) }}</b>
          <Icon name="chevron-right" :size="18" />
        </RouterLink>
        <!-- the app records with its own recorder, through its channel (lib/app.ts); an older app from its top bar (the
             hint): no page recorder inside it; nor inside /record's captions (a frame) -->
        <button v-if="hasNative() && !framed" class="btn btn-primary" @click="openNative('record')">
          <Icon name="mic" :size="18" />{{ t("live.recordHere") }}
        </button>
        <template v-else-if="!framed">
          <RouterLink class="btn btn-primary rec" to="/record"
            ><Icon name="mic" :size="18" />{{ t("live.recordHere") }}</RouterLink
          >
          <p class="in-app-hint muted">{{ t("live.inAppHint") }}</p>
        </template>
        <template v-if="!status?.recorders?.length">
          <button v-if="hasNative()" class="card last" @click="openNative('add-recorder')">
            <Icon name="link" :size="20" />
            <b>{{ t("timeline.addRecorder") }}</b>
            <Icon name="chevron-right" :size="18" />
          </button>
          <RouterLink v-else-if="!inApp" class="card last" to="/connect">
            <Icon name="smartphone" :size="20" />
            <b>{{ t("live.connectRecorder") }}</b>
            <Icon name="chevron-right" :size="18" />
          </RouterLink>
        </template>
      </section>
      <div v-else-if="ready && !rows.length && !live" class="empty">
        <Icon name="calendar" :size="48" />{{ t("live.empty") }}
      </div>
      <!-- in the captions' column: in its right gutter, left of the summary on a wide screen -->
      <Scrubber
        :stops="stops"
        :label="t('scrub.live')"
        avoid="header, .nav-tabs, .side"
        :go="(s) => jump(s.start, true)"
      />
    </div>
    <RowMenu ref="rowMenu" @changed="refresh" />
    <SpeakerSheet ref="speaker" :conv="sheetConv" :sug="sug" :reload="refresh" />
  </main>
  <button v-show="live && !follow" class="jump" @click="toBottom">
    <Icon name="chevron-down" :size="16" />{{ t("live.toLatest") }}
  </button>
</template>

<style scoped>
.status {
  font-size: var(--fs-xs);
  color: var(--muted);
  display: flex;
  gap: 14px;
  flex-wrap: wrap;
}
.status small {
  margin-left: 4px;
}
.conv {
  color: var(--accent);
  font-size: var(--fs-xs);
  padding: 12px 0 4px;
  border-top: 2px solid var(--accent);
  margin-top: 8px;
}
.gap {
  color: var(--muted);
  font-size: var(--fs-xs);
  text-align: center;
  padding: 10px 0 4px;
}
.head {
  flex: 1;
  min-width: 260px; /* below the nav on a phone outside the app */
  display: flex;
  flex-direction: column;
  gap: 4px;
  padding: var(--space-1) 0;
}
.back {
  margin-left: auto;
}
/* 回到最新: a pill over the captions while they wait for the reader to come back down */
.jump {
  position: fixed;
  left: 50%;
  transform: translateX(-50%);
  bottom: calc(var(--tabbar) + var(--space-4));
  z-index: 2;
  display: inline-flex;
  align-items: center;
  gap: var(--space-1);
  border: 0;
  border-radius: var(--radius-pill);
  padding: 0 var(--space-4);
  background: var(--accent);
  color: var(--surface);
  box-shadow: 0 2px 8px rgb(0 0 0 / 0.15);
}
/* a phone: the summary sticks under the header, edge to edge (main's padding out), the captions starting under it and
   scrolling under it; up with the header by --lift */
.side {
  position: sticky;
  top: var(--head);
  z-index: 1;
  margin: 0 calc(-1 * var(--space-4)) var(--space-2);
  transform: translateY(calc(-1 * var(--lift, 0px)));
  will-change: transform;
}
@media (max-width: 600px) {
  .side {
    margin-inline: calc(-1 * var(--space-3));
  }
}
@media (max-width: 899px) {
  main.cols {
    padding-top: 0; /* the summary joins the header */
  }
}
/* nothing going on: a line of what to do, the recorders, the last conversation, how to start */
.idle {
  padding: var(--space-5) 0 var(--space-4);
}
.idle .none {
  display: flex;
  align-items: flex-start;
  gap: var(--space-3);
  margin-bottom: var(--space-4);
  color: var(--muted);
}
.idle .none b {
  color: var(--fg);
}
.idle .none .muted {
  font-size: var(--fs-sm);
}
.last {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  color: var(--fg);
}
button.last {
  width: 100%;
  border: 0;
  font-size: inherit;
  text-align: start;
}
.last b {
  flex: 1;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.last .muted {
  flex: none;
  font-size: var(--fs-sm);
}
.last > .icon {
  flex: none;
  color: var(--muted);
}
.rec {
  display: flex;
  align-items: center;
  justify-content: center;
  gap: var(--space-2);
  width: 100%;
  margin-bottom: var(--space-3);
}
.in-app-hint {
  display: none;
  text-align: center;
  font-size: var(--fs-sm);
}
:global(html.in-app .idle .rec) {
  display: none;
}
:global(html.in-app .idle .in-app-hint) {
  display: block;
}
/* a wide screen: captions on the left, the summary on the right, as tall as the screen */
@media (min-width: 900px) {
  main.cols {
    padding-bottom: 0; /* on .caps instead: the summary column, stuck, may reach the bottom of the screen */
    display: grid;
    grid-template-columns: minmax(0, 1fr) 320px;
    grid-template-areas: "caps side";
    column-gap: var(--space-5);
    align-items: start;
  }
  .caps {
    grid-area: caps;
    padding-bottom: 60px;
  }
  .side {
    grid-area: side;
    margin: 0;
    padding: var(--space-3) 0;
    background: var(--bg);
  }
  .side > * {
    max-height: calc(100dvh - var(--head) + var(--lift, 0px) - var(--space-5));
  }
}
</style>
