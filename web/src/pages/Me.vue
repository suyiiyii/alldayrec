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
import { inApp, ME_VIEWS } from "../lib/app";
import { dayLabel } from "../lib/calendar";
import { loadRegistry, type DeviceRegistry, type RegisteredDevice } from "../lib/deviceRegistry";
import { memoryAccess } from "../lib/memory";
import { resolveScope } from "../lib/snapshot";
import { useSocket } from "../lib/socket";
import { speakerLabel } from "../lib/speakers";
import { loadStars, stars } from "../lib/stars";
import { recentDue } from "../lib/todos";
import { toast } from "../lib/toast";

// 我的: the server (in a browser), then three groups. The app has the account, the to-dos, the imports and 设置 on its own
// 我的: it opens this page with ?view=saved (the starred sentences, memory, the reports) or ?view=devices alone; 1.8.0
// uses ?view=records (devices and records) and ?view=language. Devices: each with audio as a status card (the details on
// its own page), those not in use folded. Records: the starred sentences and the reported ones (a long press on a row;
// each opens its conversation's 原文 there, or the live page at that time while the conversation goes on), memory,
// to-dos, imports, terms. Settings: what the server keeps, AI, language, progress, the version
const DEMO = import.meta.env.MODE === "demo";
const { view } = defineProps<{ view?: string }>();
const host = location.host;
const status = ref<Status | null>(null);
const MemoryShelf = defineAsyncComponent(() => import("../components/MemoryShelf.vue"));
const memoryScope = ref<string | null>(null);
const access = memoryAccess(
  () => resolveScope()?.account ?? "",
  (scope) => {
    memoryScope.value = scope;
  },
);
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
const due = ref<Due[] | null>(null);
const audioRetention = ref<AudioRetentionPolicy | null>(null);
const retentionSaving = ref(false);
type VoiceSettings = VoiceprintLearningState & {
  check_frequency?: "daily" | "weekly" | "paused";
  ignored?: { id: number; at: string; excerpt?: string }[];
};
const voiceprintState = ref<VoiceSettings | null>(null);
const savingCheck = ref(false);
async function changeCheck(answer: "resume" | "restore", id?: number) {
  savingCheck.value = true;
  try {
    await post("/api/voice-check", { answer, id });
    voiceprintState.value = await getVoiceprintState();
    toast(t(answer === "resume" ? "voiceCheck.resumed" : "voiceCheck.restored"));
  } catch {
    toast(t("voiceCheck.failed"));
  } finally {
    savingCheck.value = false;
  }
}
const clearingVoiceprints = ref(false);
const clearDialog = ref<HTMLDialogElement | null>(null);

type Report = {
  id: number;
  at: string;
  note: string;
  start: string;
  conv: string | null;
  row: Row;
};
const reports = ref<Report[]>([]);
// what the page asks for once, and the views that show it ("" is the whole page): a part that fails is asked for again
// at the next retry or reconnect
type Part = [views: string[], load: () => Promise<unknown>];
let gone = false;
onBeforeUnmount(() => (gone = true));
const shown = (views: string[]) => !gone && views.includes(view ?? "");
const DEVICES = ["", "records", "devices"];
const missing = new Set<Part>([
  [DEVICES, async () => {
    try {
      registry.value = await loadRegistry();
    } catch (e) {
      if (shown(DEVICES)) toast(e instanceof Error ? e.message : String(e)); // not over another view by now
      throw e;
    }
  }],
  [["", "records"], async () => (due.value = await get<Due[]>("/api/todos/due"))],
  [["", "records", "saved"], async () => (reports.value = await get<Report[]>("/api/reports"))],
  [["", "records", "saved"], loadStars],
]);
if (!DEMO) {
  missing.add([[""], async () => (audioRetention.value = await getAudioRetention())]);
  missing.add([[""], async () => (voiceprintState.value = await getVoiceprintState())]);
}
function fill() {
  for (const part of [...missing]) {
    if (!shown(part[0])) continue;
    missing.delete(part);
    part[1]().catch(() => missing.add(part));
  }
}
watch(() => view, fill);

// the server cannot be reached now; the last status stays, for the devices
const offline = ref(false);
async function load() {
  fill();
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
  if (on) {
    offline.value = false;
    fill();
  } else lost = setTimeout(() => (offline.value = true), 5000);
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
  days === null ? t("me.retentionForever") : days === 0 ? t("me.retentionZero") : t("me.retentionDays", { days });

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
    <h1 class="me-title">{{ t(ME_VIEWS.get(view ?? "") ?? "title.me") }}</h1>
    <!-- the online demo has no server; the app shows the account itself: here only that it cannot be reached -->
    <section v-if="!DEMO && (!inApp || offline)" class="card account" data-testid="me-server">
      <span class="face"><Icon name="globe" :size="24" /></span>
      <span class="text"
        ><b>{{ host }}</b
        ><span :class="offline ? 'bad' : 'muted'">{{ connection }}</span></span
      >
      <button v-if="offline" type="button" @click="load">{{ t("common.retry") }}</button>
    </section>

    <template v-if="!view || view === 'records' || view === 'devices'">
      <h2 v-if="view !== 'devices'">{{ t("me.groupDevices") }}</h2>
      <DeviceCard
        v-for="d in recorders.recent"
        :key="d.device"
        :d="d"
        :alias="recorders.entries.get(d.device)?.alias"
      />
      <p v-if="status && !recorders.recent.length" class="card muted none">
        {{ t(recorders.folded ? "me.noRecent" : "me.noDevices") }}
      </p>
      <details v-if="recorders.folded" class="other" :open="view === 'devices'">
        <summary>
          <Icon class="chev" name="chevron-right" :size="16" />{{ t("me.otherDevices", { n: recorders.folded }) }}
        </summary>
        <template v-if="recorders.older.length">
          <h3>{{ t("me.older", { n: recorders.older.length }) }}</h3>
          <DeviceCard
            v-for="d in recorders.older"
            :key="d.device"
            :d="d"
            :alias="recorders.entries.get(d.device)?.alias"
          />
        </template>
        <template v-if="recorders.inactive.length">
          <h3>{{ t("device.inactive", { n: recorders.inactive.length }) }}</h3>
          <DeviceEditor v-for="d in recorders.inactive" :key="d.id" :entry="d" compact @saved="updateEntry" />
        </template>
        <template v-if="recorders.archivedCount">
          <h3>{{ t("device.archived", { n: recorders.archivedCount }) }}</h3>
          <DeviceCard
            v-for="d in recorders.archived"
            :key="d.device"
            :d="d"
            :alias="recorders.entries.get(d.device)?.alias"
          />
          <DeviceEditor v-for="d in recorders.archivedExtra" :key="d.id" :entry="d" compact @saved="updateEntry" />
        </template>
      </details>
      <div v-if="!inApp && !DEMO" class="card list">
        <MeRow icon="smartphone" to="/connect" :title="t('me.connect')" :sub="t('me.connectSub')" />
        <MeRow icon="mic" to="/record" :title="t('me.record')" :sub="t('me.recordSub')" />
      </div>
    </template>
    <template v-if="!view || view === 'records' || view === 'saved'">
      <h2 v-if="view !== 'saved'">{{ t("me.groupRecords") }}</h2>
      <div class="card list">
        <details class="fold">
          <summary>
            <MeRow
              icon="star"
              :title="t('me.stars')"
              :sub="stars.length ? head(stars[0].text ?? '') : t('me.starsEmpty')"
            >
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
        <MeRow v-if="view !== 'saved'" icon="check" to="/todos" :title="t('me.todos')" :sub="todosSub" />
        <template v-if="!DEMO && view !== 'saved'">
          <MeRow icon="upload" to="/import" :title="t('me.import')" :sub="t('me.importSub')" />
          <MeRow icon="captions" to="/terms" :title="t('me.terms')" :sub="t('me.termsSub')" />
          <MeRow v-if="view === 'records'" icon="sparkles" to="/connect#ai" :title="t('me.ai')" :sub="t('me.aiSub')" />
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
                >{{ dayLabel(r.start.slice(0, 10)) }} {{ hhmm(r.start) }} · {{ speakerLabel(r.row.speaker)
                }}{{ t("me.colon") }}{{ head(r.row.text) }}</span
              ></span
            >
          </RouterLink>
        </details>
      </div>
    </template>

    <h2 v-if="!view || view === 'records'">{{ t("me.groupGeneral") }}</h2>
    <div v-if="!view || view === 'language'" class="card list">
      <template v-if="!view">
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
        <template
          v-if="
            voiceprintState?.allowed && voiceprintState.allow_other && !voiceprintState.geo_blocked
          "
        >
          <MeRow
            v-if="
              voiceprintState.check_frequency === 'paused' ||
              voiceprintState.check_frequency === 'weekly'
            "
            icon="mic"
            :title="t('voiceCheck.settings')"
            :sub="
              t(
                voiceprintState.check_frequency === 'paused'
                  ? 'voiceCheck.paused'
                  : 'voiceCheck.weekly',
              )
            "
          >
            <button class="chip" :disabled="savingCheck" @click="changeCheck('resume')">
              {{ t("voiceCheck.resume") }}
            </button>
          </MeRow>
          <details v-if="voiceprintState.ignored?.length" class="fold">
            <summary>
              <MeRow icon="mic" :title="t('voiceCheck.list')">
                <span class="muted">{{ voiceprintState.ignored.length }}</span>
                <Icon class="chev muted" name="chevron-right" :size="18" />
              </MeRow>
            </summary>
            <div v-for="voice in voiceprintState.ignored" :key="voice.id" class="quote">
              <span class="text">
                <span v-if="voice.excerpt" class="said">{{ voice.excerpt }}</span>
                <span class="muted sub">{{ new Date(voice.at).toLocaleString() }}</span>
              </span>
              <button
                class="chip"
                :disabled="savingCheck"
                @click="changeCheck('restore', voice.id)"
              >
                {{ t("voiceCheck.restore") }}
              </button>
            </div>
          </details>
        </template>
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
        <MeRow v-if="!DEMO" icon="sparkles" to="/connect#ai" :title="t('me.ai')" :sub="t('me.aiSub')" />
      </template>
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

    <div v-if="!view || view === 'records'" class="card list">
      <details v-if="!view" class="fold">
        <summary>
          <MeRow icon="activity" :title="t('me.advanced')">
            <Icon class="chev muted" name="chevron-right" :size="18" />
          </MeRow>
        </summary>
        <MeRow icon="activity" to="/progress" :title="t('title.progress')" :sub="t('me.progressSub')" />
      </details>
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
