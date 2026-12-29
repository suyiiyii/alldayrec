<script setup lang="ts">
import { localStamp, localYmd } from "../lib/time";
import PersonPicker from "./PersonPicker.vue";
import { onBeforeUnmount, ref, watch } from "vue";
import { lang, t } from "../i18n";
import {
  call,
  get,
  post,
  type NameCheck as Check,
  type Sample,
  type Speaker,
  type Voice,
} from "../lib/api";
import { play, player, stopClip } from "../lib/audio";
import type { Identity } from "../lib/identity";
import type { useMutation } from "../lib/mutation";
import { likeness, speakerLabel } from "../lib/speakers";
import { toast } from "../lib/toast";
import Icon from "./Icon.vue";
import NameCheck from "./NameCheck.vue";

// One mounted editor per visible group. A write can finish after the user moves on:
// refresh the directory but never carry a draft or a confirmation into the next group.
const props = defineProps<{
  g: Speaker;
  title: string;
  names: string[];
  identities?: Identity[];
  mutation: ReturnType<typeof useMutation>;
  changed: (from: string | null, to?: string) => Promise<void>;
  undo: (id: string, from?: string, to?: string | null) => Promise<void>;
}>();
const { run, busy, error, detail } = props.mutation;
const moreActions = ref(false);
const editing = ref(false),
  newName = ref(""),
  suggestion = ref(""),
  open = ref(false),
  members = ref<Voice[] | null>(null);

const mins = (s: number) =>
  s < 60 ? t("common.sec", { n: Math.round(s) }) : t("common.min", { n: Math.round(s / 60) });
const day = (iso: string) => `${localYmd(iso).slice(5)} ${localStamp(iso).slice(11, 16)}`;
const voiceId = (v: Sample) => `${v.conv}|${v.label}`;
function stop(v: Sample) {
  if (player.playing === voiceId(v)) stopClip();
}
function listen(v: Sample) {
  const src = v.clip
    ? `/api/voice-clip/${v.clip}`
    : `/api/audio?${new URLSearchParams({ start: v.clip_start!, end: v.clip_end! })}`;
  play(voiceId(v), src);
}
// names a voice was called, each in quotes
const quoted = (names: string[]) =>
  names.map((name) => t("speakers.quoted", { name })).join(lang() === "zh" ? "" : ", ");

// Two possible speakers: a card's two halves (the server's two-half test), from naming it (to: the name asked
// for) or from its 拆开; a half's voices (conv|label) are what 只命名这一半 names and 拆开 moves out
interface Half {
  voices: string[];
  count: number;
  speech_s: number;
  samples: Sample[];
}
type Halves = { mixed: boolean; halves: Half[] };
type Sheet = { halves: Half[]; to?: string; what?: string; suggestion?: string };
const sheet = ref<Sheet | null>(null);
// a typed name is checked first (NameCheck: a person it may be already); 是另一个人 puts a free name in the box (sure:
// not checked again)
const ask = ref<{ to: string; what: string; check: Check } | null>(null);
let sure = false;
let editRevision = 0;
// A result asking for a decision belongs to the action that opened it, including
// quick picks and similarity suggestions. A later draft or cancellation supersedes it.
function clearDecision() {
  editRevision++;
  sheet.value = ask.value = null;
  sure = false;
}
watch([editing, newName, suggestion, moreActions, () => props.g], clearDecision, { flush: "sync" });
onBeforeUnmount(clearDecision);

function edit() {
  editing.value = true;
  newName.value = error.value = "";
}
const typed = () => name(props.g, newName.value, props.title, undefined, { check: !sure });
function other(free: string) {
  [newName.value, ask.value, sure] = [free, null, true];
}
function toggleActions() {
  moreActions.value = !moreActions.value;
  if (!moreActions.value) cancel();
}
function cancel() {
  error.value = "";
  editing.value = false;
}
// A closed list (even when reopened on the same person) must discard any old voices.
watch(open, async (visible, _, cleanup) => {
  members.value = null;
  if (!visible) return;
  const controller = new AbortController();
  cleanup(() => controller.abort());
  try {
    const r = await call<{ members: Voice[] }>(`/api/speakers/${encodeURIComponent(props.g.id)}`, {
      signal: controller.signal,
    });
    if (!controller.signal.aborted) members.value = r.members;
  } catch (e) {
    if (controller.signal.aborted) return;
    open.value = false;
    toast((e as Error).message);
  }
});
async function halves(g: Speaker) {
  await run(async () => {
    const revision = editRevision;
    const r = await get<Halves>(`/api/speakers/${encodeURIComponent(g.id)}/halves`);
    if (revision !== editRevision) return;
    if (r.mixed) sheet.value = { halves: r.halves };
    else toast(t("speakers.oneVoice"));
  });
}
async function split(g: Speaker, h: Half) {
  await run(async () => {
    const r = await post<{ moved: number; undo: string }>(
      `/api/speakers/${encodeURIComponent(g.id)}/split`,
      { voices: h.voices },
    );
    open.value = false;
    sheet.value = null;
    toast(t("speakers.splitDone", { n: r.moved }, r.moved), {
      undo: () => void props.undo(r.undo),
      ms: 10_000,
    });
    await props.changed(g.name);
  });
}
async function name(
  g: Speaker,
  to: string,
  what: string,
  suggestion?: string,
  only: { hint?: boolean; person_id?: string; voices?: string[]; all?: boolean; check?: boolean } = {},
) {
  to = to.trim();
  if (!to) return;
  await run(async () => {
    const revision = editRevision;
    const r = await post<
      Halves | { check: Check } | { renamed: number; learned?: boolean; undo: string | null }
    >("/api/speakers/name", { name: to, group: g.id, suggestion, ...only });
    const current = editing.value && revision === editRevision;
    if ("check" in r) {
      if (current) ask.value = { to, what, check: r.check };
      return;
    }
    if (current) ask.value = null;
    if ("mixed" in r) {
      if (revision !== editRevision) return;
      sheet.value = { halves: r.halves, to, what, suggestion };
      return;
    }
    open.value = false;
    sheet.value = null;
    // 撤销 for 10 s: every conversation of it back as it was (the server keeps what it changed)
    // 这是我: 我's voiceprint learnt it too, unless there was too little of it (server learn_me)
    toast(
      to === "我"
        ? t(r.learned ? "speaker.toMe" : "speaker.toMeShort")
        : t("speakers.renamed", { what, to: speakerLabel(to), n: r.renamed }, r.renamed),
      r.undo ? { undo: () => void props.undo(r.undo!, to, g.name), ms: 10_000 } : {},
    );
    if (current) editing.value = false;
    await props.changed(g.name, only.voices || suggestion ? undefined : to);
  });
}

async function detach(g: Speaker, v: Voice) {
  await run(async () => {
    await post("/api/speakers/detach", { conv: v.conv, label: v.label, group: g.name ?? g.id });
    toast(t("speakers.detached", { day: day(v.start), group: props.title }));
    if (members.value) members.value = members.value.filter((m) => m !== v);
    await props.changed(g.name);
  });
}
</script>

<template>
  <div class="sample-head">
    <h3>{{ t("peopleHub.listen") }}</h3>
    <span class="meta">{{ t("peopleHub.duration", { time: mins(g.speech_s) }) }}</span>
  </div>
  <div class="samples">
    <button
      v-for="v in g.samples"
      :key="voiceId(v)"
      class="clip"
      :class="{ playing: player.playing === voiceId(v) }"
      :disabled="player.failed.has(voiceId(v))"
      @vue:before-unmount="stop(v)"
      @click="listen(v)"
    >
      <Icon :name="player.playing === voiceId(v) ? 'square' : 'play'" :size="14" />
      <span>{{ v.clip_text || day(v.start) }}</span>
    </button>
  </div>

  <template v-if="!g.name">
    <p v-if="g.co.length" class="meta">
      {{ t("speakers.co", { names: g.co.map(speakerLabel).join(t("common.list")) }) }}
    </p>
    <p v-if="g.called.length" class="meta called">
      <span>{{ t("speakers.called") }}</span>
      <span v-for="x in g.called" :key="x.name" class="alias">
        <span>{{ t("speakers.calledIn", { name: x.name, n: x.n }) }}</span>
        <button class="chip" :disabled="busy" @click="name(g, x.name, title, undefined, { hint: true })">
          {{ t("speakers.nameAs", { name: x.name }) }}
        </button>
      </span>
    </p>
    <ul class="points">
      <li v-for="v in g.samples.filter((v) => v.points.length).slice(0, 2)" :key="voiceId(v)">
        {{ v.points[0] }} <span class="meta">— {{ v.title }}</span>
      </li>
    </ul>
  </template>
  <button class="btn-ghost option sources" :aria-expanded="open" @click="open = !open">
    <span>{{ t("speakers.list") }}</span>
    <span class="meta">{{ t("peopleHub.sources", { n: g.count }, g.count) }}</span>
    <Icon :name="open ? 'chevron-down' : 'chevron-right'" :size="16" />
  </button>
  <table v-if="open" class="members">
    <tr v-if="!members">
      <td class="meta">{{ t("speakers.loading") }}</td>
    </tr>
    <tr v-for="v in members" :key="voiceId(v)">
      <td class="when">
        <RouterLink :to="`/c/${v.conv}`">{{ day(v.start) }}</RouterLink>
      </td>
      <td>
        <button
          class="mini"
          :title="player.playing === voiceId(v) ? t('speakers.stop') : t('speakers.play')"
          @vue:before-unmount="stop(v)"
          @click="listen(v)"
        >
          <Icon :name="player.playing === voiceId(v) ? 'square' : 'play'" :size="14" />
        </button>
        {{ v.title || t("speakers.untitled") }}
        <span class="meta"
          >·
          {{
            t("speakers.member", {
              label: speakerLabel(v.label),
              n: v.n,
              with:
                v.with.map((w) => (w === "我" ? speakerLabel(w) : w)).join(t("common.list")) ||
                t("speakers.nobody"),
            })
          }}</span
        >
      </td>
      <td>
        <button class="btn-ghost mini" :disabled="busy" @click="detach(g, v)">
          {{ t("speakers.notThem") }}
        </button>
      </td>
    </tr>
  </table>

  <div v-if="g.name" class="more-actions">
    <button class="btn-ghost option" :aria-expanded="moreActions" @click="toggleActions">
      {{ t("peopleHub.editGroup") }}
      <Icon :name="moreActions ? 'chevron-down' : 'chevron-right'" :size="16" />
    </button>
  </div>
  <div v-if="!g.name || moreActions" class="actions">
    <template v-if="editing">
      <input
        v-model="newName"
        :aria-label="t('speakers.namePlaceholder')"
        :placeholder="t('speakers.namePlaceholder')"
        list="names"
        @keyup.enter="typed"
      />
      <button :disabled="busy" @click="typed">
        {{ t("speakers.save") }}
      </button>
      <button class="btn-ghost" @click="cancel">{{ t("speakers.cancel") }}</button>
    </template>
    <template v-else>
      <button :class="{ 'btn-ghost': g.name }" :disabled="busy" @click="edit">
        {{ g.name ? t("speakers.rename") : t("speakers.giveName") }}
      </button>
      <button v-if="!g.name" :disabled="busy" @click="name(g, '我', title)">
        {{ t("speaker.isMe") }}
      </button>
      <button v-else class="btn-ghost" :disabled="busy" @click="halves(g)">
        {{ t("speakers.split") }}
      </button>
    </template>
  </div>
  <span v-if="busy" class="meta">{{ t("speakers.saving") }}</span>
  <p v-if="error" class="error" role="alert" :title="detail">
    {{ error }}
  </p>
  <NameCheck
    v-if="ask"
    :to="ask.to"
    :check="ask.check"
    :busy="busy"
    @name="(n) => name(g, n, ask!.what)"
    @other="other"
  />
  <div v-if="sheet" class="mixed">
    <strong>{{ t("speakers.mixed") }}</strong>
    <p v-if="sheet.to" class="target">
      {{ t("peopleHub.confirmName", { name: speakerLabel(sheet.to) }) }}
    </p>
    <p class="meta">{{ t("speakers.mixedWhy") }}</p>
    <div v-for="(h, i) in sheet.halves" :key="i" class="half">
      <div>
        {{
          t(
            i ? "speakers.halfB" : "speakers.halfA",
            { convs: h.count, len: mins(h.speech_s) },
            h.count,
          )
        }}
      </div>
      <div class="samples">
        <button
          v-for="v in h.samples"
          :key="voiceId(v)"
          class="clip"
          :class="{ playing: player.playing === voiceId(v) }"
          :disabled="player.failed.has(voiceId(v))"
          @vue:before-unmount="stop(v)"
          @click="listen(v)"
        >
          <Icon :name="player.playing === voiceId(v) ? 'square' : 'play'" :size="14" />
          <span>{{ v.clip_text || day(v.start) }}</span>
        </button>
      </div>
      <button
        v-if="sheet.to"
        :disabled="busy"
        @click="name(g, sheet.to, sheet.what!, sheet.suggestion, { voices: h.voices })"
      >
        {{ t("speakers.nameHalf") }}
      </button>
      <button v-else-if="g.name" :disabled="busy" @click="split(g, h)">
        {{ t("speakers.notHalf", { name: speakerLabel(g.name) }) }}
      </button>
    </div>
    <div class="actions">
      <button
        v-if="sheet.to"
        :disabled="busy"
        @click="name(g, sheet.to, sheet.what!, sheet.suggestion, { all: true })"
      >
        {{ t("speakers.nameAll") }}
      </button>
      <button
        v-if="sheet.to && !g.name && !sheet.suggestion"
        :disabled="busy"
        @click="split(g, sheet.halves[1])"
      >
        {{ t("speakers.split") }}
      </button>
      <button class="btn-ghost" @click="clearDecision">{{ t("speakers.cancel") }}</button>
    </div>
  </div>
  <PersonPicker
    v-if="editing && identities"
    :directory="identities"
    :exclude="g.name"
    :disabled="busy"
    @choose="(p) => name(g, p.name, title, undefined, { person_id: p.id })"
  />
  <div v-if="editing && names.length" class="chips">
    <button
      v-for="n in names.filter((n) => n !== g.name).slice(0, 12)"
      :key="n"
      class="chip"
      :disabled="busy"
      @click="name(g, n, title)"
    >
      {{ n }}
    </button>
  </div>

  <h3 v-if="g.suggested.length" class="compare">{{ t("peopleHub.compare") }}</h3>
  <div v-for="s in g.suggested" :key="s.id" class="suggest">
    <button
      class="btn-ghost disclosure"
      :aria-expanded="suggestion === s.id"
      @click="suggestion = suggestion === s.id ? '' : s.id"
    >
      <Icon :name="suggestion === s.id ? 'chevron-down' : 'chevron-right'" :size="16" />
      <span>{{ t("speakers.maybe", { like: likeness(s.score), n: s.count }, s.count) }}</span>
      <span v-if="s.last" class="meta">{{ day(s.last) }}</span>
    </button>
    <div v-if="suggestion === s.id" class="samples">
      <span v-if="s.called.length" class="meta"
        >{{ t("speakers.called") }}{{ quoted(s.called.map((x) => x.name)) }}</span
      >
      <button
        v-for="v in s.samples"
        :key="voiceId(v)"
        class="clip"
        @vue:before-unmount="stop(v)"
        @click="listen(v)"
      >
        <Icon :name="player.playing === voiceId(v) ? 'square' : 'play'" :size="14" />
        <span>{{ v.clip_text || day(v.start) }}</span>
      </button>
      <button
        :disabled="busy"
        @click="name(g, g.name!, t('speakers.nConvs', { n: s.count }, s.count), s.id)"
      >
        {{ t("speakers.isThem", { name: speakerLabel(g.name) }) }}
      </button>
    </div>
  </div>
</template>

<style scoped>
h3 {
  margin: 0;
}
.sample-head,
.option {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
.option {
  width: 100%;
  min-height: 46px;
  padding: 0;
  border: 0;
  border-top: 1px solid var(--line);
  border-radius: 0;
  text-align: left;
}
.sources {
  margin-top: var(--space-4);
}
.option .meta {
  text-align: right;
  font-size: var(--fs-xs);
}
.option > :last-child {
  margin-left: auto;
}
.compare {
  margin: var(--space-3) 0 var(--space-2);
}
.meta {
  color: var(--muted);
  font-size: var(--fs-sm);
}
.called,
.alias,
.samples,
.chips,
.actions {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-top: 8px;
  align-items: center;
}
.alias {
  margin: 0;
  max-width: 100%;
}
.alias .chip,
.chips .chip {
  white-space: normal;
  max-width: 100%;
}
.clip {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  max-width: 100%;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.clip span {
  overflow: hidden;
  text-overflow: ellipsis;
}
.clip.playing {
  border-color: var(--accent);
  color: var(--accent);
}
.points {
  margin: 6px 0 0;
  padding-left: 18px;
  font-size: var(--fs-sm);
}
.disclosure {
  display: flex;
  align-items: center;
  gap: var(--space-1);
  text-align: left;
  padding: 0;
  min-height: 44px;
  width: 100%;
}
.suggest {
  border-top: 1px solid var(--line);
}
.suggest .meta {
  flex: none;
  margin-left: auto;
  font-size: var(--fs-xs);
}
.suggest .samples {
  margin: 0 0 var(--space-2);
}
.actions .btn-ghost {
  color: var(--muted);
}
.members {
  width: 100%;
  margin-top: 10px;
  font-size: var(--fs-sm);
  border-collapse: collapse;
}
.members td {
  padding: 4px 4px;
  border-top: 1px solid var(--line);
  vertical-align: top;
}
.members .when {
  white-space: nowrap;
}
.mini {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  vertical-align: middle;
  min-height: 32px;
  min-width: 32px;
  padding: 0 6px;
}
.error {
  color: var(--err);
  font-size: var(--fs-sm);
}
.mixed {
  margin-top: 10px;
  padding: 10px;
  border: 1px solid var(--line);
  border-radius: var(--radius-sm);
  font-size: var(--fs-sm);
}
.target {
  color: var(--accent);
  font-weight: 600;
  margin: var(--space-1) 0;
}
.mixed > .meta {
  margin: 2px 0 0;
}
.half {
  margin-top: 10px;
  padding-top: 10px;
  border-top: 1px solid var(--line);
}
.half > button {
  margin-top: 8px;
}
input {
  max-width: 100%;
  font-size: var(--fs-sm);
  padding: 4px 8px;
  min-height: 36px;
}

.actions input {
  width: 8em;
  flex: 1 1 8em;
  min-width: 0;
  font-size: var(--fs-md);
}
.actions button,
.clip {
  min-height: 40px;
}
.members td:last-child {
  min-width: 4em;
}
.members td:nth-child(2) {
  overflow-wrap: anywhere;
}
</style>
