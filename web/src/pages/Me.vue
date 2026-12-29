<script setup lang="ts">
import { computed, defineAsyncComponent, onBeforeUnmount, onMounted, ref } from "vue";
import AppHeader from "../components/AppHeader.vue";
import Avatar from "../components/Avatar.vue";
import DeviceCard from "../components/DeviceCard.vue";
import DeviceEditor from "../components/DeviceEditor.vue";
import Icon, { type IconName } from "../components/Icon.vue";
import { lang, setLang, t, type Lang } from "../i18n";
import {
  clearVoiceprints,
  engines,
  get,
  getAudioRetention,
  getVoiceprintState,
  hhmm,
  onSessionEnd,
  post,
  setAudioRetention,
  type AudioRetentionPolicy,
  type Due,
  type Recorder,
  type Row,
  type Status,
  type VoiceprintLearningState,
} from "../lib/api";
import { inApp } from "../lib/app";
import { dayLabel } from "../lib/calendar";
import { loadRegistry, type DeviceRegistry, type RegisteredDevice } from "../lib/deviceRegistry";
import { memoryAccess } from "../lib/memory";
import { resolveScope } from "../lib/snapshot";
import { useSocket } from "../lib/socket";
import { speakerLabel } from "../lib/speakers";
import { loadStars, stars } from "../lib/stars";
import { recentDue } from "../lib/todos";
import { toast } from "../lib/toast";

// 我的: each device with audio as a status card (the details on its own page), the starred sentences and the
// reported ones (a long press on a row; each opens its conversation's 原文 there, or the live page at that time while
// the conversation goes on), then the pages that are not a daily read
const status = ref<Status | null>(null);
const MemoryShelf = defineAsyncComponent(() => import("../components/MemoryShelf.vue"));
const memoryScope = ref<string | null>(null);
const access = memoryAccess(() => resolveScope()?.account ?? "", (scope) => { memoryScope.value = scope; });
const unsubscribe = onSessionEnd(access.clear);
onMounted(() => {
  window.cookieStore?.addEventListener("change", access.check);
  window.addEventListener("focus", access.check);
  document.addEventListener("visibilitychange", access.check);
});
onBeforeUnmount(() => {
  window.cookieStore?.removeEventListener("change", access.check);
  window.removeEventListener("focus", access.check);
  document.removeEventListener("visibilitychange", access.check);
  unsubscribe();
  access.clear();
});
const registry = ref<DeviceRegistry | null>(null);
function updateEntry(updated: RegisteredDevice) {
  const devices = registry.value?.devices;
  if (!devices) return;
  const i = devices.findIndex((d) => d.id === updated.id);
  if (i !== -1) devices[i] = updated;
}
onMounted(async () => {
  try {
    registry.value = await loadRegistry();
  } catch (e) {
    toast(e instanceof Error ? e.message : String(e));
  }
});
const due = ref<Due[] | null>(null);
const audioRetention = ref<AudioRetentionPolicy | null>(null);
const retentionSaving = ref(false);
const voiceprintState = ref<VoiceprintLearningState | null>(null);
const clearingVoiceprints = ref(false);
const clearDialog = ref<HTMLDialogElement | null>(null);

async function load() {
  const next = await access.refresh(() => get<Status>("/api/status"));
  if (next) status.value = next;
}
onMounted(load);
onMounted(async () => (due.value = await get<Due[]>("/api/todos/due").catch(() => null)));
onMounted(async () => {
  if (import.meta.env.MODE === "demo") return;
  audioRetention.value = await getAudioRetention().catch(() => null);
});
onMounted(async () => {
  if (import.meta.env.MODE === "demo") return;
  voiceprintState.value = await getVoiceprintState().catch(() => null);
});
useSocket((m) => {
  if (m.type !== "status") return;
  // This socket may still be connected to the account previously open in a different tab.
  access.check();
  if (m.memory_capture !== true && memoryScope.value !== null) access.clear();
  status.value = m;
}, load);
const STARS = 3; // the newest; the rest folded
// the devices by name (the status every 2 s must not swap the cards under a finger, 11-13): one whose pipeline runs as
// its full status; one that last recorded more than OLD_DAYS ago folded at the bottom
const OLD_DAYS = 7;
const recorders = computed(() => {
  const recent: Recorder[] = [],
    older: Recorder[] = [],
    archived: Recorder[] = [];
  const entries = new Map(registry.value?.devices.map((entry) => [entry.raw_device, entry]));
  const byName = [...(status.value?.recorders ?? [])].sort((a, b) => (a.device < b.device ? -1 : 1));
  for (const r of byName) {
    const d = status.value?.devices?.find((x) => x.device === r.device);
    const old = !d?.recording && Date.now() - +new Date(r.audio_end ?? 0) > OLD_DAYS * 86400000;
    const entry = entries.get(r.device);
    (entry?.archived ? archived : old ? older : recent).push(d ?? r);
  }
  const streams = new Set(byName.map((r) => r.device));
  const extra = (registry.value?.devices ?? []).filter((d) => !d.raw_device || !streams.has(d.raw_device));
  const inactive = extra.filter((d) => !d.archived);
  const archivedExtra = extra.filter((d) => d.archived);
  return { recent, older, archived, entries, inactive, archivedExtra, archivedCount: archived.length + archivedExtra.length };
});
const allStars = ref(false);
onMounted(() => void loadStars().catch(() => {}));
type Report = { id: number; at: string; note: string; start: string; conv: string | null; row: Row };
const reports = ref<Report[]>([]),
  allReports = ref(false);
onMounted(async () => (reports.value = await get<Report[]>("/api/reports").catch(() => [])));
const there = (conv: string | null | undefined, start: string) =>
  conv
    ? { path: `/c/${conv}`, query: { at: start } }
    : { path: "/live", query: { day: start.slice(0, 10), at: start } };
const head = (s = "") => [...s].slice(0, 24).join("") + ([...s].length > 24 ? "…" : "");

const LINKS = computed(() => {
  const count = due.value ? recentDue(due.value).length : 0;
  const all: { to: string; icon: IconName; title: string; sub: string }[] = [
    {
      to: "/todos",
      icon: "check",
      title: t("me.todos"),
      sub: !due.value
        ? t("me.todosSub")
        : count
          ? t("me.todosDue", count)
          : t("me.todosNone"),
    },
    { to: "/connect", icon: "smartphone", title: t("me.connect"), sub: t("me.connectSub") },
    { to: "/progress", icon: "activity", title: t("me.progress"), sub: t("me.progressSub") },
    { to: "/connect#ai", icon: "sparkles", title: t("me.ai"), sub: t("me.aiSub") },
    { to: "/record", icon: "mic", title: t("me.record"), sub: t("me.recordSub") },
    { to: "/import", icon: "upload", title: t("me.import"), sub: t("me.importSub") },
    { to: "/terms", icon: "list", title: t("me.terms"), sub: t("me.termsSub") },
  ];
  // the online demo (src/demo.ts) has no phone, AI service or recorder to connect and takes no uploads: 待办 and 处理进度 only
  // in the app the phone is connected already: 连接手机 is for another one, from a browser
  return import.meta.env.MODE === "demo"
    ? all.filter((l) => l.to === "/todos" || l.to === "/progress")
    : inApp
      ? all.filter((l) => l.to !== "/connect")
      : all;
});

const RETENTION_ORDER: (number | null)[] = [null, 90, 30, 0];
const retentionChoices = computed(() => {
  const allowed = audioRetention.value?.allowed;
  if (!allowed?.length) return RETENTION_ORDER;
  return RETENTION_ORDER.filter((d) => allowed.includes(d));
});
const retentionLabel = (days: number | null) =>
  days === null
    ? t("me.retentionForever")
    : days === 0
      ? t("me.retentionZero")
      : t("me.retentionDays", { days });

async function pickRetention(days: number | null) {
  if (retentionSaving.value || !audioRetention.value || audioRetention.value.audio_retention_days === days) return;
  retentionSaving.value = true;
  try {
    audioRetention.value = await setAudioRetention(days);
    toast(t("me.retentionSaved"));
  } catch (e) {
    toast(e instanceof Error ? e.message : String(e));
  } finally {
    retentionSaving.value = false;
  }
}

function askClearVoiceprints() {
  if (clearingVoiceprints.value) return;
  clearDialog.value?.showModal();
}

function closeClearDialog() {
  clearDialog.value?.close();
}

async function confirmClearVoiceprints() {
  if (clearingVoiceprints.value) return;
  clearingVoiceprints.value = true;
  try {
    await clearVoiceprints();
    clearDialog.value?.close();
    voiceprintState.value = await getVoiceprintState().catch(() => voiceprintState.value);
    toast(t("me.clearVoiceprintsDone"));
  } catch (e) {
    toast(e instanceof Error ? e.message : String(e));
  } finally {
    clearingVoiceprints.value = false;
  }
}

// the page's language, kept in this browser; the server's too: the models write summaries, recaps and answers in it
const LANGS: [Lang, string][] = [
  ["zh", "中文"],
  ["en", "English"],
];
function pick(l: Lang) {
  localStorage.lang = l;
  setLang(l);
  post("/api/lang", { lang: l }, "PUT").catch((e: Error) => toast(e.message));
}
</script>

<template>
  <AppHeader />
  <main>
    <h1>{{ t("title.me") }}</h1>
    <DeviceCard v-for="d in recorders.recent" :key="d.device" :d="d" :alias="recorders.entries.get(d.device)?.alias" />
    <details v-if="recorders.older.length" class="older">
      <summary>
        <Icon class="chev" name="chevron-right" :size="16" />{{
          t("me.older", { n: recorders.older.length })
        }}
      </summary>
      <DeviceCard v-for="d in recorders.older" :key="d.device" :d="d" :alias="recorders.entries.get(d.device)?.alias" />
    </details>
    <details v-if="recorders.inactive.length" class="older">
      <summary>
        <Icon class="chev" name="chevron-right" :size="16" />{{ t("device.inactive", { n: recorders.inactive.length }) }}
      </summary>
      <DeviceEditor v-for="d in recorders.inactive" :key="d.id" :entry="d" compact @saved="updateEntry" />
    </details>
    <details v-if="recorders.archivedCount" class="older">
      <summary>
        <Icon class="chev" name="chevron-right" :size="16" />{{ t("device.archived", { n: recorders.archivedCount }) }}
      </summary>
      <DeviceCard v-for="d in recorders.archived" :key="d.device" :d="d" :alias="recorders.entries.get(d.device)?.alias" />
      <DeviceEditor v-for="d in recorders.archivedExtra" :key="d.id" :entry="d" compact @saved="updateEntry" />
    </details>
    <MemoryShelf v-if="memoryScope !== null" :key="memoryScope" :account="memoryScope" />
    <section class="card stars">
      <h2><Icon name="star" :size="18" />{{ t("me.stars") }}</h2>
      <p v-if="!stars.length" class="muted">{{ t("me.starsEmpty") }}</p>
      <RouterLink
        v-for="s in allStars ? stars : stars.slice(0, STARS)"
        :key="s.id"
        class="star"
        :to="there(s.conv, s.start)"
      >
        <Avatar :name="s.speaker" />
        <span class="text"
          ><span class="said">{{ s.text }}</span
          ><span class="muted sub"
            >{{ dayLabel(s.start.slice(0, 10)) }} {{ hhmm(s.start) }} · {{ speakerLabel(s.speaker)
            }}{{ s.title ? " · " + s.title : "" }}</span
          ></span
        >
      </RouterLink>
      <button v-if="stars.length > STARS" class="btn-ghost all" @click="allStars = !allStars">
        {{ allStars ? t("me.starsLess") : t("me.starsAll", { n: stars.length }) }}
      </button>
    </section>
    <section class="card stars reports">
      <h2><Icon name="alert-circle" :size="18" />{{ t("me.reports") }}</h2>
      <p v-if="!reports.length" class="muted">{{ t("me.reportsEmpty") }}</p>
      <RouterLink
        v-for="r in allReports ? reports : reports.slice(0, STARS)"
        :key="r.id"
        class="star"
        :to="there(r.conv, r.start)"
      >
        <span class="text"
          ><span class="said">{{ r.note }}</span
          ><span class="muted sub"
            >{{ dayLabel(r.start.slice(0, 10)) }} {{ hhmm(r.start) }} ·
            {{ speakerLabel(r.row.speaker) }}：{{ head(r.row.text) }}</span
          ></span
        >
      </RouterLink>
      <button v-if="reports.length > STARS" class="btn-ghost all" @click="allReports = !allReports">
        {{ allReports ? t("me.starsLess") : t("me.starsAll", { n: reports.length }) }}
      </button>
    </section>
    <div class="card list">
      <RouterLink v-for="l in LINKS" :key="l.to" class="link" :to="l.to">
        <Icon :name="l.icon" :size="22" />
        <span class="text"
          ><b>{{ l.title }}</b
          ><span class="muted">{{ l.sub }}</span></span
        >
        <Icon name="chevron-right" :size="18" class="go" />
      </RouterLink>
      <div v-if="audioRetention !== null" class="link setting-stack" data-testid="me-audio-retention">
        <div class="setting-head">
          <Icon name="clock" :size="22" />
          <span class="text"
            ><b>{{ t("me.retention") }}</b
            ><span class="muted">{{ t("me.retentionSub") }}</span></span
          >
        </div>
        <span class="chips" role="group" :aria-label="t('me.retention')">
          <button
            v-for="days in retentionChoices"
            :key="String(days)"
            class="chip"
            :class="{ on: audioRetention.audio_retention_days === days }"
            :disabled="retentionSaving"
            :data-retention="days === null ? 'forever' : String(days)"
            @click="pickRetention(days)"
          >
            {{ retentionLabel(days) }}
          </button>
        </span>
      </div>
      <div v-if="voiceprintState !== null" class="link" data-testid="me-clear-voiceprints">
        <Icon name="trash-2" :size="22" class="danger-icon" />
        <span class="text"
          ><b>{{ t("me.clearVoiceprints") }}</b
          ><span class="muted">{{ t("me.clearVoiceprintsSub") }}</span></span
        >
        <button
          class="chip danger-btn"
          :disabled="clearingVoiceprints"
          data-testid="me-clear-voiceprints-btn"
          @click="askClearVoiceprints"
        >
          {{ t("me.clearVoiceprintsBtn") }}
        </button>
      </div>
      <div class="link">
        <Icon name="globe" :size="22" />
        <span class="text"
          ><b>{{ t("me.lang") }}</b
          ><span class="muted">{{ t("me.langSub") }}</span></span
        >
        <span class="langs">
          <button
            v-for="[l, name] in LANGS"
            :key="l"
            class="chip"
            :class="{ on: lang() === l }"
            @click="pick(l)"
          >
            {{ name }}
          </button>
        </span>
      </div>
      <div class="link">
        <Icon name="alert-circle" :size="22" />
        <span class="text"
          ><b>{{ t("me.about") }}</b
          ><span class="muted"
            >AllDayRec · {{ t("me.version", { commit: status?.commit || "—" })
            }}{{ status?.engine ? " · " + t("me.engine", { engine: engines(status) }) : "" }}</span
          ></span
        >
      </div>
    </div>

    <dialog ref="clearDialog" class="confirm-dialog" @click.self="closeClearDialog">
      <h3>{{ t("me.clearVoiceprintsConfirmTitle") }}</h3>
      <p class="muted">{{ t("me.clearVoiceprintsConfirmBody") }}</p>
      <div class="dialog-actions">
        <button type="button" class="chip" :disabled="clearingVoiceprints" @click="closeClearDialog">
          {{ t("me.clearVoiceprintsCancel") }}
        </button>
        <button
          type="button"
          class="chip danger-solid"
          :disabled="clearingVoiceprints"
          data-testid="me-clear-voiceprints-confirm"
          @click="confirmClearVoiceprints"
        >
          {{ t("me.clearVoiceprintsConfirmAction") }}
        </button>
      </div>
    </dialog>
  </main>
</template>

<style scoped>
h1 {
  margin: var(--space-3) 0 var(--space-4);
}
/* the devices idle 7+ days: a grey line that opens to their cards, its chevron turning */
.older > summary {
  display: flex;
  align-items: center;
  gap: var(--space-1);
  padding: var(--space-1) 0 var(--space-3);
  font-size: var(--fs-sm);
  color: var(--muted);
  cursor: pointer;
  list-style: none;
}
.older > summary::-webkit-details-marker {
  display: none;
}
@media (prefers-reduced-motion: no-preference) {
  .chev {
    transition: transform 0.15s;
  }
}
.older[open] .chev {
  transform: rotate(90deg);
}
/* one card, a row each, a line between */
.list {
  padding: 0 var(--space-4);
}
.link {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  padding: var(--space-3) 0;
}
.link + .link {
  border-top: 1px solid var(--line);
}
a.link {
  color: var(--fg);
}
.link > .icon:first-child,
.setting-head > .icon:first-child {
  color: var(--accent);
}
.link > .danger-icon:first-child {
  color: var(--danger, #c62828);
}
.setting-stack {
  flex-direction: column;
  align-items: stretch;
  gap: var(--space-2);
}
.setting-head {
  display: flex;
  align-items: center;
  gap: var(--space-3);
}
.chips {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-2);
  padding-left: calc(22px + var(--space-3));
}
.danger-btn {
  flex: none;
  color: var(--danger, #c62828);
  border-color: color-mix(in srgb, var(--danger, #c62828) 40%, var(--line));
}
.danger-solid {
  background: var(--danger, #c62828);
  border-color: var(--danger, #c62828);
  color: #fff;
}
.confirm-dialog {
  max-width: min(350px, calc(100vw - 32px));
  width: 100%;
  border: 1px solid var(--line);
  border-radius: var(--radius-lg, 16px);
  padding: var(--space-4);
  background: var(--surface, var(--bg));
  color: var(--fg);
}
.confirm-dialog::backdrop {
  background: rgba(0, 0, 0, 0.45);
}
.confirm-dialog h3 {
  margin: 0 0 var(--space-2);
  font-size: var(--fs-md);
}
.confirm-dialog p {
  margin: 0 0 var(--space-4);
  font-size: var(--fs-sm);
  line-height: 1.5;
}
.dialog-actions {
  display: flex;
  justify-content: flex-end;
  gap: var(--space-2);
}
.text {
  flex: 1;
  min-width: 0;
  display: flex;
  flex-direction: column;
}
.text .muted {
  font-size: var(--fs-sm);
}
.go {
  color: var(--muted);
}
.langs {
  display: flex;
  gap: var(--space-2);
}
.stars h2 {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  margin: 0 0 var(--space-1);
  font-size: var(--fs-md);
}
.stars h2 .icon {
  color: var(--warn);
  fill: currentColor;
}
.reports h2 .icon {
  fill: none;
}
.stars > p {
  margin: 0;
  font-size: var(--fs-sm);
}
.star {
  display: flex;
  align-items: flex-start;
  gap: var(--space-3);
  padding: var(--space-3) 0;
  color: var(--fg);
}
.star + .star {
  border-top: 1px solid var(--line);
}
.star .avatar {
  margin-top: 2px;
}
.said {
  display: -webkit-box;
  -webkit-line-clamp: 2;
  -webkit-box-orient: vertical;
  overflow: hidden;
}
.text .sub {
  font-size: var(--fs-xs);
}
.all {
  width: 100%;
  margin-top: var(--space-1);
}
</style>
