<script setup lang="ts">
import { computed, defineAsyncComponent, onBeforeUnmount, onMounted, ref, watch } from "vue";
import AppHeader from "../components/AppHeader.vue";
import Avatar from "../components/Avatar.vue";
import DeviceCard from "../components/DeviceCard.vue";
import DeviceEditor from "../components/DeviceEditor.vue";
import Icon from "../components/Icon.vue";
import MeRow from "../components/MeRow.vue";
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
import { askAccount, inApp, openNative, type AppAccount } from "../lib/app";
import { dayLabel } from "../lib/calendar";
import { loadRegistry, type DeviceRegistry, type RegisteredDevice } from "../lib/deviceRegistry";
import { memoryAccess } from "../lib/memory";
import { resolveScope } from "../lib/snapshot";
import { useSocket } from "../lib/socket";
import { speakerLabel } from "../lib/speakers";
import { loadStars, stars } from "../lib/stars";
import { recentDue } from "../lib/todos";
import { toast } from "../lib/toast";

// 我的: the account (in the app; in a browser the server), then three groups and the app's settings. Devices: each with
// audio as a status card (the details on its own page), those not in use folded. Records: the starred sentences and the
// reported ones (a long press on a row; each opens its conversation's 原文 there, or the live page at that time while
// the conversation goes on), memory, to-dos, imports, terms. Data and preferences: what the server keeps, AI, language
const DEMO = import.meta.env.MODE === "demo";
// the app's answer: it has pages of its own for the account, 数据与偏好 and 设置
const account = ref<AppAccount | null>(null);
onMounted(() => askAccount((a) => (account.value = a)));
const host = location.host;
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

// the server cannot be reached now; the last status stays, for the devices
const offline = ref(false);
async function load() {
  if (!status.value) offline.value = false;
  const next = await access.refresh(() => get<Status>("/api/status"));
  if (next) status.value = next;
  if (next || !status.value) offline.value = !next;
}
const connection = computed(() =>
  offline.value
    ? t("me.unreachable")
    : status.value
      ? t("me.connected", { commit: status.value.commit || "—" })
      : t("common.loading"),
);
onMounted(load);
onMounted(async () => (due.value = await get<Due[]>("/api/todos/due").catch(() => null)));
onMounted(async () => {
  if (DEMO) return;
  audioRetention.value = await getAudioRetention().catch(() => null);
});
onMounted(async () => {
  if (DEMO) return;
  voiceprintState.value = await getVoiceprintState().catch(() => null);
});
const { connected } = useSocket((m) => {
  if (m.type !== "status") return;
  // This socket may still be connected to the account previously open in a different tab.
  access.check();
  if (m.memory_capture !== true && memoryScope.value !== null) access.clear();
  status.value = m;
}, load);
// a drop the socket mends by itself (it tries every 2 s) is not worth a word
let lost: ReturnType<typeof setTimeout> | undefined;
watch(connected, (on) => {
  clearTimeout(lost);
  if (on) offline.value = false;
  else lost = setTimeout(() => (offline.value = true), 5000);
});
onBeforeUnmount(() => clearTimeout(lost));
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
  const archivedCount = archived.length + archivedExtra.length;
  const folded = older.length + inactive.length + archivedCount;
  return { recent, older, archived, entries, inactive, archivedExtra, archivedCount, folded };
});
onMounted(() => void loadStars().catch(() => {}));
type Report = { id: number; at: string; note: string; start: string; conv: string | null; row: Row };
const reports = ref<Report[]>([]);
onMounted(async () => (reports.value = await get<Report[]>("/api/reports").catch(() => [])));
const there = (conv: string | null | undefined, start: string) =>
  conv
    ? { path: `/c/${conv}`, query: { at: start } }
    : { path: "/live", query: { day: start.slice(0, 10), at: start } };
const head = (s = "") => [...s].slice(0, 24).join("") + ([...s].length > 24 ? "…" : "");

const todosSub = computed(() => {
  if (!due.value) return t("me.todosSub");
  const n = recentDue(due.value).length;
  return n ? t("me.todosDue", n) : t("me.todosNone");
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
    <h1 class="me-title">{{ t("title.me") }}</h1>
    <!-- the online demo has no server, and an app from before the card shows the account itself -->
    <button v-if="account" type="button" class="card account" data-testid="me-account" @click="openNative('account')">
      <span class="face"><Icon :name="account.mode === 'managed' ? 'user' : 'home'" :size="24" /></span>
      <span class="text"
        ><b>{{ account.label }}</b
        ><span class="muted">{{
          [t(`me.mode.${account.mode}`), account.method].filter(Boolean).join(" · ")
        }}</span></span
      >
      <Icon name="chevron-right" :size="18" class="muted" />
    </button>
    <section v-else-if="!inApp && !DEMO" class="card account" data-testid="me-server">
      <span class="face"><Icon name="globe" :size="24" /></span>
      <span class="text"
        ><b>{{ host }}</b
        ><span :class="offline ? 'bad' : 'muted'">{{ connection }}</span></span
      >
      <button v-if="offline" type="button" @click="load">{{ t("common.retry") }}</button>
    </section>

    <h2>{{ t("me.groupDevices") }}</h2>
    <DeviceCard v-for="d in recorders.recent" :key="d.device" :d="d" :alias="recorders.entries.get(d.device)?.alias" />
    <p v-if="status && !recorders.recent.length" class="card muted none">
      {{ t(recorders.folded ? "me.noRecent" : "me.noDevices") }}
    </p>
    <details v-if="recorders.folded" class="other">
      <summary>
        <Icon class="chev" name="chevron-right" :size="16" />{{ t("me.otherDevices", { n: recorders.folded }) }}
      </summary>
      <template v-if="recorders.older.length">
        <h3>{{ t("me.older", { n: recorders.older.length }) }}</h3>
        <DeviceCard v-for="d in recorders.older" :key="d.device" :d="d" :alias="recorders.entries.get(d.device)?.alias" />
      </template>
      <template v-if="recorders.inactive.length">
        <h3>{{ t("device.inactive", { n: recorders.inactive.length }) }}</h3>
        <DeviceEditor v-for="d in recorders.inactive" :key="d.id" :entry="d" compact @saved="updateEntry" />
      </template>
      <template v-if="recorders.archivedCount">
        <h3>{{ t("device.archived", { n: recorders.archivedCount }) }}</h3>
        <DeviceCard v-for="d in recorders.archived" :key="d.device" :d="d" :alias="recorders.entries.get(d.device)?.alias" />
        <DeviceEditor v-for="d in recorders.archivedExtra" :key="d.id" :entry="d" compact @saved="updateEntry" />
      </template>
    </details>
    <div class="card list">
      <MeRow icon="activity" to="/progress" :title="t('me.progress')" :sub="t('me.progressSub')" />
      <!-- for a browser: the app is a connected phone, and records by itself -->
      <template v-if="!inApp && !DEMO">
        <MeRow icon="smartphone" to="/connect" :title="t('me.connect')" :sub="t('me.connectSub')" />
        <MeRow icon="mic" to="/record" :title="t('me.record')" :sub="t('me.recordSub')" />
      </template>
    </div>

    <h2>{{ t("me.groupRecords") }}</h2>
    <div class="card list">
      <details class="fold">
        <summary>
          <MeRow icon="star" :title="t('me.stars')" :sub="stars.length ? head(stars[0].text ?? '') : t('me.starsEmpty')">
            <span v-if="stars.length" class="muted">{{ stars.length }}</span>
            <Icon class="chev muted" name="chevron-right" :size="18" />
          </MeRow>
        </summary>
        <RouterLink v-for="s in stars" :key="s.id" class="quote" :to="there(s.conv, s.start)">
          <Avatar :name="s.speaker" />
          <span class="text"
            ><span class="said">{{ s.text }}</span
            ><span class="muted sub"
              >{{ dayLabel(s.start.slice(0, 10)) }} {{ hhmm(s.start) }} · {{ speakerLabel(s.speaker)
              }}{{ s.title ? " · " + s.title : "" }}</span
            ></span
          >
        </RouterLink>
      </details>
      <MemoryShelf v-if="memoryScope !== null" :key="memoryScope" :account="memoryScope" />
      <MeRow icon="check" to="/todos" :title="t('me.todos')" :sub="todosSub" />
      <template v-if="!DEMO">
        <MeRow icon="upload" to="/import" :title="t('me.import')" :sub="t('me.importSub')" />
        <MeRow icon="captions" to="/terms" :title="t('me.terms')" :sub="t('me.termsSub')" />
      </template>
      <details class="fold">
        <summary>
          <MeRow
            icon="alert-circle"
            :title="t('me.reports')"
            :sub="reports.length ? head(reports[0].note) : t('me.reportsEmpty')"
          >
            <span v-if="reports.length" class="muted">{{ reports.length }}</span>
            <Icon class="chev muted" name="chevron-right" :size="18" />
          </MeRow>
        </summary>
        <RouterLink v-for="r in reports" :key="r.id" class="quote" :to="there(r.conv, r.start)">
          <span class="text"
            ><span class="said">{{ r.note }}</span
            ><span class="muted sub"
              >{{ dayLabel(r.start.slice(0, 10)) }} {{ hhmm(r.start) }} ·
              {{ speakerLabel(r.row.speaker) }}{{ t("me.colon") }}{{ head(r.row.text) }}</span
            ></span
          >
        </RouterLink>
      </details>
    </div>

    <h2>{{ t("me.groupData") }}</h2>
    <div class="card list">
      <!-- in the app these are on its 数据与偏好 -->
      <MeRow
        v-if="account"
        icon="settings"
        button
        :title="t('me.data')"
        :sub="t('me.dataSub')"
        data-testid="me-data"
        @click="openNative('data')"
      />
      <template v-else>
        <MeRow
          v-if="audioRetention !== null"
          icon="clock"
          :title="t('me.retention')"
          :sub="t('me.retentionSub')"
          data-testid="me-audio-retention"
        >
          <template #below>
            <span class="chips" role="group" :aria-label="t('me.retention')">
              <button
                v-for="days in retentionChoices"
                :key="String(days)"
                class="chip"
                :class="{ on: audioRetention.audio_retention_days === days }"
                :aria-pressed="audioRetention.audio_retention_days === days"
                :disabled="retentionSaving"
                :data-retention="days === null ? 'forever' : String(days)"
                @click="pickRetention(days)"
              >
                {{ retentionLabel(days) }}
              </button>
            </span>
          </template>
        </MeRow>
        <MeRow
          v-if="voiceprintState !== null"
          icon="trash-2"
          :title="t('me.clearVoiceprints')"
          :sub="t('me.clearVoiceprintsSub')"
          data-testid="me-clear-voiceprints"
        >
          <button
            class="chip danger"
            :disabled="clearingVoiceprints"
            data-testid="me-clear-voiceprints-btn"
            @click="askClearVoiceprints"
          >
            {{ t("me.clearVoiceprintsBtn") }}
          </button>
        </MeRow>
      </template>
      <MeRow v-if="!DEMO" icon="sparkles" to="/connect#ai" :title="t('me.ai')" :sub="t('me.aiSub')" />
      <MeRow icon="globe" :title="t('me.lang')" :sub="t('me.langSub')">
        <template #below>
          <span class="chips" role="group" :aria-label="t('me.lang')">
            <button
              v-for="[l, name] in LANGS"
              :key="l"
              class="chip"
              :class="{ on: lang() === l }"
              :aria-pressed="lang() === l"
              @click="pick(l)"
            >
              {{ name }}
            </button>
          </span>
        </template>
      </MeRow>
    </div>

    <h2>{{ t("me.groupGeneral") }}</h2>
    <div class="card list">
      <MeRow
        v-if="account"
        icon="smartphone"
        button
        :title="t('me.settings')"
        :sub="t('me.settingsSub')"
        data-testid="me-settings"
        @click="openNative('settings')"
      />
      <MeRow
        icon="alert-circle"
        :title="t('me.about')"
        :sub="
          `AllDayRec · ${t('me.version', { commit: status?.commit || '—' })}` +
          (status?.engine ? ' · ' + t('me.engine', { engine: engines(status) }) : '')
        "
      />
    </div>

    <dialog ref="clearDialog" class="confirm-dialog" @click.self="closeClearDialog">
      <h3>{{ t("me.clearVoiceprintsConfirmTitle") }}</h3>
      <p class="muted">{{ t("me.clearVoiceprintsConfirmBody") }}</p>
      <div class="dialog-actions">
        <button type="button" :disabled="clearingVoiceprints" @click="closeClearDialog">
          {{ t("me.clearVoiceprintsCancel") }}
        </button>
        <button
          type="button"
          class="danger-solid"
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
main {
  max-width: 680px;
}
h1 {
  margin: var(--space-3) 0 var(--space-4);
}
/* the app's own bar has the page's name */
:global(html.in-app main > h1.me-title) {
  display: none;
}
h2 {
  margin: var(--space-5) var(--space-1) var(--space-2);
  font-size: var(--fs-sm);
  color: var(--muted);
}
h3 {
  margin: var(--space-2) var(--space-1);
  font-size: var(--fs-sm);
  font-weight: 500;
  color: var(--muted);
}
.account {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  width: 100%;
  border: 0;
  color: var(--fg);
  font-size: var(--fs-md);
  text-align: start;
}
.face {
  flex: none;
  display: grid;
  place-items: center;
  width: 48px;
  height: 48px;
  border-radius: 50%;
  color: var(--accent);
  background: var(--accent-soft);
}
.text {
  flex: 1;
  min-width: 0;
  display: flex;
  flex-direction: column;
  line-height: 1.45;
  overflow-wrap: anywhere;
}
.account .text > span {
  font-size: var(--fs-sm);
}
.none {
  font-size: var(--fs-sm);
}
/* the devices not in use: a grey line that opens to their cards, its chevron turning */
.other > summary {
  display: flex;
  align-items: center;
  gap: var(--space-1);
  min-height: 36px;
  margin-bottom: var(--space-2);
  font-size: var(--fs-sm);
  color: var(--muted);
}
summary {
  cursor: pointer;
  list-style: none;
}
summary::-webkit-details-marker {
  display: none;
}
@media (prefers-reduced-motion: no-preference) {
  .chev {
    transition: transform 0.15s;
  }
}
details[open] > summary .chev {
  transform: rotate(90deg);
}
/* one card, a row each, a line between */
.list {
  padding: 0 var(--space-4);
}
.list > * + * {
  border-top: 1px solid var(--line);
}
.chips {
  display: flex;
  flex-wrap: wrap;
  gap: var(--space-2);
  margin-top: var(--space-2);
}
.chips .chip {
  min-height: 32px;
}
.chip.danger {
  color: var(--err);
  background: var(--err-soft);
}
.danger-solid {
  border-color: var(--err);
  background: var(--err);
  color: var(--surface);
}
.confirm-dialog {
  max-width: min(350px, calc(100vw - 32px));
  width: 100%;
  border: 1px solid var(--line);
  border-radius: var(--radius);
  padding: var(--space-4);
  background: var(--surface);
  color: var(--fg);
}
.confirm-dialog::backdrop {
  background: rgba(0, 0, 0, 0.45);
}
.confirm-dialog h3 {
  margin: 0 0 var(--space-2);
  font-size: var(--fs-md);
  font-weight: 600;
  color: var(--fg);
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
.quote {
  display: flex;
  align-items: flex-start;
  gap: var(--space-3);
  padding: var(--space-3) 0;
  border-top: 1px solid var(--line);
  color: var(--fg);
}
.quote .avatar {
  margin-top: 2px;
}
.said {
  display: -webkit-box;
  -webkit-line-clamp: 2;
  -webkit-box-orient: vertical;
  overflow: hidden;
}
.sub {
  font-size: var(--fs-xs);
}
</style>
