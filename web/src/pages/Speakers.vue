<script setup lang="ts">
import { computed, onUnmounted, ref, useTemplateRef, watch } from "vue";
import { useRoute, useRouter } from "vue-router";
import AppHeader from "../components/AppHeader.vue";
import Avatar from "../components/Avatar.vue";
import Icon from "../components/Icon.vue";
import Skeleton from "../components/Skeleton.vue";
import SpeechExcerpt from "../components/SpeechExcerpt.vue";
import UpdatingBar from "../components/UpdatingBar.vue";
import VoiceGroup from "../components/VoiceGroup.vue";
import { t } from "../i18n";
import {
  ApiError,
  call,
  convPath,
  errorTitle,
  get,
  post,
  type NameEvidence,
  type Speaker,
  type SpeakerList,
} from "../lib/api";
import { heard } from "../lib/calendar";
import { useMutation } from "../lib/mutation";
import { personPage } from "../lib/people";
import { clearSpeakersSnapshot, readSpeakersSnapshot, writeSpeakersSnapshot } from "../lib/snapshot";
import { anonymous, speakerLabel } from "../lib/speakers";
import { loadSpeech, type SpeechReview } from "../lib/speech";
import { toast } from "../lib/toast";
import Person from "./Person.vue";
import PersonEditor from "../components/PersonEditor.vue";
import { caption, type Identity } from "../lib/identity";

const router = useRouter();
const route = useRoute();
const viewport = window.matchMedia("(min-width: 900px)");
const wide = ref(viewport.matches);
const resize = () => (wide.value = viewport.matches);
viewport.addEventListener("change", resize);
onUnmounted(() => viewport.removeEventListener("change", resize));

const groups = ref<Speaker[]>([]);
const names = ref<string[]>([]);
const identities = ref<Identity[]>();
const byName = computed(() => new Map(identities.value?.map((p) => [p.name, p])));
const byId = computed(() => new Map(identities.value?.map((p) => [p.id, p])));
function describe(name: string) {
  const p = byName.value.get(name);
  return p ? caption(p) : name;
}
function parentName(name: string) {
  const p = byName.value.get(name);
  return p?.parent_id ? byId.value.get(p.root_id)?.name : "";
}
const othersN = ref(0);
const loaded = ref(false);
const fromSnapshot = ref(false);
const refreshing = ref(false);
const failed = ref<{ msg: string; title: string } | null>(null);
const revision = ref(0);
const initialSnap = readSpeakersSnapshot();
if (initialSnap && (initialSnap.cards.length > 0 || initialSnap.names.length > 0)) {
  groups.value = initialSnap.cards;
  names.value = initialSnap.names;
  othersN.value = initialSnap.others;
  fromSnapshot.value = true;
  refreshing.value = true;
}
// A slow write outlives a folded row. Reopening a group shares its lock, not its draft.
const mutations = new Map<string, ReturnType<typeof useMutation>>();
function mutation(id: string) {
  if (!mutations.has(id)) mutations.set(id, useMutation());
  return mutations.get(id)!;
}
const isContact = (name?: string | null): name is string => name !== "我" && !anonymous(name);
const byRecent = (a: Speaker, b: Speaker) => (b.last ?? "").localeCompare(a.last ?? "");
// A participant without a sample can still have conversations and a profile.
const directory = computed(() => {
  const people = new Map<string, Speaker | undefined>();
  for (const g of [...groups.value].sort(byRecent)) {
    if (isContact(g.name)) people.set(g.name, g);
  }
  for (const name of names.value) {
    if (isContact(name) && !people.has(name)) people.set(name, undefined);
  }
  for (const p of identities.value ?? []) {
    if (!people.has(p.name)) people.set(p.name, undefined);
  }
  return people;
});
const contacts = useTemplateRef<HTMLElement>("contacts");
const saved = window.history.state;
const search = ref<string>(saved?.peopleSearch ?? "");
const results = computed(() => {
  const q = search.value.trim().toLocaleLowerCase();
  return [...directory.value].filter(([name]) => describe(name).toLocaleLowerCase().includes(q));
});
const requested = computed(() => route.query.person ?? route.params.name);
const organizing = computed(() => route.query.voices === "1" || requested.value === "我");
const selected = computed(() => {
  const name = requested.value;
  return !organizing.value && typeof name === "string" && isContact(name) ? name : "";
});
const identity = computed(() => byName.value.get(selected.value));
const active = computed(() => directory.value.get(selected.value));
const tab = computed(() => (typeof route.query.tab === "string" ? route.query.tab : undefined));
const inDetail = computed(() => !!selected.value || organizing.value);
const fromInbox = computed(
  () => !!selected.value && window.history.state?.back === "/speakers?voices=1",
);
const directoryVisible = computed(() => wide.value || !inDetail.value);
let position = saved?.peopleTop ?? 0;
function rememberPosition() {
  if (directoryVisible.value && contacts.value) position = contacts.value.scrollTop;
}
function listState() {
  rememberPosition();
  return { peopleSearch: search.value, peopleTop: position };
}
watch(
  [contacts, directoryVisible],
  ([el, visible]) => {
    if (el && visible) el.scrollTop = position;
  },
  { flush: "post" },
);
watch(search, () => {
  position = 0;
  if (contacts.value) contacts.value.scrollTop = 0;
});

// A narrow screen has one history step from directory to detail. Switching people
// or tabs replaces that detail, so Back always reaches the filtered directory.
function select(name: string) {
  const target = { ...personPage(name), state: listState() };
  if (inDetail.value || wide.value) void router.replace(target);
  else void router.push(target);
}
function setTab(value: string) {
  void router.replace({
    path: "/speakers",
    query: { person: selected.value, tab: value === "overview" ? undefined : value },
    state: listState(),
  });
}
function organize() {
  if (fromInbox.value) return router.back();
  if (!organizing.value)
    void router.push({ path: "/speakers", query: { voices: "1" }, state: listState() });
}
function back() {
  const previous = window.history.state?.back;
  if (
    fromInbox.value ||
    previous === "/speakers" ||
    (wide.value && previous?.startsWith("/speakers?person="))
  )
    router.back();
  else void router.replace({ path: "/speakers", state: listState() });
}
watch([wide, directory, inDetail], () => {
  if (!wide.value || inDetail.value) return;
  const first = directory.value.keys().next().value;
  if (first) select(first);
});
watch([selected, organizing], () => window.scrollTo(0, 0), { flush: "post", immediate: true });

const evidence = ref<NameEvidence[]>([]);
const skipped = ref(new Set<string>()); // only while this page is open, across list refreshes
const evidenceOpen = ref(false);
const pending = computed(() => evidence.value.filter((x) => !skipped.value.has(x.id)));
const item = computed(() => (evidenceOpen.value ? pending.value[0] : undefined));
const confirming = ref("");
const choice = ref("");
const choices = computed(() => (item.value?.candidates ?? []).flatMap((match) => {
  const p = byId.value.get(match.person_id);
  return p ? [{ ...match, caption: caption(p) }] : [];
}));
const target = computed(() => choices.value.find((p) => p.person_id === choice.value));
const proposed = computed(() => item.value?.candidates?.length ? target.value?.caption : item.value?.name);
const reviews = ref(new Map<string, SpeechReview>());
watch(
  () => item.value?.id,
  () => {
    reviews.value.clear();
    choice.value = "";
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
  if (deciding.value || reviewed.id !== item.value?.id) return;
  const selectedId = target.value?.person_id;
  const name = proposed.value;
  if (action === "confirm" && !name) return;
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
      if (item.value?.id !== reviewed.id || selectedId !== target.value?.person_id || !fresh.every(Boolean)) {
        toast(t("evidence.changed"));
        identities.value = undefined;
        evidence.value = [];
        await load();
        return;
      }
    }
    const r = await post<{ undo?: string }>("/api/speakers/evidence", {
      id: reviewed.id, action, ...(action === "confirm" && selectedId ? { person_id: selectedId } : {}),
    });
    if (r.undo && name)
      toast(t("evidence.saved", { name }), {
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
  if (controller.signal.aborted) return;
  const id = ++loadId;
  if (fromSnapshot.value) refreshing.value = true;
  try {
    const [r, n] = await Promise.all([
      get<SpeakerList & { identities?: Identity[] }>("/api/speakers"),
      get<string[]>("/api/names"),
    ]);
    if (id !== loadId || controller.signal.aborted) return;
    [groups.value, othersN.value, names.value] = [r.cards, r.others, n];
    identities.value = r.identities;
    evidence.value = r.evidence ?? [];
    failed.value = null;
    fromSnapshot.value = false;
    refreshing.value = false;
    if (r.cards.length > 0 || n.length > 0) {
      writeSpeakersSnapshot({ cards: r.cards, names: n, others: r.others });
    } else {
      clearSpeakersSnapshot();
    }
  } catch (e) {
    if (id !== loadId || controller.signal.aborted) return;
    if (e instanceof ApiError && e.status === 401) {
      groups.value = [];
      names.value = [];
      othersN.value = 0;
      identities.value = undefined;
      evidence.value = [];
      fromSnapshot.value = false;
    }
    failed.value = { msg: (e as Error).message, title: errorTitle(e) };
    refreshing.value = false;
  }
  loaded.value = true;
}
void load();

async function created(name: string) {
  search.value = "";
  await load();
  if (byName.value.has(name) && !controller.signal.aborted) select(name);
}

async function changed(from: string | null, to?: string | null) {
  await load();
  if (controller.signal.aborted || !selected.value) return;
  if (from === selected.value && to && to !== from) {
    if (isContact(to)) select(to);
    else void router.replace({ path: "/speakers", query: { voices: "1" }, state: listState() });
  } else if (!from || from === selected.value || to === selected.value) {
    revision.value++;
  }
}
async function undo(id: string, from?: string, to?: string | null) {
  try {
    await post("/api/speakers/undo", { undo: id });
    toast(t("common.undone"));
    await changed(from ?? null, to);
  } catch (e) {
    toast((e as Error).message);
  }
}

// Only unresolved voices and the wearer's own voice belong in the organizer.
// Normal named groups are already available in the person's Voice tab.
const expanded = ref("");
const shown = ref(30);
const shownOthers = ref(30);
const othersOpen = ref(false);
const others = ref<Speaker[] | null>(null);
const queue = computed(() =>
  groups.value.filter((g) => !isContact(g.name) || g.suggested.length).sort(byRecent),
);
watch(organizing, () => {
  evidenceOpen.value = false;
  expanded.value = "";
  othersOpen.value = false;
});
function toggle(g: Speaker) {
  if (isContact(g.name)) {
    void router.push({
      path: "/speakers",
      query: { person: g.name, tab: "voice" },
      state: listState(),
    });
    return;
  }
  expanded.value = expanded.value === g.id ? "" : g.id;
  evidenceOpen.value = false;
}
function toggleEvidence() {
  expanded.value = "";
  evidenceOpen.value = !evidenceOpen.value;
}
watch([othersOpen, groups], async ([open], _, cleanup) => {
  if (!open || !othersN.value) {
    others.value = null;
    return;
  }
  const request = new AbortController();
  cleanup(() => request.abort());
  try {
    const r = await call<SpeakerList>("/api/speakers?others=1", { signal: request.signal });
    if (!request.signal.aborted) others.value = r.cards.sort(byRecent);
  } catch (e) {
    if (request.signal.aborted) return;
    othersOpen.value = false;
    toast((e as Error).message);
  }
});
const FOLD = { id: "\0fold", fold: true } as const;
const rows = computed(() => [
  ...queue.value.slice(0, shown.value),
  FOLD,
  ...(others.value?.slice(0, shownOthers.value) ?? []),
]);
const numbers = computed(
  () =>
    new Map(
      [...queue.value, ...(others.value ?? [])].filter((g) => !g.name).map((g, i) => [g.id, i + 1]),
    ),
);
const title = (g: Speaker) =>
  g.name ? speakerLabel(g.name) : t("speakers.voice", { n: numbers.value.get(g.id) });
</script>

<template>
  <AppHeader />
  <main class="people-hub" :class="{ opened: inDetail }">
    <aside class="directory" :hidden="!directoryVisible" :aria-label="t('title.people')">
      <div class="directory-head">
        <h1>
          {{ t("title.people") }}<span v-if="directory.size">{{ directory.size }}</span>
        </h1>
        <button class="btn-ghost organize" :aria-pressed="organizing" @click="organize">
          <Icon name="volume-2" :size="17" />{{ t("peopleHub.organize") }}
        </button>
      </div>
      <PersonEditor v-if="identities" :directory="identities" @saved="created" />
      <label v-if="directory.size" class="search">
        <Icon name="search" :size="18" />
        <input
          v-model="search"
          type="search"
          :placeholder="t('peopleHub.search')"
          :aria-label="t('peopleHub.search')"
          autocomplete="off"
        />
      </label>
      <UpdatingBar :active="refreshing && fromSnapshot" />
      <div v-if="failed && directory.size" class="refresh-err" role="alert" :title="failed.title">
        <span>{{ failed.msg }}</span>
        <button @click="load">{{ t("common.retry") }}</button>
      </div>
      <Skeleton v-if="!loaded && !fromSnapshot" />
      <div v-else-if="failed && !directory.size" class="empty" role="alert" :title="failed.title">
        {{ failed.msg }}
        <button @click="load">{{ t("common.retry") }}</button>
      </div>
      <div v-else-if="!directory.size" class="empty">
        <Icon name="users" :size="36" />
        <template v-if="groups.length || othersN || pending.length">{{
          t("peopleHub.noPeople")
        }}</template>
        <template v-else>
          <span>{{ t("speakers.none") }}</span>
          <RouterLink class="btn btn-primary" to="/">{{ t("timeline.getStarted") }}</RouterLink>
        </template>
      </div>
      <p v-else-if="!results.length" class="empty">{{ t("peopleHub.noResults") }}</p>
      <div v-else ref="contacts" class="contacts" @scroll.passive="rememberPosition">
        <button
          v-for="[name, g] in results"
          :key="name"
          class="contact"
          :aria-current="selected === name ? 'page' : undefined"
          @click="select(name)"
        >
          <Avatar :name="name" :size="38" />
          <span class="summary">
            <span class="line">
              <span class="label" :title="describe(name)">{{ describe(name) }}</span>
              <time v-if="g?.last" :datetime="g.last">{{ heard(g.last) }}</time>
            </span>
            <span v-if="parentName(name)" class="subject">{{ t("identity.linked", { name: parentName(name) }) }}</span>
            <span v-if="g?.samples[0]?.title" class="subject">{{ g.samples[0].title }}</span>
          </span>
          <Icon v-if="!wide" name="chevron-right" :size="16" />
        </button>
      </div>
    </aside>

    <div v-if="inDetail" class="people-detail">
      <button v-if="!wide || organizing || fromInbox" class="btn-ghost back-people" @click="back">
        <Icon name="chevron-left" :size="19" />{{
          t(fromInbox ? "peopleHub.backInbox" : "peopleHub.back")
        }}
      </button>
      <section v-if="selected" class="person-panel">
        <PersonEditor
          v-if="identity && identities"
          :key="identity.id"
          :directory="identities"
          :person="identity"
          @select="select"
          @saved="load"
        />
        <Skeleton v-if="!loaded && !active" />
        <Person
          v-else-if="!identity || active || names.includes(selected)"
          :display-name="identity?.display_name"
          :key="selected"
          :name="selected"
          :similar-count="active?.suggested.length ?? 0"
          :alias-suggestions="active?.called"
          :revision="revision"
          :tab="tab"
          @select="select"
          @tab="setTab"
          @aliases="load"
        >
          <template #voice>
            <Skeleton v-if="!loaded" />
            <div v-else-if="failed" class="empty" :title="failed.title">
              {{ failed.msg }}<button @click="load">{{ t("common.retry") }}</button>
            </div>
            <div v-else-if="active" class="speaker">
              <VoiceGroup
                :key="active.id"
                :g="active"
                :mutation="mutation(active.id)"
                :title="selected"
                :names="names"
                :identities="identities"
                :changed="changed"
                :undo="undo"
              />
            </div>
            <p v-else class="meta">{{ t("peopleHub.noVoice") }}</p>
          </template>
        </Person>
        <div v-else class="empty">
          <h2>{{ describe(selected) }}</h2>
          {{ t("peopleHub.noVoice") }}
        </div>
      </section>
      <section v-else-if="organizing" class="voice-inbox">
        <h2>{{ t("peopleHub.organize") }}</h2>
        <p class="intro">{{ t("peopleHub.organizeHint") }}</p>
        <Skeleton v-if="!loaded" />
        <div v-else-if="failed" class="empty" :title="failed.title">
          {{ failed.msg }}<button @click="load">{{ t("common.retry") }}</button>
        </div>
        <template v-else>
          <section v-if="pending.length" class="card evidence">
            <button
              class="btn-ghost disclosure"
              :aria-expanded="evidenceOpen"
              :disabled="deciding"
              @click="toggleEvidence"
            >
              <Icon :name="evidenceOpen ? 'chevron-down' : 'chevron-right'" :size="16" />
              {{ t("evidence.suggestions", { n: pending.length }, pending.length) }}
            </button>
            <div v-if="item" :key="item.id">
              <strong>{{ item.candidates?.length ? t("evidence.choose") : t("evidence.ask", { name: item.name }) }}</strong>
              <p class="meta">{{ t("evidence.compare", { name: item.name }) }}</p>
              <SpeechExcerpt
                v-for="row in item.pair"
                :key="row.conv"
                :entry="row"
                :name="item.name"
                @matched="reviews.set(row.conv, $event)"
              />
              <fieldset v-if="item.candidates?.length" :disabled="deciding || confirming === item.id">
                <legend>{{ t("evidence.select") }}</legend>
                <div v-for="p in choices" :key="p.person_id" class="candidate">
                  <label>
                    <input v-model="choice" type="radio" name="identity" :value="p.person_id" />
                    <span>
                      <b>{{ p.caption }}</b>
                      <small>
                        {{ p.name_match ? t("evidence.sameName") : t("evidence.differentName") }} ·
                        {{ p.voice_matches == null ? t("evidence.noSample") : t(`evidence.similar${p.voice_matches}`) }}
                      </small>
                    </span>
                  </label>
                  <RouterLink v-if="p.previous" :to="convPath(p.previous)">{{ t("evidence.previous") }}</RouterLink>
                </div>
              </fieldset>
              <template v-if="affected && proposed && confirming === item.id">
                <p class="scope">{{ t("evidence.scope", { name: proposed, n: affected }) }}</p>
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
                  :disabled="deciding || !affected || !proposed"
                  @click="confirming = item.id"
                >
                  {{ item.candidates?.length ? t("evidence.review") : t("evidence.yes") }}
                </button>
                <button class="btn-ghost" :disabled="deciding" @click="decide(item, 'dismiss')">
                  {{ t("evidence.no") }}
                </button>
                <button class="btn-ghost" :disabled="deciding" @click="skipped.add(item.id)">
                  {{ item.candidates?.length ? t("evidence.unknown") : t("evidence.later") }}
                </button>
              </div>
            </div>
          </section>

          <div v-if="!pending.length && !queue.length && !othersN" class="empty">
            {{ t("peopleHub.noTasks") }}
          </div>
          <template v-for="g in rows" :key="g.id">
            <template v-if="'fold' in g">
              <button v-if="queue.length > shown" class="more" @click="shown += 30">
                {{ t("speakers.more") }}
              </button>
              <button
                v-if="othersN"
                class="fold"
                :aria-expanded="othersOpen"
                @click="othersOpen = !othersOpen"
              >
                <Icon :name="othersOpen ? 'chevron-down' : 'chevron-right'" :size="16" />
                <span>
                  {{ t("speakers.others", { n: othersN }) }}
                  <span class="meta">{{ t("speakers.othersWhy") }}</span>
                </span>
              </button>
              <p v-if="othersOpen && !others" class="meta">{{ t("speakers.loading") }}</p>
            </template>
            <section v-else class="card speaker">
              <button
                class="btn-ghost manage"
                :aria-expanded="isContact(g.name) ? undefined : expanded === g.id"
                @click="toggle(g)"
              >
                <Avatar :name="g.name ?? 'S' + numbers.get(g.id)" :size="36" />
                <span class="who">
                  <span class="label">{{ title(g) }}</span>
                  <span class="meta">
                    <template v-if="g.last">{{ heard(g.last) }}</template>
                    <template v-if="!isContact(g.name)">
                      {{ g.last ? " · " : "" }}{{ t("speakers.convs", { n: g.count }, g.count) }}
                    </template>
                  </span>
                </span>
                <span class="action">
                  <span v-if="g.suggested.length">{{
                    t("speakers.similar", { n: g.suggested.length }, g.suggested.length)
                  }}</span>
                  <span v-else>{{ t("speakers.manage") }}</span>
                  <Icon :name="expanded === g.id ? 'chevron-down' : 'chevron-right'" :size="16" />
                </span>
              </button>
              <VoiceGroup
                v-if="expanded === g.id"
                :g="g"
                :mutation="mutation(g.id)"
                :title="title(g)"
                :names="names"
                :identities="identities"
                :changed="changed"
                :undo="undo"
              />
            </section>
          </template>
          <button
            v-if="others && others.length > shownOthers"
            class="more"
            @click="shownOthers += 30"
          >
            {{ t("speakers.more") }}
          </button>
        </template>
      </section>
      <datalist id="names"><option v-for="n in names" :key="n" :value="n" /></datalist>
    </div>
  </main>
</template>

<style scoped>
.people-hub {
  --header-height: 45px;
  --inset: 20px;
  max-width: 1160px;
  padding-block: var(--inset);
  display: grid;
  grid-template-columns: 304px minmax(0, 1fr);
  gap: var(--space-5);
  align-items: start;
}
.in-app .people-hub {
  --header-height: 0px;
}
.directory,
.person-panel {
  min-width: 0;
  background: var(--surface);
  border-radius: 16px;
  box-shadow: var(--shadow);
}
.directory {
  position: sticky;
  top: calc(var(--header-height) + var(--inset));
  max-height: calc(100vh - var(--header-height) - 2 * var(--inset) - var(--tabbar));
  max-height: calc(100dvh - var(--header-height) - 2 * var(--inset) - var(--tabbar));
  display: flex;
  flex-direction: column;
  padding: var(--space-3) var(--space-2) var(--space-2);
}
.directory[hidden] {
  display: none;
}
.directory-head,
.organize,
.search,
.contact,
.line,
.back-people,
.manage,
.action {
  display: flex;
  align-items: center;
}
.directory-head {
  justify-content: space-between;
  gap: var(--space-2);
  margin: 0 var(--space-2) var(--space-2);
}
h1,
h2 {
  margin: 0;
}
h1 {
  font-size: var(--fs-lg);
}
h1 span {
  margin-left: var(--space-2);
  color: var(--muted);
  font-size: var(--fs-sm);
  font-weight: 400;
}
.organize {
  gap: 6px;
  min-height: 42px;
  padding: 0 6px;
}
.organize[aria-pressed="true"] {
  background: var(--accent-soft);
}
.directory > .identity-editor {
  flex: none; /* Only the contact list should shrink as it fills up. */
  max-height: 50dvh; /* The expanded form can scroll within the directory. */
  margin-bottom: var(--space-2);
}
.search {
  flex: none;
  margin: 0 var(--space-2) var(--space-2);
  padding: 0 var(--space-3);
  gap: var(--space-2);
  border-radius: 10px;
  color: var(--muted);
  background: var(--bg);
}
.search:focus-within {
  outline: 2px solid var(--accent);
}
.search input {
  flex: 1;
  padding: 0;
  height: 42px;
  min-width: 0;
  border: 0;
  outline: 0;
  color: var(--fg);
  font-size: var(--fs-sm);
  background: transparent;
}
.refresh-err {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
  margin: 0 var(--space-2) var(--space-2);
  padding: var(--space-2) var(--space-3);
  border-radius: 10px;
  background: var(--err-soft);
  color: var(--err);
  font-size: var(--fs-sm);
}
.refresh-err button {
  flex: none;
}
.contacts {
  overflow-y: auto;
  scrollbar-width: thin;
  overscroll-behavior: contain;
}
.contact {
  gap: var(--space-3);
  width: 100%;
  min-height: 68px;
  padding: var(--space-2) 10px;
  border: 0;
  border-radius: 10px;
  text-align: left;
  color: var(--muted);
}
.contact:focus-visible {
  outline: 2px solid var(--accent);
  outline-offset: -2px;
}
@media (hover: hover) {
  .contact:hover,
  .organize:hover {
    background: var(--bg);
  }
}
.contact[aria-current="page"] {
  background: var(--accent-soft);
}
.summary,
.who {
  flex: 1;
  min-width: 0;
  line-height: 1.45;
}
.line {
  gap: var(--space-2);
  justify-content: space-between;
}
.label,
.subject,
.who .meta {
  display: block;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}
.label {
  font-size: var(--fs-md);
  font-weight: 600;
  color: var(--fg);
}
.contact[aria-current="page"] .label {
  color: var(--accent);
}
time {
  flex: none;
  font-size: var(--fs-xs);
}
.subject,
.who .meta {
  margin-top: 3px;
  font-size: 13px;
}
.people-detail {
  min-width: 0;
}
.person-panel {
  padding: var(--space-5);
}
.back-people {
  min-height: 44px;
  gap: var(--space-1);
  padding: 0;
}
.voice-inbox .intro {
  color: var(--fg-2);
  margin: var(--space-1) 0 var(--space-4);
  font-size: var(--fs-sm);
}
.meta {
  color: var(--muted);
  font-size: var(--fs-sm);
}
.manage {
  gap: var(--space-3);
  width: 100%;
  padding: 0;
  text-align: left;
}
.action {
  max-width: 45%;
  gap: var(--space-1);
  text-align: right;
}
.actions {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-top: 8px;
  align-items: center;
}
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
.evidence fieldset {
  padding: var(--space-2) 0 0;
  border: none;
  margin: var(--space-3) 0;
  min-width: 0;
}
.evidence legend, .candidate a, .candidate small { font-size: var(--fs-sm); }
.candidate { border-top: 1px solid var(--line); padding: var(--space-2) 0; }
.candidate label { display: flex; align-items: center; gap: var(--space-2); cursor: pointer; }
.candidate span { overflow-wrap: anywhere; min-width: 0; }
.candidate input { width: 18px; height: 18px; flex: none; margin: 0; accent-color: var(--accent); }
.candidate small { display: block; color: var(--muted); }
.candidate a { margin-left: calc(18px + var(--space-2)); }
.evidence .actions button {
  min-height: 44px;
  padding: 0 var(--space-2);
}
.scope {
  color: var(--warn);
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
.more {
  width: 100%;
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

@media (max-width: 899px) {
  .people-hub {
    --inset: 10px;
    display: block;
    max-width: 720px;
  }
  .directory {
    position: static;
  }
  .person-panel {
    padding: var(--space-4);
  }
  .people-hub.opened {
    padding-top: 0;
  }
  .search input {
    font-size: var(--fs-md);
  }
  .organize {
    min-height: 44px;
  }
}
@media (max-width: 600px) {
  .people-hub {
    --header-height: 0px;
  }
  .contact {
    min-height: 72px;
  }
}
</style>
