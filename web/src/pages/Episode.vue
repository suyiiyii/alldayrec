<script setup lang="ts">
// One L2 Episode (same-session interrupted/resumed continuation): unified title, summary, topics, deduplicated todos
// & decisions, stitched chronological transcript across all member L1 segments with clear interruption/silence-gap
// dividers + one-click jump to extracted calls, and an idempotent lossless "拆回独立片段" (unmerge) button.
import { computed, nextTick, onMounted, onUnmounted, reactive, ref, watch } from "vue";
import { useRoute, useRouter } from "vue-router";
import AppHeader from "../components/AppHeader.vue";
import Avatar from "../components/Avatar.vue";
import Icon from "../components/Icon.vue";
import PlayerBar from "../components/PlayerBar.vue";
import Skeleton from "../components/Skeleton.vue";
import TodoMarks from "../components/TodoMarks.vue";
import TranscriptRow from "../components/TranscriptRow.vue";
import { t } from "../i18n";
import {
  ApiError,
  errorTitle,
  get,
  hhmm,
  hhmmss,
  minutes,
  post,
  type CutMarker,
  type EpisodeDetail,
} from "../lib/api";
import { track, trackClose, trackOpen, trackSeek } from "../lib/audio";
import { accountZone } from "../lib/accountTime";
import { dayLabel } from "../lib/calendar";
import { episodeTrackAt, episodeTracks } from "../lib/episodePlayback";
import { useMutation } from "../lib/mutation";
import { labelText, speakerLabel } from "../lib/speakers";
import { loadStars } from "../lib/stars";
import { toast } from "../lib/toast";
import { markConflict, markOf } from "../lib/todos";
import { rowAt } from "../lib/track";

const props = defineProps<{ id: string }>();
const route = useRoute(),
  router = useRouter();

const ep = ref<EpisodeDetail | null>(null),
  missing = ref(false),
  failed = ref<{ msg: string; title: string } | null>(null);
const s = computed(() => ep.value?.summary ?? null);
const confirmUnmerge = ref(false);
const { busy: unmerging, error: unmergeErr, detail: unmergeDetail, run: runUnmerge } = useMutation();

const aiOpen = ref(false);
const flipped = reactive(new Set<string>());
const shown = (k: string) => flipped.has(k) !== k.startsWith("s");
const flip = (k: string) => void (flipped.has(k) ? flipped.delete(k) : flipped.add(k));
const allOpen = (p: string, n: number) => [...Array(n).keys()].every((i) => shown(p + i));
function flipAll(p: string, n: number) {
  const open = !allOpen(p, n);
  for (let i = 0; i < n; i++) if (shown(p + i) !== open) flip(p + i);
}

const said = (x: string) => labelText(x, ep.value?.participants);

type Tab = "summary" | "transcript";
const tab = computed<Tab>(() =>
  route.query.tab === "transcript" || (!route.query.tab && route.hash) ? "transcript" : "summary",
);
const setTab = (next: Tab) =>
  next === tab.value ? Promise.resolve() : router.push({ query: next === "transcript" ? { tab: next } : {} });

const tracks = computed(() => ep.value && episodeTracks(ep.value));
const segmented = computed(() => !tracks.value?.whole);
const crossDay = computed(() => {
  const item = ep.value;
  return item && (item.start_local ?? item.start).slice(0, 10) !== (item.end_local ?? item.end).slice(0, 10);
});
const localTimes = computed(() => {
  const labels = new Map<string, string>();
  for (const row of ep.value?.rows ?? []) {
    if (row.start_local) labels.set(row.start, row.start_local);
    if (row.end_local) labels.set(row.end, row.end_local);
  }
  return labels;
});
const clock = (at: string, seconds = false) => {
  const time = localTimes.value.get(at) ?? at;
  return (crossDay.value ? time.slice(5, 10) + " " : "") + (seconds ? hhmmss(time) : hhmm(time));
};
const selected = ref<string>();
const currentRows = computed(() => !segmented.value ? ep.value?.rows ?? [] :
  ep.value?.segments.find((seg) => seg.conv_id === selected.value)?.rows ?? []);
const starts = computed(() => currentRows.value.map((r) => Date.parse(r.start)));
const jumped = ref(false);
const hit = computed(() =>
  track.playing || track.at !== track.from || jumped.value
    ? currentRows.value[Math.max(0, rowAt(starts.value, track.at))]?.start ?? ""
    : "",
);
const rowEl = (start: string) => document.querySelector(
  (selected.value ? '[data-member="' + CSS.escape(selected.value) + '"]' : '') + '[data-start="' + CSS.escape(start) + '"]',
);
function seek(at: string, startAudio: boolean, member?: string) {
  const ms = Date.parse(at);
  if (!Number.isFinite(ms) || !tracks.value) return;
  const next = episodeTrackAt(tracks.value, ms, member);
  if (!next) {
    trackClose();
    selected.value = member;
    if (member && startAudio)
      void router.push({ path: "/c/" + encodeURIComponent(member), query: { tab: "transcript", at } });
    return;
  }
  if (next.member !== selected.value) trackClose();
  selected.value = next.member;
  trackOpen(next.from, next.to, next.device);
  trackSeek(ms, startAudio);
  jumped.value = true;
}

async function jumpToAt(at: string | null | undefined, member?: string) {
  if (!at) return;
  seek(at, false, member);
  await setTab("transcript");
  await nextTick();
  const target = rowEl(at) ?? (hit.value ? rowEl(hit.value) : null);
  target?.scrollIntoView({ block: "center", behavior: "auto" });
}

// Group cut_markers by the segment ID they appear right after
const markersAfter = computed(() => {
  const map: Record<string, CutMarker[]> = {};
  for (const mk of ep.value?.cut_markers ?? []) {
    (map[mk.after_conv] ??= []).push(mk);
  }
  return map;
});

function formatDuration(sec: number): string {
  if (sec < 60) return t("common.sec", { n: Math.max(1, Math.round(sec)) });
  const m = Math.floor(sec / 60);
  const rem = Math.round(sec % 60);
  return rem ? t("common.minSec", { m, s: rem }) : t("common.min", { n: m });
}

watch(markConflict, load);
watch(accountZone, () => { if (ep.value) void fetchEpisode(true); });
function load() { return fetchEpisode(false); }
async function fetchEpisode(labelsOnly: boolean): Promise<void> {
  const id = props.id, zone = accountZone.value;
  try {
    const x = await get<EpisodeDetail>(`/api/episode/${encodeURIComponent(id)}`);
    if (id !== props.id) return;
    if (zone !== accountZone.value) return fetchEpisode(labelsOnly);
    ep.value = x;
    missing.value = false;
    failed.value = null;
    if (labelsOnly) return; // never restart a segment or seek again on a time zone change
    const whole = tracks.value?.whole;
    if (whole && x.rows.length) trackOpen(whole.from, whole.to, whole.device);
    else {
      trackClose();
      selected.value = undefined;
      jumped.value = false;
    }
    const targetAt =
      (typeof route.query.at === "string" && route.query.at) ||
      (route.hash ? decodeURIComponent(route.hash.slice(1)) : "");
    if (targetAt) {
      await nextTick();
      void jumpToAt(targetAt);
    }
  } catch (e) {
    if (id !== props.id) return;
    if (e instanceof ApiError && e.status === 404) missing.value = true;
    else if (!ep.value) failed.value = { msg: (e as Error).message, title: errorTitle(e) };
  }
}

async function doUnmerge() {
  const id = props.id;
  await runUnmerge(async () => {
    const res = await post<{ id: string; status: string; member_ids: string[] }>(
      `/api/episode/${encodeURIComponent(id)}/unmerge`,
    );
    confirmUnmerge.value = false;
    trackClose();
    if (ep.value) ep.value = { ...ep.value, status: "unmerged" };
    toast(t("episode.unmergedToast", { n: res.member_ids.length }));
  });
}

onMounted(() => {
  void loadStars().catch(() => {});
  void load();
});
onUnmounted(() => {
  trackClose();
});
watch(
  () => props.id,
  () => {
    trackClose();
    selected.value = undefined;
    jumped.value = false;
    ep.value = null;
    missing.value = false;
    failed.value = null;
    confirmUnmerge.value = false;
    flipped.clear();
    void load();
  },
);
</script>

<template>
  <AppHeader />
  <main>
    <div class="top-row">
      <RouterLink class="back" to="/"
        ><Icon name="chevron-left" :size="18" />{{ t("title.timeline") }}</RouterLink
      >
      <button
        v-if="ep && ep.status === 'active'"
        type="button"
        class="btn unmerge-btn"
        :disabled="unmerging"
        @click="confirmUnmerge = !confirmUnmerge"
      >
        {{ t("episode.unmerge") }}
      </button>
    </div>

    <div v-if="confirmUnmerge && ep?.status === 'active'" class="card confirm-card" role="region">
      <p class="confirm-text">{{ t("episode.unmergeConfirm", { n: ep.members.length }) }}</p>
      <div class="confirm-acts">
        <button type="button" class="btn btn-danger" :disabled="unmerging" @click="doUnmerge">
          {{ unmerging ? t("common.loading") : t("episode.unmergeConfirmBtn") }}
        </button>
        <button type="button" class="btn" :disabled="unmerging" @click="confirmUnmerge = false">
          {{ t("rowMenu.cancel") }}
        </button>
      </div>
      <p v-if="unmergeErr" class="bad" role="alert" :title="unmergeDetail">{{ unmergeErr }}</p>
    </div>

    <div v-if="missing" class="card empty">
      <Icon name="alert-circle" :size="40" />
      <p>{{ t("episode.missing") }}</p>
      <RouterLink class="btn" to="/">{{ t("title.timeline") }}</RouterLink>
    </div>

    <div v-else-if="failed" class="card empty">
      <p class="bad" role="alert" :title="failed.title">{{ failed.msg }}</p>
      <button class="btn" @click="load">{{ t("common.retry") }}</button>
    </div>

    <Skeleton v-else-if="!ep" />

    <template v-else>
      <div v-if="ep.status === 'unmerged'" class="card unmerged-banner">
        <div class="unmerged-head">{{ t("episode.unmergedBanner") }}</div>
        <p class="muted">{{ t("episode.unmergedHint") }}</p>
        <div class="member-links">
          <RouterLink
            v-for="(m, idx) in ep.members"
            :key="m.id"
            class="member-link"
            :to="'/c/' + encodeURIComponent(m.id)"
          >
            <span class="seg-tag">{{ t("episode.partN", { n: idx + 1 }) }}</span>
            <span class="seg-time">{{ clock(m.start_local ?? m.start) }}–{{ clock(m.end_local ?? m.end) }}</span>
            <span class="seg-title">{{ m.title || t("convItem.untitled") }}</span>
            <Icon name="chevron-right" :size="16" />
          </RouterLink>
        </div>
      </div>

      <header class="ep-head">
        <div class="ep-badges">
          <span class="ep-pill">{{ t("convItem.episodeParts", { n: ep.member_count ?? ep.members.length }, ep.member_count ?? ep.members.length) }}</span>
          <span v-if="(ep.interruption_count ?? 0) > 0" class="ep-pill warn">{{
            t("convItem.episodeInterruptions", { n: ep.interruption_count ?? 0 }, ep.interruption_count ?? 0)
          }}</span>
        </div>
        <h1>{{ s?.title ? said(s.title) : t("convItem.untitled") }}</h1>
        <div class="meta">
          <span>{{ dayLabel((ep.start_local ?? ep.start).slice(0, 10)) }} {{ hhmm(ep.start_local ?? ep.start) }}–{{ crossDay ? dayLabel((ep.end_local ?? ep.end).slice(0, 10)) + ' ' : '' }}{{ hhmm(ep.end_local ?? ep.end) }}</span>
          · <span>{{ t("common.min", { n: minutes(ep) }) }}</span>
          <span v-if="ep.timezone_warning"> · {{ t("convItem.timezoneWarning") }}</span>
          <template v-if="ep.speech_s != null">
            · <span>{{ t("episode.speechMin", { n: Math.max(1, Math.round(ep.speech_s / 60)) }) }}</span>
          </template>
        </div>
        <div v-if="ep.participants.length" class="people-row">
          <span v-for="p in ep.participants" :key="p" class="person-chip">
            <Avatar :name="p" :size="20" />{{ speakerLabel(p) }}
          </span>
        </div>
        <div v-if="s?.tags?.length" class="tags">
          <RouterLink
            v-for="tg in s.tags"
            :key="tg"
            class="chip"
            :to="{ path: '/', query: { tag: tg } }"
            >{{ tg }}</RouterLink
          >
        </div>
      </header>

      <div class="tabs" role="tablist">
        <button role="tab" :aria-selected="tab === 'summary'" @click="setTab('summary')">
          {{ t("conv.summary") }}
        </button>
        <button role="tab" :aria-selected="tab === 'transcript'" @click="setTab('transcript')">
          {{ t("conv.transcript") }}<span class="n">{{ t("conv.sentences", ep.rows.length) }}</span>
        </button>
      </div>

      <!-- SUMMARY TAB -->
      <template v-if="tab === 'summary'">
        <div v-if="s?.summary" class="card summary">{{ said(s.summary) }}</div>

        <!-- Stitched session flow strip with interruption jump links -->
        <section v-if="ep.members.length" class="card flow-card">
          <h3>{{ t("episode.flowTitle") }}</h3>
          <div class="flow-list">
            <template v-for="(m, idx) in ep.members" :key="m.id">
              <div class="flow-seg">
                <button
                  type="button"
                  class="flow-seg-main"
                  @click="jumpToAt(ep.segments.find((seg) => seg.conv_id === m.id)?.rows[0]?.start ?? m.start, m.id)"
                >
                  <span class="seg-tag">{{ t("episode.partN", { n: idx + 1 }) }}</span>
                  <span class="seg-time">{{ clock(m.start_local ?? m.start) }}–{{ clock(m.end_local ?? m.end) }}</span>
                  <span v-if="segmented && m.device" class="seg-device">{{ m.device }}</span>
                  <span class="seg-title">{{ m.title ? said(m.title) : t("convItem.untitled") }}</span>
                </button>
                <RouterLink
                  class="seg-open"
                  :to="'/c/' + encodeURIComponent(m.id)"
                  :title="t('episode.openRawSegment')"
                >
                  {{ t("episode.rawPart") }}<Icon name="chevron-right" :size="14" />
                </RouterLink>
              </div>
              <template v-for="(mk, mi) in markersAfter[m.id] ?? []" :key="`${m.id}-mk-${mi}`">
                <div v-if="mk.kind === 'interruption'" class="flow-marker interruption">
                  <div class="marker-info">
                    <Icon name="smartphone" :size="15" />
                    <span class="marker-label">{{
                      t("episode.interruptionBanner", {
                        from: clock(mk.from),
                        to: clock(mk.to),
                        dur: formatDuration(mk.duration_s),
                      })
                    }}</span>
                    <span v-if="mk.title" class="marker-title">{{ mk.title }}</span>
                  </div>
                  <RouterLink
                    v-if="mk.conv_id"
                    class="marker-jump"
                    :to="'/c/' + encodeURIComponent(mk.conv_id)"
                  >
                    {{ t("episode.viewInterruption") }}<Icon name="chevron-right" :size="14" />
                  </RouterLink>
                </div>
                <div v-else-if="mk.kind === 'silence_gap'" class="flow-marker silence">
                  <Icon name="clock" :size="14" />
                  <span>{{
                    t("episode.silenceBanner", {
                      min: mk.gap_min ?? Math.max(5, Math.round(mk.duration_s / 60)),
                      from: clock(mk.from),
                      to: clock(mk.to),
                    })
                  }}</span>
                </div>
              </template>
            </template>
          </div>
        </section>

        <details v-if="s?.continuations?.length && ep.status === 'active'" class="card connections">
          <summary>{{ t("episode.evidence") }}</summary>
          <div v-for="(link, idx) in s.continuations" :key="idx">
            <RouterLink v-for="side in (['previous', 'resumed'] as const)" :key="side"
              :to="{ path: '/c/' + encodeURIComponent(link[side].conv_id), query: { tab: 'transcript', at: link[side].at } }">
              <b>{{ t(`episode.${side}`) }} · {{ clock(link[side].at, true) }}</b>
              {{ link[side].quote }}
            </RouterLink>
          </div>
        </details>

        <!-- Unified Topics -->
        <section v-if="s?.topics?.length" class="card">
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
              <Icon :name="shown('s' + i) ? 'chevron-down' : 'chevron-right'" :size="16" />
              <b>{{ said(tp.title) }}</b>
            </button>
            <button v-if="tp.at" type="button" class="at-jump" @click="jumpToAt(tp.at)">
              {{ clock(tp.at, true) }}
            </button>
            <ul v-if="shown('s' + i)" class="points">
              <li v-for="p in tp.points" :key="p">{{ said(p) }}</li>
            </ul>
          </div>
        </section>

        <!-- Deduplicated Todos -->
        <section v-if="s?.todos?.length" class="card">
          <div class="hrow">
            <h3>{{ t("conv.todos") }}</h3>
            <span class="dedup-hint">{{ t("episode.dedupTodosHint") }}</span>
          </div>
          <ul class="items">
            <li v-for="(td, i) in s.todos" :key="td.id ?? i" class="todo">
              <TodoMarks v-if="td.id && ep.status === 'active'" :id="td.id" :mark="td.mark" />
              <div class="body">
                <div><small v-if="td.revised" class="muted">{{ t("common.revised") }} · </small>{{ td.revised ? td.text : said(td.text) }}</div>
                <div class="sub">
                  <span class="who">
                    <Avatar :name="td.owner" :size="20" />{{
                      td.owner ? speakerLabel(td.owner) : t("common.unknown")
                    }}{{ td.to ? ` → ${speakerLabel(td.to)}` : "" }}
                  </span>
                  <span v-if="td.due" class="due">
                    {{ td.due }}{{ td.due_date ? " · " + td.due_date.slice(5) : ""
                    }}{{ td.due_certainty === "tentative" ? " · " + t("todoItem.tentative") : "" }}
                  </span>
                  <button v-if="td.at" type="button" class="at-jump" @click="jumpToAt(td.at)">
                    {{ clock(td.at, true) }}
                  </button>
                  <span v-if="markOf(td)" :class="{ done: markOf(td) === 'done' }">{{ t(`conv.marked.${markOf(td)}`) }}</span>
                </div>
                <div v-if="td.quote" class="quote">{{ t("conv.quote", { q: td.quote }) }}</div>
              </div>
            </li>
          </ul>
        </section>

        <!-- Unified Decisions -->
        <section v-if="s?.decisions?.length" class="card">
          <h3>{{ t("conv.decisions") }}</h3>
          <ul class="items">
            <li v-for="(d, i) in s.decisions" :key="i" class="decision">
              <div>
                {{ said(d.text) }}
                <button v-if="d.at" type="button" class="at-jump" @click="jumpToAt(d.at)">
                  {{ clock(d.at, true) }}
                </button>
              </div>
              <div v-if="d.quote" class="quote">{{ t("conv.quote", { q: d.quote }) }}</div>
            </li>
          </ul>
        </section>

        <!-- Unified People Points -->
        <section v-if="s?.people?.length" class="card">
          <h3>{{ t("conv.people") }}</h3>
          <div v-for="p in s.people" :key="p.who" class="person-block">
            <div class="person-name">
              <Avatar :name="p.who" :size="22" /><b>{{ speakerLabel(p.who) }}</b>
            </div>
            <ul class="points">
              <li v-for="(pt, pi) in p.points" :key="pi">
                {{ said(pt) }}
                <button
                  v-if="p.points_at?.[pi]"
                  type="button"
                  class="at-jump"
                  @click="jumpToAt(p.points_at[pi])"
                >
                  {{ clock(p.points_at[pi]!, true) }}
                </button>
              </li>
            </ul>
          </div>
        </section>

        <!-- AI Requests -->
        <section v-if="s?.ai_requests?.length" class="card">
          <button class="fold" :aria-expanded="aiOpen" @click="aiOpen = !aiOpen">
            <Icon :name="aiOpen ? 'chevron-down' : 'chevron-right'" :size="16" />
            <b>{{ t("conv.aiRequests", s.ai_requests.length) }}</b>
          </button>
          <ul v-if="aiOpen" class="points">
            <li v-for="(a, i) in s.ai_requests" :key="i">
              {{ said(a.text) }}
              <button v-if="a.at" type="button" class="at-jump" @click="jumpToAt(a.at)">
                {{ clock(a.at, true) }}
              </button>
            </li>
          </ul>
        </section>
      </template>

      <!-- STITCHED TRANSCRIPT TAB -->
      <template v-else>
        <div class="card transcript-card">
          <p v-if="segmented" class="muted">{{ t("episode.segmented") }}</p>
          <template v-for="(seg, idx) in ep.segments" :key="seg.conv_id">
            <div class="seg-header">
              <div class="seg-header-left">
                <span class="seg-tag">{{ t("episode.partN", { n: idx + 1 }) }}</span>
                <span class="seg-time">{{ clock(seg.start_local ?? seg.start) }}–{{ clock(seg.end_local ?? seg.end) }}</span>
                <span v-if="segmented && seg.device" class="seg-device">{{ seg.device }}</span>
                <button v-if="segmented && tracks?.parts.has(seg.conv_id)" class="btn-ghost part-play" type="button"
                  @click="seek(seg.start, true, seg.conv_id)">
                  <Icon name="play" :size="14" />{{ t("episode.playPart") }}
                </button>
                <span v-if="seg.title" class="seg-header-title">{{ said(seg.title) }}</span>
              </div>
              <RouterLink class="seg-open" :to="'/c/' + encodeURIComponent(seg.conv_id)">
                {{ t("episode.rawPart") }}<Icon name="chevron-right" :size="14" />
              </RouterLink>
            </div>

            <TranscriptRow
              v-for="r in seg.rows"
              :key="r.id + r.start"
              :row="r"
              :data-member="seg.conv_id"
              :hit="hit === r.start && (!segmented || seg.conv_id === selected)"
              :seek="row => seek(row.start, true, seg.conv_id)"
            />

            <!-- Explicit cut / interruption / silence divider between stitched segments -->
            <template v-for="(mk, mi) in markersAfter[seg.conv_id] ?? []" :key="`${seg.conv_id}-div-${mi}`">
              <div v-if="mk.kind === 'interruption'" class="cut-divider interruption" role="separator">
                <div class="cut-badge">
                  <Icon name="smartphone" :size="15" />
                  <span>{{ t("episode.cutInterruptionTag") }}</span>
                </div>
                <div class="cut-body">
                  <div class="cut-title">
                    {{ mk.title || t("episode.untitledCall") }}
                  </div>
                  <div class="cut-meta">
                    {{ clock(mk.from, true) }}–{{ clock(mk.to, true) }} · {{ formatDuration(mk.duration_s) }}
                  </div>
                </div>
                <RouterLink
                  v-if="mk.conv_id"
                  class="btn cut-jump"
                  :to="'/c/' + encodeURIComponent(mk.conv_id)"
                >
                  {{ t("episode.viewInterruption") }}<Icon name="chevron-right" :size="15" />
                </RouterLink>
              </div>
              <div v-else-if="mk.kind === 'silence_gap'" class="cut-divider silence" role="separator">
                <Icon name="clock" :size="15" />
                <span>{{
                  t("episode.silenceBanner", {
                    min: mk.gap_min ?? Math.max(5, Math.round(mk.duration_s / 60)),
                    from: clock(mk.from),
                    to: clock(mk.to),
                  })
                }}</span>
              </div>
            </template>
          </template>
        </div>
      </template>
      <PlayerBar v-if="track.device && (tab === 'transcript' || track.playing)" />
    </template>
  </main>
</template>

<style scoped>
.top-row {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  margin-bottom: var(--space-2);
}
.back {
  display: inline-flex;
  align-items: center;
  min-height: 36px;
  margin-left: -4px;
}
.unmerge-btn {
  font-size: var(--fs-xs);
  color: var(--fg-2);
}
.confirm-card {
  border: 1px solid var(--warn);
  background: var(--warn-soft);
}
.confirm-text {
  margin: 0 0 var(--space-3);
  font-size: var(--fs-sm);
  color: var(--fg);
}
.confirm-acts {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-2);
}
.btn-danger {
  border-color: var(--err);
  background: var(--err);
  color: #fff;
  font-weight: 600;
}
.unmerged-banner {
  border-left: 3px solid var(--warn);
}
.unmerged-head {
  font-weight: 600;
  margin-bottom: 4px;
}
.unmerged-banner p {
  margin: 0 0 var(--space-3);
  font-size: var(--fs-sm);
}
.member-links {
  display: flex;
  flex-direction: column;
  gap: var(--space-2);
}
.member-link {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  padding: var(--space-2) var(--space-3);
  border: 1px solid var(--line);
  border-radius: var(--radius-sm);
  color: var(--fg);
  font-size: var(--fs-sm);
  min-height: 40px;
}
.ep-head {
  margin-bottom: var(--space-3);
}
.ep-badges {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-bottom: 6px;
}
.ep-pill {
  display: inline-flex;
  align-items: center;
  padding: 2px 9px;
  border-radius: var(--radius-pill);
  background: var(--accent-soft);
  color: var(--accent);
  font-size: var(--fs-xs);
  font-weight: 600;
}
.ep-pill.warn {
  background: var(--warn-soft);
  color: var(--warn);
}
h1 {
  margin: 0 0 4px;
}
.meta {
  font-size: var(--fs-xs);
  color: var(--muted);
  font-variant-numeric: tabular-nums;
}
.people-row {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-top: var(--space-2);
}
.person-chip {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  font-size: var(--fs-xs);
  color: var(--fg-2);
  background: var(--surface);
  border: 1px solid var(--line);
  border-radius: var(--radius-pill);
  padding: 2px 9px 2px 4px;
}
.tags {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-top: var(--space-2);
}
.tabs {
  display: flex;
  gap: var(--space-1);
  border-bottom: 1px solid var(--line);
  margin: var(--space-3) 0;
}
.tabs [role="tab"] {
  border: 0;
  border-bottom: 2px solid transparent;
  border-radius: 0;
  background: none;
  color: var(--muted);
  padding: 0 var(--space-3);
  min-height: 40px;
  font-weight: 500;
}
.tabs [role="tab"][aria-selected="true"] {
  color: var(--accent);
  border-bottom-color: var(--accent);
  font-weight: 600;
}
.tabs .n {
  margin-left: 6px;
  font-size: var(--fs-xs);
  font-weight: 400;
}
.summary {
  font-size: var(--fs-md);
  line-height: 1.65;
}
.hrow {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  margin-bottom: var(--space-2);
}
.hrow h3,
section > h3 {
  margin: 0 0 var(--space-2);
  font-size: var(--fs-md);
}
.hrow h3 {
  margin-bottom: 0;
}
.dedup-hint {
  font-size: var(--fs-xs);
  color: var(--muted);
}
.connections summary { cursor: pointer; }
.connections a {
  display: block;
  font-size: var(--fs-sm);
  margin-top: var(--space-2);
  overflow-wrap: anywhere;
}
.connections b { display: block; }
.seg-device { overflow-wrap: anywhere; font-size: var(--fs-xs); color: var(--muted); }
.part-play { display: inline-flex; align-items: center; gap: 4px; font-size: var(--fs-xs); }
.flow-list {
  display: flex;
  flex-direction: column;
  gap: var(--space-2);
}
.flow-seg {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  padding: 6px 10px;
  border: 1px solid var(--line);
  border-radius: var(--radius-sm);
  background: var(--bg);
}
.flow-seg-main {
  flex: 1;
  min-width: 0;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
  border: 0;
  background: none;
  padding: 0;
  min-height: 32px;
  color: var(--fg);
  text-align: left;
  font-size: var(--fs-sm);
}
.seg-tag {
  flex: none;
  padding: 1px 7px;
  border-radius: var(--radius-pill);
  background: var(--accent-soft);
  color: var(--accent);
  font-size: 11px;
  font-weight: 600;
}
.seg-time {
  min-width: 0;
  font-size: var(--fs-xs);
  color: var(--muted);
  font-variant-numeric: tabular-nums;
}
.seg-title {
  min-width: 0;
  flex: 1;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.seg-open {
  flex: none;
  display: inline-flex;
  align-items: center;
  gap: 2px;
  font-size: var(--fs-xs);
  color: var(--accent);
  white-space: nowrap;
}
.flow-marker {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  padding: 8px 10px;
  border-radius: var(--radius-sm);
  font-size: var(--fs-xs);
}
.flow-marker.interruption {
  background: var(--warn-soft);
  color: var(--fg);
  border: 1px dashed var(--warn);
}
.flow-marker.silence {
  justify-content: flex-start;
  background: transparent;
  color: var(--muted);
  border: 1px dashed var(--line);
}
.marker-info {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
  min-width: 0;
}
.marker-label {
  color: var(--warn);
  font-weight: 600;
}
.marker-title {
  color: var(--fg);
}
.marker-jump {
  display: inline-flex;
  align-items: center;
  gap: 2px;
  font-weight: 600;
  color: var(--accent);
  white-space: nowrap;
}
.topic + .topic {
  margin-top: var(--space-2);
  padding-top: var(--space-2);
  border-top: 1px solid var(--line);
}
.fold {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  border: 0;
  background: none;
  padding: 0;
  min-height: 32px;
  color: var(--fg);
  text-align: left;
}
.points {
  margin: 4px 0 0;
  padding-left: 22px;
  font-size: var(--fs-sm);
  color: var(--fg-2);
}
.points li + li {
  margin-top: 4px;
}
.at-jump {
  border: 0;
  background: none;
  color: var(--accent);
  font-size: var(--fs-xs);
  font-variant-numeric: tabular-nums;
  padding: 0 4px;
  min-height: 24px;
}
.items {
  list-style: none;
  margin: 0;
  padding: 0;
}
.items li + li {
  margin-top: var(--space-2);
  padding-top: var(--space-2);
  border-top: 1px solid var(--line);
}
.todo {
  display: flex;
  align-items: flex-start;
  gap: var(--space-2);
}
.todo .body {
  flex: 1;
  min-width: 0;
  font-size: var(--fs-sm);
}
.sub {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
  margin-top: 4px;
  font-size: var(--fs-xs);
  color: var(--muted);
}
.who {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  color: var(--fg-2);
}
.done {
  color: var(--ok);
  font-weight: 500;
}
.quote {
  margin-top: 4px;
  font-size: var(--fs-xs);
  color: var(--muted);
  border-left: 2px solid var(--line);
  padding-left: var(--space-2);
}
.decision {
  font-size: var(--fs-sm);
}
.person-block + .person-block {
  margin-top: var(--space-3);
  padding-top: var(--space-3);
  border-top: 1px solid var(--line);
}
.person-name {
  display: flex;
  align-items: center;
  gap: 6px;
  font-size: var(--fs-sm);
}
.transcript-card {
  padding-top: var(--space-3);
  margin-bottom: 72px;
}
.seg-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  padding: 6px 10px;
  margin-bottom: var(--space-2);
  border-radius: var(--radius-sm);
  background: var(--bg);
}
.seg-header-left {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
  min-width: 0;
}
.seg-header-title {
  font-size: var(--fs-xs);
  color: var(--fg-2);
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.cut-divider {
  margin: var(--space-4) 0;
  border-radius: var(--radius-sm);
}
.cut-divider.interruption {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-2) var(--space-3);
  padding: var(--space-3);
  background: var(--warn-soft);
  border: 1px solid var(--warn);
}
.cut-badge {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  color: var(--warn);
  font-size: var(--fs-xs);
  font-weight: 700;
  white-space: nowrap;
}
.cut-body {
  flex: 1;
  min-width: 140px;
}
.cut-title {
  font-size: var(--fs-sm);
  font-weight: 600;
  color: var(--fg);
}
.cut-meta {
  font-size: var(--fs-xs);
  color: var(--muted);
  font-variant-numeric: tabular-nums;
}
.cut-jump {
  flex: none;
  border-color: var(--warn);
  color: var(--fg);
  font-size: var(--fs-xs);
  font-weight: 600;
}
.cut-divider.silence {
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  padding: 8px var(--space-3);
  border: 1px dashed var(--line);
  color: var(--muted);
  font-size: var(--fs-xs);
}
@media (max-width: 600px) {
  .cut-divider.interruption {
    flex-direction: column;
    align-items: stretch;
  }
  .cut-jump {
    width: 100%;
  }
}
</style>
