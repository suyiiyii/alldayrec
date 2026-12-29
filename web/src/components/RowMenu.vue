<script setup lang="ts">
import PersonPicker from "./PersonPicker.vue";
import { computed, nextTick, onBeforeUnmount, ref, useTemplateRef, watch } from "vue";
import { useRoute } from "vue-router";
import { t } from "../i18n";
import { ApiError, get, hhmm, hhmmss, onSessionEnd, post, type Row } from "../lib/api";
import { approvedCopy, checkPolicy, feedbackPath, previewCopy, type FeedbackPolicy } from "../lib/feedback";
import { copyText } from "../lib/clipboard";
import { resolveScope } from "../lib/snapshot";
import { clearSelection, isEditable } from "../lib/selection";
import { anonymous, speakerLabel } from "../lib/speakers";
import { setStar, starred } from "../lib/stars";
import { toast } from "../lib/toast";
import Avatar from "./Avatar.vue";
import Icon from "./Icon.vue";

// What a long press (or a right click) on a sentence offers, one per page (open(row, x, y, conv)): 复制, 收藏,
// 纠正说话人, this sentence alone (POST /api/sentences/{id}/speaker; 撤销 for 10 s), and 上报问题 with a note (POST
// locally or, after preview and consent, as a separate text copy). A phone and the app get a sheet from the bottom, a mouse a small menu at the pointer:
// one modal <dialog> either way, so Escape and a tap outside close it. Every row can be reported; a final row can be
// starred, its conversation going on too; only a final row of a closed conversation (conv) can be fixed: an open
// one's rows are all relabelled when it closes. A draft and the sentence being said are copied or reported only.
// changed: a speaker was fixed or put back, the page reloads what shows it
const emit = defineEmits<{ changed: [] }>();
type Conv = { id: string; participants: string[] };
const route = useRoute();
const dlg = useTemplateRef<HTMLDialogElement>("dlg");
const row = ref<Row | null>(null),
  conv = ref<Conv | null>(null), // the closed conversation the row is in
  mode = ref<"menu" | "fix" | "report">("menu"),
  sheet = ref(true),
  at = ref({ left: "0px", top: "0px" });
let x0 = 0,
  y0 = 0;

function open(r: Row, x: number, y: number, c?: Conv | null) {
  clearSelection();
  row.value = r;
  conv.value = c ?? null;
  mode.value = "menu";
  sheet.value =
    matchMedia("(max-width: 600px)").matches ||
    document.documentElement.classList.contains("in-app");
  [x0, y0] = [x, y];
  dlg.value?.showModal();
  place();
}
// the small menu at the pointer, kept on the screen (measured once it shows, again when the fixer replaces the items)
async function place() {
  if (sheet.value) return;
  await nextTick();
  if (!dlg.value?.open) return;
  const r = dlg.value.getBoundingClientRect();
  at.value = {
    left: Math.max(8, Math.min(x0, innerWidth - r.width - 8)) + "px",
    top: Math.max(8, Math.min(y0, innerHeight - r.height - 8)) + "px",
  };
}
const close = () => dlg.value?.close();
function onClose() {
  clearSelection(true);
  resetReport();
}
const onContextMenu = (e: MouseEvent) => {
  if (!isEditable(e.target)) e.preventDefault();
};
defineExpose({ open });

const head = computed(() => [...(row.value?.text ?? "")].slice(0, 40).join(""));
const more = computed(() => [...(row.value?.text ?? "")].length > 40);

// 复制: 「14:05 说话人 2：……」, inside the tap, in the dialog (outside it everything is inert while it is open)
async function copy() {
  const r = row.value!;
  const text = t("rowMenu.line", {
    at: hhmm(r.start),
    who: speakerLabel(r.speaker),
    text: r.text ?? "",
  });
  try {
    await copyText(text, dlg.value!);
    toast(t("rowMenu.copied"));
  } catch {
    toast(t("rowMenu.copyFailed"));
  }
  close();
}

async function star() {
  const r = row.value!,
    on = !starred.value.has(r.id);
  close();
  try {
    await setStar(r.id, r.source, on);
    toast(t(on ? "rowMenu.starred" : "rowMenu.unstarred"));
  } catch (e) {
    toast((e as Error).message);
  }
}

// 纠正说话人: 我 first, then the names, then 说话人 n; or a new name (the names used elsewhere offered as it is typed)
const name = ref(""),
  names = ref<string[]>([]);
const choices = computed(() => {
  const ps = conv.value?.participants ?? [];
  return [
    "我",
    ...ps.filter((p) => p !== "我" && !anonymous(p)),
    ...ps.filter((p) => /^S\d+$/.test(p)),
  ].filter((p) => p !== row.value?.speaker);
});
async function toFix() {
  mode.value = "fix";
  name.value = "";
  void place();
  names.value = await get<string[]>("/api/names").catch(() => []);
}
async function fix(to: string, person_id?: string, check = false) {
  if (!to) return;
  const r = row.value!,
    c = conv.value!,
    from = r.speaker ?? "",
    music = r.music;
  close();
  try {
    const res = await post<{ voiceprints: number; undo: string }>(
      `/api/sentences/${encodeURIComponent(r.id)}/speaker`,
      { conv: c.id, to, person_id, ...(check && { check }) },
    );
    r.speaker = to; // the live page's row; the conversation page loads again
    emit("changed");
    toast(t(res.voiceprints ? "rowMenu.fixedLearn" : "rowMenu.fixed", { to: speakerLabel(to) }), {
      undo: () => void undo(r, res.undo, from, music),
      ms: 10_000,
    });
  } catch (e) {
    toast((e as Error).message);
  }
}
// Resolve the destination before collecting consent. A failed preview never falls back to local reports.
const note = ref(""), selectedText = ref(""), include = ref(false), consent = ref(false);
const policy = ref<FeedbackPolicy | null>(null);
const sending = ref(false), reportError = ref("");
const box = useTemplateRef<HTMLTextAreaElement>("box");
const preview = computed(() => previewCopy(note.value, selectedText.value, include.value));
let generation = 0;
const account = () => resolveScope()?.account ?? "";
let reportAccount = "";
function sameAccount() {
  if (reportAccount === account()) return true;
  resetReport();
  close();
  toast(t("rowMenu.changedSession"));
  return false;
}
function resetReport() {
  generation++;
  policy.value = null;
  note.value = selectedText.value = reportError.value = "";
  include.value = consent.value = sending.value = false;
}
const unsubscribe = onSessionEnd(() => { resetReport(); close(); });
onBeforeUnmount(() => { unsubscribe(); resetReport(); });
watch([note, include], () => { consent.value = false; }, { flush: "sync" });
watch([preview, reportError], () => { if (mode.value === "report") void place(); });
function toReport() {
  resetReport();
  mode.value = "report";
  reportAccount = account();
  selectedText.value = row.value?.text ?? ""; // a live draft may change while the form is open
  void loadPolicy();
}
async function loadPolicy() {
  if (!sameAccount()) return;
  const request = ++generation;
  policy.value = null;
  reportError.value = "";
  consent.value = include.value = false;
  try {
    const result = checkPolicy(await get<FeedbackPolicy>(feedbackPath));
    if (request !== generation || !sameAccount()) return;
    policy.value = result;
    await place();
    await nextTick();
    if (request === generation) box.value?.focus();
  } catch {
    if (request === generation) reportError.value = t("rowMenu.policyFailed");
  }
}
async function report() {
  const recipient = policy.value, copy = preview.value, r = row.value;
  if (!recipient || !copy || sending.value || !r || !sameAccount()) return;
  const request = generation;
  sending.value = true;
  reportError.value = "";
  try {
    if (recipient.mode === "local") {
      const saved = await post<{ id: number }>(`/api/sentences/${encodeURIComponent(r.id)}/report`, {
        note: copy.note, page: route.path.startsWith("/c/") ? "conversation" : "live", row: r,
      });
      if (!Number.isInteger(saved?.id)) throw new Error();
    } else {
      const payload = approvedCopy(recipient, copy, consent.value);
      if (!payload) return;
      const saved = await post<{ accepted: boolean }>(feedbackPath, payload);
      if (saved?.accepted !== true) throw new Error();
    }
    if (request !== generation) return;
    close();
    toast(t(recipient.mode === "local" ? "rowMenu.reported" : "rowMenu.sentForReview"));
  } catch (e) {
    if (request !== generation) return;
    if (e instanceof ApiError && (e.status === 409 || e.status === 403)) {
      policy.value = null;
      consent.value = false;
      reportError.value = t("rowMenu.reviewAgain");
    } else {
      reportError.value = t("rowMenu.submitFailed");
    }
  } finally {
    if (request === generation) sending.value = false;
  }
}
async function undo(r: Row, id: string, from: string, music?: number) {
  try {
    await post("/api/speakers/undo", { undo: id });
    r.speaker = from;
    r.music = music;
    emit("changed");
    toast(t("rowMenu.fixedBack", { to: speakerLabel(from) }));
  } catch (e) {
    toast((e as Error).message);
  }
}
</script>

<template>
  <dialog
    ref="dlg"
    class="rowmenu"
    :class="[sheet ? 'sheet' : 'pop', { reviewing: mode === 'report' }]"
    :style="sheet ? undefined : at"
    :aria-label="t('rowMenu.title')"
    @click.self="!sending && close()"
    @cancel="sending && $event.preventDefault()"
    @close="onClose"
    @contextmenu="onContextMenu"
  >
    <div v-if="row" class="in">
      <div v-if="mode !== 'report' || policy?.mode === 'local'" class="head">
        <span class="meta">{{ hhmmss(row.start) }} · {{ speakerLabel(row.speaker) }}</span>
        <span class="quote">{{ head }}{{ more ? "…" : "" }}</span>
      </div>
      <template v-if="mode === 'menu'">
        <button class="item" @click="copy"><Icon name="copy" />{{ t("rowMenu.copy") }}</button>
        <template v-if="row.state === 'final'">
          <button class="item" @click="star">
            <Icon name="star" :class="{ on: starred.has(row.id) }" />{{
              starred.has(row.id) ? t("rowMenu.unstar") : t("rowMenu.star")
            }}
          </button>
          <button v-if="conv" class="item" @click="toFix">
            <Icon name="user-pen" />{{ t("rowMenu.fix") }}
          </button>
        </template>
        <button class="item" @click="toReport">
          <Icon name="alert-circle" />{{ t("rowMenu.report") }}
        </button>
      </template>
      <form v-else-if="mode === 'report'" class="report" @submit.prevent="report">
        <strong>{{ t("rowMenu.report") }}</strong>
        <p v-if="!policy && !reportError" role="status">{{ t("common.loading") }}</p>
        <template v-if="policy">
          <p v-if="policy.mode === 'local'" class="muted">{{ t("rowMenu.localReport") }}</p>
          <p v-else class="muted">{{ t("rowMenu.reviewPurpose", { days: policy.retention_days }) }}</p>
          <textarea
            ref="box"
            v-model="note"
            rows="3"
            maxlength="2000"
            :disabled="sending"
            :aria-label="t('rowMenu.reportWhat')"
            :placeholder="t('rowMenu.reportWhat')"
          ></textarea>
          <template v-if="policy.mode === 'text'">
            <label v-if="selectedText.trim() && selectedText.length <= 4000">
              <input v-model="include" type="checkbox" :disabled="sending" />
              {{ t("rowMenu.includeSentence") }}
            </label>
            <div class="preview">
              <strong>{{ t("rowMenu.preview") }}</strong>
              <p>{{ note.trim() || t("rowMenu.reportWhat") }}</p>
              <template v-if="include">
                <strong>{{ t("rowMenu.sentence") }}</strong>
                <p>{{ selectedText }}</p>
              </template>
            </div>
            <label>
              <input v-model="consent" type="checkbox" :disabled="sending || !preview" />
              {{ t("rowMenu.consent") }}
            </label>
          </template>
        </template>
        <p v-if="reportError" class="bad" role="alert">{{ reportError }}</p>
        <div class="acts">
          <button type="button" class="btn-ghost" :disabled="sending" @click="close">{{ t("rowMenu.cancel") }}</button>
          <button v-if="!policy && reportError" type="button" class="btn" @click="loadPolicy">{{ t("common.retry") }}</button>
          <button v-if="policy" class="btn-primary" :disabled="!preview || sending || (policy.mode === 'text' && !consent)">
            {{ t(policy.mode === "local" ? "rowMenu.saveLocal" : "rowMenu.reportSend") }}
          </button>
        </div>
      </form>
      <form v-else class="fix" @submit.prevent="fix(name.trim(), undefined, true)">
        <p class="who">{{ t("rowMenu.fixWho") }}</p>
        <button v-for="p in choices" :key="p" type="button" class="item" @click="fix(p)">
          <Avatar :name="p" />{{ speakerLabel(p) }}
        </button>
        <PersonPicker :exclude="row.speaker" @choose="(p) => fix(p.name, p.id)" />
        <div class="new">
          <input
            v-model="name"
            list="rowmenu-names"
            maxlength="20"
            enterkeyhint="done"
            :placeholder="t('rowMenu.newName')"
          />
          <button class="btn-primary" :disabled="!name.trim()">{{ t("rowMenu.save") }}</button>
          <datalist id="rowmenu-names">
            <option v-for="n in names" :key="n" :value="n" />
          </datalist>
        </div>
      </form>
    </div>
  </dialog>
</template>

<style scoped>
.rowmenu {
  padding: 0;
  border: 0;
  outline: none; /* focused as it opens: it, not its first item */
  background: var(--surface);
  color: var(--fg);
}
/* a phone: from the bottom edge, full width; .in fills it, so a tap on the dialog itself is the backdrop */
.sheet {
  width: 100%;
  max-width: none;
  margin: auto 0 0;
  border-radius: 16px 16px 0 0;
}
.sheet::backdrop {
  background: rgb(0 0 0 / 0.4);
}
.sheet .in {
  padding: var(--space-2) 0 max(var(--space-2), env(safe-area-inset-bottom));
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
/* a mouse: a small menu where the click was */
.pop {
  position: fixed;
  inset: auto;
  margin: 0;
  width: 260px;
  border: 1px solid var(--line);
  border-radius: var(--radius);
  box-shadow: 0 4px 16px rgb(0 0 0 / 0.12);
}
.pop::backdrop {
  background: transparent;
}
.pop .in {
  padding: var(--space-1) 0;
}
.head {
  display: flex;
  flex-direction: column;
  padding: var(--space-2) var(--space-4) var(--space-3);
  border-bottom: 1px solid var(--line);
  margin-bottom: var(--space-1);
}
.meta {
  color: var(--muted);
  font-size: var(--fs-xs);
  font-variant-numeric: tabular-nums;
}
.quote {
  font-size: var(--fs-sm);
  color: var(--fg-2);
}
.pop .head {
  padding: var(--space-2) var(--space-3);
}
.item {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  width: 100%;
  min-height: 48px;
  padding: 0 var(--space-4);
  border: 0;
  border-radius: 0;
  background: none;
  color: var(--fg);
  font-size: var(--fs-md);
  text-align: left;
}
.item:active {
  background: var(--accent-soft);
}
.item > .icon {
  color: var(--fg-2);
}
.item > .icon.on {
  color: var(--warn);
  fill: currentColor;
}
.pop .item {
  min-height: 40px;
  padding: 0 var(--space-3);
  font-size: var(--fs-sm);
}
@media (hover: hover) {
  .item:hover {
    background: var(--accent-soft);
  }
}
.who {
  margin: 0;
  padding: var(--space-1) var(--space-4);
  color: var(--muted);
  font-size: var(--fs-sm);
}
.fix {
  max-height: 60vh;
  overflow-y: auto;
}
.new {
  display: flex;
  gap: var(--space-2);
  padding: var(--space-2) var(--space-4);
}
.new input {
  flex: 1;
  min-width: 0;
  min-height: 44px;
  padding: 0 var(--space-3);
}
.new input:focus {
  outline: none;
  border-color: var(--accent);
}
.new .btn-primary {
  flex: none;
  padding: 0 var(--space-4);
}
.pop .who {
  padding: var(--space-1) var(--space-3);
}
.pop .new {
  padding: var(--space-2) var(--space-3);
}
.pop .new input,
.pop .new .btn-primary {
  min-height: 36px;
}
.report {
  display: flex;
  flex-direction: column;
  gap: var(--space-2);
  padding: var(--space-2) var(--space-4);
}
.pop.reviewing { width: min(390px, 94vw); }
.reviewing { max-height: 90dvh; overflow-y: auto; }
.report p { margin: 0; overflow-wrap: anywhere; font-size: var(--fs-sm); }
.report label { display: flex; align-items: flex-start; gap: var(--space-2); font-size: var(--fs-sm); cursor: pointer; }
.report input[type="checkbox"] { width: 18px; height: 18px; flex: none; margin: 2px 0; }
.report .preview { border-radius: var(--radius-sm); padding: var(--space-2); background: var(--bg); }
.preview strong { font-size: var(--fs-xs); color: var(--muted); }
.preview p { white-space: pre-wrap; max-height: 14dvh; overflow: auto; }
.report textarea {
  width: 100%;
  padding: var(--space-2) var(--space-3);
  font: inherit;
  resize: vertical;
}
.report textarea:focus {
  outline: none;
  border-color: var(--accent);
}
.acts {
  display: flex;
  justify-content: flex-end;
  gap: var(--space-2);
}
.acts button {
  min-height: 44px;
  padding: 0 var(--space-4);
}
.pop .report {
  padding: var(--space-2) var(--space-3);
}
.pop .acts button {
  min-height: 36px;
}
</style>
