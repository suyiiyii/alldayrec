<script setup lang="ts">
import { computed, onUnmounted, ref, watch } from "vue";
import AppHeader from "../components/AppHeader.vue";
import Avatar from "../components/Avatar.vue";
import Icon from "../components/Icon.vue";
import NameCheck from "../components/NameCheck.vue";
import Skeleton from "../components/Skeleton.vue";
import SpeechExcerpt from "../components/SpeechExcerpt.vue";
import { lang, t } from "../i18n";
import {
  call,
  errorTitle,
  get,
  post,
  type NameCheck as Check,
  type Sample,
  type Speaker,
  type SpeakerList,
  type NameEvidence,
  type Voice,
} from "../lib/api";
import { play, player, stopClip } from "../lib/audio";
import { heard } from "../lib/calendar";
import { useMutation } from "../lib/mutation";
import { likeness, speakerLabel } from "../lib/speakers";
import { loadSpeech, type SpeechReview } from "../lib/speech";
import { toast } from "../lib/toast";

const groups = ref<Speaker[]>([]),
  others = ref<Speaker[]>([]), // 其他声音: little speech or one conversation, loaded when the fold opens
  othersN = ref(0),
  othersOpen = ref(false),
  shownOthers = ref(30),
  names = ref<string[]>([]),
  loaded = ref(false),
  filter = ref<"unnamed" | "all">("all"),
  shown = ref(30),
  expanded = ref(new Set<string>()),
  suggestion = ref(""),
  open = ref(""),
  members = ref<Voice[]>([]),
  editing = ref(""),
  newName = ref(""),
  flash = ref(""),
  failed = ref<{ msg: string; title: string } | null>(null); // the list itself did not load
// one per card: a change under way there (a rename of many conversations takes seconds) leaves the other cards usable
const cards = new Map<string, ReturnType<typeof useMutation>>();
const card = (id: string) => cards.get(id) ?? cards.set(id, useMutation()).get(id)!;

const evidence = ref<NameEvidence[]>([]);
const skipped = ref(new Set<string>()); // only while this page is open, across list refreshes
const evidenceOpen = ref(false);
const pending = computed(() => evidence.value.filter((x) => !skipped.value.has(x.id)));
const item = computed(() => (evidenceOpen.value ? pending.value[0] : undefined));
const confirming = ref("");
const reviews = ref(new Map<string, SpeechReview>());
watch(
  () => item.value?.id,
  () => {
    reviews.value.clear();
    confirming.value = "";
  },
);
const affected = computed(() =>
  reviews.value.size === 2 ? [...reviews.value.values()].reduce((sum, r) => sum + r.count, 0) : 0,
);
const deciding = ref(false);
const controller = new AbortController();
onUnmounted(() => controller.abort());
async function decide(reviewed: NameEvidence, action: "dismiss" | "confirm") {
  if (deciding.value) return;
  deciding.value = true;
  try {
    if (action === "confirm") {
      const fresh = await Promise.all(
        reviewed.pair.map(async (row) => {
          const current = await loadSpeech(row, reviewed.name, controller.signal);
          return (
            current?.review && current.review.revision === reviews.value.get(row.conv)?.revision
          );
        }),
      );
      if (controller.signal.aborted) return;
      if (item.value?.id !== reviewed.id || !fresh.every(Boolean)) {
        toast(t("evidence.changed"));
        evidence.value = [];
        await load();
        return;
      }
    }
    const r = await post<{ undo?: string }>("/api/speakers/evidence", { id: reviewed.id, action });
    if (r.undo)
      toast(t("evidence.saved", { name: reviewed.name }), {
        undo: () => void undo(r.undo!),
        ms: 10000,
      });
    evidence.value = evidence.value.filter((x) => x.id !== reviewed.id);
    await load();
  } catch (e) {
    if (controller.signal.aborted) return;
    toast((e as Error).message);
    await load();
  } finally {
    confirming.value = "";
    deciding.value = false;
  }
}
let loadId = 0;
async function load() {
  const id = ++loadId;
  try {
    const [r, n, o] = await Promise.all([
      get<SpeakerList>("/api/speakers"),
      get<string[]>("/api/names"),
      othersOpen.value ? get<SpeakerList>("/api/speakers?others=1") : null,
    ]);
    if (id !== loadId) return;
    [groups.value, othersN.value, names.value] = [r.cards, r.others, n];
    evidence.value = r.evidence ?? [];
    if (o) others.value = o.cards;
    failed.value = null;
  } catch (e) {
    if (id !== loadId) return;
    failed.value = { msg: (e as Error).message, title: errorTitle(e) };
  }
  loaded.value = true;
}
void load();

// people as cards, the one heard last first; 待命名 narrows it to the voices without a name (or with a suggestion)
const list = computed(() =>
  groups.value
    .filter((g) => filter.value === "all" || !g.name || g.suggested.length)
    .sort((a, b) => (b.last ?? "").localeCompare(a.last ?? "")),
);
const unnamed = computed(() => groups.value.filter((g) => !g.name).length);
async function fold() {
  othersOpen.value = !othersOpen.value;
  if (!othersOpen.value || others.value.length) return;
  try {
    others.value = (await get<SpeakerList>("/api/speakers?others=1")).cards;
  } catch (e) {
    othersOpen.value = false;
    toast((e as Error).message);
  }
}
// the cards, then the fold row (with 再显示 of the cards above it), then the folded cards once it is open
const FOLD = { id: "\0fold", fold: true } as const;
const rows = computed(() => [
  ...list.value.slice(0, shown.value),
  FOLD,
  ...(othersOpen.value
    ? [...others.value]
        .sort((a, b) => (b.last ?? "").localeCompare(a.last ?? ""))
        .slice(0, shownOthers.value)
    : []),
]);

const mins = (s: number) =>
  s < 60 ? t("common.sec", { n: Math.round(s) }) : t("common.min", { n: Math.round(s / 60) });
const day = (iso: string) => `${iso.slice(5, 10)} ${iso.slice(11, 16)}`;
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
const nums = computed(
  () =>
    new Map([...groups.value, ...others.value].filter((g) => !g.name).map((g, i) => [g, i + 1])),
);
const num = (g: Speaker) => nums.value.get(g) ?? 0;
const title = (g: Speaker) => (g.name ? speakerLabel(g.name) : t("speakers.voice", { n: num(g) }));
// names a voice was called, each in quotes
const quoted = (names: string[]) =>
  names.map((name) => t("speakers.quoted", { name })).join(lang() === "zh" ? "" : ", ");

// a typed name is checked first (NameCheck: a person it may be already); 是另一个人 puts a free name in the box (sure:
// not checked again)
const ask = ref<{ id: string; to: string; what: string; check: Check } | null>(null);
let sure = false;
let editRevision = 0;
// A reply belongs to one edit of one card. Typing again also invalidates a "different person" choice.
watch(
  [editing, newName],
  () => {
    editRevision++;
    ask.value = null;
    sure = false;
  },
  { flush: "sync" },
);
function edit(id: string) {
  editing.value = id;
  newName.value = "";
  card(id).error.value = "";
}
const typed = (g: Speaker) => name(g, newName.value, title(g), undefined, { check: !sure });
function other(free: string) {
  [newName.value, ask.value, sure] = [free, null, true];
}
function cancel() {
  card(editing.value).error.value = "";
  editing.value = "";
}
function collapse(g: Speaker) {
  expanded.value.delete(g.id);
  if (g.suggested.some((s) => s.id === suggestion.value)) suggestion.value = "";
  if (open.value === g.id) open.value = "";
}
// A closed list (even when reopened on the same person) must discard any old voices.
watch(open, async (id, _, cleanup) => {
  members.value = [];
  if (!id) return;
  const controller = new AbortController();
  cleanup(() => controller.abort());
  try {
    const r = await call<{ members: Voice[] }>(`/api/speakers/${encodeURIComponent(id)}`, {
      signal: controller.signal,
    });
    if (!controller.signal.aborted) members.value = r.members;
  } catch (e) {
    if (controller.signal.aborted) return;
    open.value = "";
    toast((e as Error).message);
  }
});
// 这张卡像是两个人: a card's two halves (the server's two-half test), from naming it (to: the name asked
// for) or from its 拆开; a half's voices (conv|label) are what 只命名这一半 names and 拆开 moves out
interface Half {
  voices: string[];
  count: number;
  speech_s: number;
  samples: Sample[];
}
type Halves = { mixed: boolean; halves: Half[] };
type Sheet = { id: string; halves: Half[]; to?: string; what?: string; suggestion?: string };
const sheet = ref<Sheet | null>(null);
async function halves(g: Speaker) {
  await card(g.id).run(async () => {
    const r = await get<Halves>(`/api/speakers/${encodeURIComponent(g.id)}/halves`);
    if (r.mixed) sheet.value = { id: g.id, halves: r.halves };
    else toast(t("speakers.oneVoice"));
  });
}
async function split(g: Speaker, h: Half) {
  await card(g.id).run(async () => {
    const r = await post<{ moved: number; undo: string }>(
      `/api/speakers/${encodeURIComponent(g.id)}/split`,
      { voices: h.voices },
    );
    if (open.value === g.id) open.value = "";
    if (sheet.value?.id === g.id) sheet.value = null;
    toast(t("speakers.splitDone", { n: r.moved }, r.moved), {
      undo: () => void undo(r.undo),
      ms: 10_000,
    });
    await load();
  });
}
async function name(
  g: Speaker,
  to: string,
  what: string,
  suggestion?: string,
  only: { voices?: string[]; all?: boolean; check?: boolean } = {},
) {
  to = to.trim();
  if (!to) return;
  await card(g.id).run(async () => {
    flash.value = "";
    const revision = editRevision;
    const r = await post<
      Halves | { check: Check } | { renamed: number; learned?: boolean; undo: string | null }
    >("/api/speakers/name", { name: to, group: g.id, suggestion, ...only });
    const current = editing.value === g.id && revision === editRevision;
    if ("check" in r) {
      if (current) ask.value = { id: g.id, to, what, check: r.check };
      return;
    }
    if (current) ask.value = null;
    if ("mixed" in r) {
      if (only.check !== undefined && !current) return;
      sheet.value = { id: g.id, halves: r.halves, to, what, suggestion };
      return;
    }
    if (open.value === g.id) open.value = "";
    if (sheet.value?.id === g.id) sheet.value = null;
    // 撤销 for 10 s: every conversation of it back as it was (the server keeps what it changed)
    // 这是我: 我's voiceprint learnt it too, unless there was too little of it (server learn_me)
    toast(
      to === "我"
        ? t(r.learned ? "speaker.toMe" : "speaker.toMeShort")
        : t("speakers.renamed", { what, to: speakerLabel(to), n: r.renamed }, r.renamed),
      r.undo ? { undo: () => void undo(r.undo!), ms: 10_000 } : {},
    );
    if (current) editing.value = "";
    await load();
  });
}
async function undo(id: string) {
  try {
    await post("/api/speakers/undo", { undo: id });
    toast(t("common.undone"));
    await load();
  } catch (e) {
    toast((e as Error).message);
  }
}
async function addAlias(g: Speaker, alias: string, name: string) {
  await card(g.id).run(async () => {
    flash.value = "";
    await post("/api/aliases", { alias, name });
    flash.value = t("speakers.aliasSaved", { alias, name: speakerLabel(name) });
    await load();
  });
}
async function detach(g: Speaker, v: Voice) {
  await card(g.id).run(async () => {
    flash.value = "";
    await post("/api/speakers/detach", { conv: v.conv, label: v.label, group: g.name ?? g.id });
    flash.value = t("speakers.detached", { day: day(v.start), group: title(g) });
    members.value = members.value.filter((m) => m !== v);
    await load();
  });
}
</script>

<template>
  <AppHeader />
  <main>
    <h1>{{ t("title.people") }}</h1>
    <section v-if="pending.length" class="card evidence">
      <button
        class="btn-ghost disclosure"
        :aria-expanded="evidenceOpen"
        :disabled="deciding"
        @click="evidenceOpen = !evidenceOpen"
      >
        <Icon :name="evidenceOpen ? 'chevron-down' : 'chevron-right'" :size="16" />
        {{ t("evidence.suggestions", { n: pending.length }, pending.length) }}
      </button>
      <div v-if="item" :key="item.id">
        <strong>{{ t("evidence.ask", { name: item.name }) }}</strong>
        <p class="meta">{{ t("evidence.detail") }}</p>
        <SpeechExcerpt
          v-for="row in item.pair"
          :key="row.conv"
          :entry="row"
          :name="item.name"
          @matched="reviews.set(row.conv, $event)"
        />
        <template v-if="affected && confirming === item.id">
          <p class="scope">{{ t("evidence.scope", { name: item.name, n: affected }) }}</p>
          <div class="actions">
            <button class="btn-primary" :disabled="deciding" @click="decide(item, 'confirm')">
              {{ t("evidence.confirm") }}
            </button>
            <button class="btn-ghost" :disabled="deciding" @click="confirming = ''">
              {{ t("speakers.cancel") }}
            </button>
          </div>
        </template>
        <div v-else class="actions">
          <button
            class="btn-primary"
            :disabled="deciding || !affected"
            @click="confirming = item.id"
          >
            {{ t("evidence.yes") }}
          </button>
          <button class="btn-ghost" :disabled="deciding" @click="decide(item, 'dismiss')">
            {{ t("evidence.no") }}
          </button>
          <button class="btn-ghost" :disabled="deciding" @click="skipped.add(item.id)">
            {{ t("evidence.later") }}
          </button>
        </div>
      </div>
    </section>
    <div v-if="groups.length" class="tabs">
      <button class="chip" :class="{ on: filter === 'all' }" @click="filter = 'all'">
        {{ t("speakers.all", { n: groups.length }) }}
      </button>
      <button class="chip" :class="{ on: filter === 'unnamed' }" @click="filter = 'unnamed'">
        {{ t("speakers.unnamed", { n: unnamed }) }}
      </button>
    </div>
    <p v-if="flash" class="flash">{{ flash }}</p>
    <Skeleton v-if="!loaded" />
    <div v-else-if="failed" class="empty" :title="failed.title">
      <Icon name="alert-circle" :size="48" />{{ failed.msg }}
    </div>
    <div v-else-if="!groups.length && !othersN" class="empty">
      <Icon name="users" :size="48" />
      <div>{{ t("speakers.none") }}</div>
      <RouterLink class="btn btn-primary" to="/">{{ t("timeline.getStarted") }}</RouterLink>
    </div>
    <p v-else-if="!list.length && !othersN" class="empty">{{ t("speakers.allNamed") }}</p>

    <template v-for="g in rows" :key="g.id">
      <template v-if="'fold' in g">
        <button v-if="list.length > shown" class="more" @click="shown += 30">
          {{ t("speakers.more") }}
        </button>
        <button v-if="othersN" class="fold" :aria-expanded="othersOpen" @click="fold">
          <Icon :name="othersOpen ? 'chevron-down' : 'chevron-right'" :size="16" />
          <span
            >{{ t("speakers.others", { n: othersN }) }}
            <span class="meta">{{ t("speakers.othersWhy") }}</span></span
          >
        </button>
        <p v-if="othersOpen && !others.length" class="meta">{{ t("speakers.loading") }}</p>
      </template>
      <section v-else class="card speaker" @vue:before-unmount="collapse(g)">
        <div class="head">
          <Avatar :name="g.name ?? 'S' + num(g)" :size="32" />
          <div class="who">
            <RouterLink
              v-if="g.name && g.name !== '我'"
              class="name"
              :to="`/p/${encodeURIComponent(g.name)}`"
            >
              <span class="label" :title="g.name">{{ g.name }}</span>
              <span class="profile-link"
                >{{ t("person.profile") }}<Icon name="chevron-right" :size="14"
              /></span>
            </RouterLink>
            <span v-else class="name" :class="{ anon: !g.name }">{{ title(g) }}</span>
            <div class="meta">
              <template v-if="g.last">{{ t("speakers.last", { at: heard(g.last) }) }} · </template
              >{{ t("speakers.convs", { n: g.count }, g.count) }}
            </div>
          </div>
          <button
            class="btn-ghost disclosure manage"
            :aria-expanded="expanded.has(g.id)"
            @click="expanded.has(g.id) ? collapse(g) : expanded.add(g.id)"
          >
            <span>
              {{ t("speakers.manage") }}
              <span v-if="g.suggested.length" class="similar">{{
                t("speakers.similar", { n: g.suggested.length }, g.suggested.length)
              }}</span>
            </span>
            <Icon :name="expanded.has(g.id) ? 'chevron-down' : 'chevron-right'" :size="16" />
          </button>
        </div>
        <!-- Keep an active editor, confirmation or error visible even when the clips are folded. -->
        <div v-if="expanded.has(g.id) || editing === g.id || card(g.id).busy.value" class="actions">
          <template v-if="editing === g.id">
            <input
              v-model="newName"
              :placeholder="t('speakers.namePlaceholder')"
              list="names"
              @keyup.enter="typed(g)"
            />
            <button :disabled="card(g.id).busy.value" @click="typed(g)">
              {{ t("speakers.save") }}
            </button>
            <button class="btn-ghost" @click="cancel">{{ t("speakers.cancel") }}</button>
          </template>
          <template v-else-if="expanded.has(g.id)">
            <button :class="{ 'btn-ghost': g.name }" @click="edit(g.id)">
              {{ g.name ? t("speakers.rename") : t("speakers.giveName") }}
            </button>
            <button
              v-if="!g.name"
              :disabled="card(g.id).busy.value"
              @click="name(g, '我', title(g))"
            >
              {{ t("speaker.isMe") }}
            </button>
            <button v-else class="btn-ghost" :disabled="card(g.id).busy.value" @click="halves(g)">
              {{ t("speakers.split") }}
            </button>
          </template>
          <button
            v-if="expanded.has(g.id)"
            class="btn-ghost"
            :aria-expanded="open === g.id"
            @click="open = open === g.id ? '' : g.id"
          >
            {{ open === g.id ? t("speakers.collapse") : t("speakers.list", { n: g.count }) }}
          </button>
          <span v-if="card(g.id).busy.value" class="meta">{{ t("speakers.saving") }}</span>
        </div>
        <p
          v-if="card(g.id).error.value"
          class="error"
          role="alert"
          :title="card(g.id).detail.value"
        >
          {{ card(g.id).error.value }}
        </p>
        <NameCheck
          v-if="ask && ask.id === g.id"
          :to="ask.to"
          :check="ask.check"
          :busy="card(g.id).busy.value"
          @name="(n) => name(g, n, ask!.what)"
          @other="other"
        />
        <div v-if="sheet && sheet.id === g.id" class="mixed">
          <strong>{{ t("speakers.mixed") }}</strong>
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
              :disabled="card(g.id).busy.value"
              @click="name(g, sheet.to, sheet.what!, sheet.suggestion, { voices: h.voices })"
            >
              {{ t("speakers.nameHalf") }}
            </button>
            <button v-else-if="g.name" :disabled="card(g.id).busy.value" @click="split(g, h)">
              {{ t("speakers.notHalf", { name: speakerLabel(g.name) }) }}
            </button>
          </div>
          <div class="actions">
            <button
              v-if="sheet.to"
              :disabled="card(g.id).busy.value"
              @click="name(g, sheet.to, sheet.what!, sheet.suggestion, { all: true })"
            >
              {{ t("speakers.nameAll") }}
            </button>
            <button
              v-if="sheet.to && !g.name && !sheet.suggestion"
              :disabled="card(g.id).busy.value"
              @click="split(g, sheet.halves[1])"
            >
              {{ t("speakers.split") }}
            </button>
            <button class="btn-ghost" @click="sheet = null">{{ t("speakers.cancel") }}</button>
          </div>
        </div>
        <div v-if="editing === g.id && names.length" class="chips">
          <button
            v-for="n in names.slice(0, 12)"
            :key="n"
            class="chip"
            :disabled="card(g.id).busy.value"
            @click="name(g, n, title(g))"
          >
            {{ n }}
          </button>
        </div>

        <template v-if="expanded.has(g.id)">
          <div class="samples">
            <span class="meta">{{ mins(g.speech_s) }}</span>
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
          <p v-if="g.co.length" class="meta">
            {{ t("speakers.co", { names: g.co.map(speakerLabel).join(t("common.list")) }) }}
          </p>
          <p v-if="g.called.some((x) => x.name !== g.name)" class="meta called">
            <span>{{ g.name ? t("speakers.alsoCalled") : t("speakers.called") }}</span>
            <span
              v-for="x in g.called.filter((x) => x.name !== g.name)"
              :key="x.name"
              class="alias"
            >
              <span>{{ t("speakers.calledIn", { name: x.name, n: x.n }) }}</span>
              <button
                v-if="!g.name"
                class="chip"
                :disabled="card(g.id).busy.value"
                @click="name(g, x.name, title(g))"
              >
                {{ t("speakers.nameAs", { name: x.name }) }}
              </button>
              <button
                v-else-if="g.name !== '我'"
                class="chip"
                :disabled="card(g.id).busy.value"
                @click="addAlias(g, x.name, g.name)"
              >
                {{ t("speakers.asAlias") }}
              </button>
            </span>
          </p>
          <ul class="points">
            <li v-for="v in g.samples.filter((v) => v.points.length).slice(0, 2)" :key="voiceId(v)">
              {{ v.points[0] }} <span class="meta">— {{ v.title }}</span>
            </li>
          </ul>

          <div v-for="s in g.suggested" :key="s.id" class="suggest">
            <button
              class="btn-ghost disclosure"
              :aria-expanded="suggestion === s.id"
              @click="suggestion = suggestion === s.id ? '' : s.id"
            >
              <Icon :name="suggestion === s.id ? 'chevron-down' : 'chevron-right'" :size="16" />
              <span>{{
                t("speakers.maybe", { like: likeness(s.score), n: s.count }, s.count)
              }}</span>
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
                :disabled="card(g.id).busy.value"
                @click="name(g, g.name!, t('speakers.nConvs', { n: s.count }, s.count), s.id)"
              >
                {{ t("speakers.isThem", { name: speakerLabel(g.name) }) }}
              </button>
            </div>
          </div>

          <table v-if="open === g.id" class="members">
            <tr v-if="!members.length">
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
                        v.with
                          .map((w) => (w === "我" ? speakerLabel(w) : w))
                          .join(t("common.list")) || t("speakers.nobody"),
                    })
                  }}</span
                >
              </td>
              <td>
                <button
                  class="btn-ghost mini"
                  :disabled="card(g.id).busy.value"
                  @click="detach(g, v)"
                >
                  {{ t("speakers.notThem") }}
                </button>
              </td>
            </tr>
          </table>
        </template>
      </section>
    </template>
    <button
      v-if="othersOpen && others.length > shownOthers"
      class="more"
      @click="shownOthers += 30"
    >
      {{ t("speakers.more") }}
    </button>
    <datalist id="names"><option v-for="n in names" :key="n" :value="n" /></datalist>
  </main>
</template>

<style scoped>
.speaker,
.evidence {
  overflow-wrap: anywhere;
  padding-block: var(--space-3);
}
.evidence {
  padding-block: var(--space-1);
}
.evidence > div {
  padding-block: var(--space-2);
}
.evidence p {
  margin: var(--space-2) 0 0;
  font-size: var(--fs-sm);
}
.evidence .actions button {
  min-height: 44px;
  padding: 0 var(--space-2);
}
.scope {
  color: var(--warn);
}

h1 {
  margin: var(--space-4) 0 var(--space-3);
}
.meta {
  color: var(--muted);
  font-size: var(--fs-sm);
}
.tabs {
  display: flex;
  gap: var(--space-2);
  margin-bottom: var(--space-3);
}
.head {
  display: flex;
  gap: var(--space-3);
  align-items: center;
}
.who {
  min-width: 0;
  line-height: 1.4;
}
.name {
  display: inline-flex;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-1) var(--space-3);
  max-width: 100%;
  font-weight: 600;
}
.label {
  overflow: hidden;
  white-space: nowrap;
  text-overflow: ellipsis;
}
.profile-link {
  display: inline-flex;
  align-items: center;
  font-weight: 400;
  font-size: var(--fs-xs);
  padding: 2px 4px 2px 8px;
  background: var(--accent-soft);
  border-radius: var(--radius-pill);
}
.name.anon {
  color: var(--muted);
}
.who .meta {
  font-size: var(--fs-xs);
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
.manage {
  width: auto;
  margin-left: auto;
  flex: none;
  color: var(--fg-2);
  text-align: right;
}
.similar {
  display: block;
  font-size: var(--fs-xs);
  color: var(--accent);
}
.suggest {
  border-top: 1px solid var(--line);
}
.suggest .meta {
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
.flash {
  color: var(--accent);
  font-size: var(--fs-sm);
}
.error {
  color: var(--err);
  font-size: var(--fs-sm);
}
.more {
  width: 100%;
}
.mixed {
  margin-top: 10px;
  padding: 10px;
  border: 1px solid var(--line);
  border-radius: var(--radius-sm);
  font-size: var(--fs-sm);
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
.fold {
  display: flex;
  gap: var(--space-2);
  align-items: center;
  width: 100%;
  min-height: 44px;
  margin: var(--space-2) 0 var(--space-3);
  border: 0;
  border-top: 1px solid var(--line);
  border-radius: 0;
  background: none;
  color: var(--fg-2);
  text-align: left;
}
.fold .meta {
  display: block;
  font-size: var(--fs-xs);
}
input {
  max-width: 100%;
  font-size: var(--fs-sm);
  padding: 4px 8px;
  min-height: 36px;
}
/* inside the app the native bar already says 人物. Scoped CSS marks only the last part (h1), so .in-app stays the
   html's class; :global(.in-app) would make the whole rule `.in-app {display: none}` and hide the page */
.in-app main > h1 {
  display: none;
}
</style>
