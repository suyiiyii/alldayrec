<script setup lang="ts">
import { localYmd } from "../lib/time";
import { computed, ref, watch } from "vue";
import Avatar from "../components/Avatar.vue";
import Icon from "../components/Icon.vue";
import SpeechExcerpt from "../components/SpeechExcerpt.vue";
import TodoMarks from "../components/TodoMarks.vue";
import { t } from "../i18n";
import {
  ApiError,
  call,
  convPath,
  hhmm,
  hhmmss,
  post,
  type Person,
  type Profile,
  type ProfileLine,
} from "../lib/api";
import { heard } from "../lib/calendar";
import { useMutation } from "../lib/mutation";
import { labelText, speakerLabel, speakerList } from "../lib/speakers";
import { toast } from "../lib/toast";
import { markConflict, open } from "../lib/todos";

const props = defineProps<{
  name: string;
  displayName?: string;
  similarCount?: number;
  aliasSuggestions?: { name: string; n: number }[];
  revision?: number;
  tab?: string;
}>();
const tabs = ["overview", "conversations", "todos", "voice"] as const;
type Tab = (typeof tabs)[number];
const emit = defineEmits<{ select: [name: string]; aliases: []; tab: [tab: Tab] }>();
const tab = ref<Tab>("overview");
watch(
  [() => props.name, () => props.tab],
  () => {
    tab.value = tabs.find((key) => key === props.tab) ?? "overview";
  },
  { immediate: true },
);
function selectTab(key: Tab) {
  tab.value = key;
  emit("tab", key);
}
function moveTab(e: KeyboardEvent) {
  const index = tabs.indexOf(tab.value);
  const next = {
    ArrowRight: tabs[(index + 1) % tabs.length],
    ArrowLeft: tabs[(index + tabs.length - 1) % tabs.length],
    Home: tabs[0],
    End: tabs[tabs.length - 1],
  }[e.key];
  if (!next) return;
  e.preventDefault();
  selectTab(next);
  document.getElementById("person-tab-" + next)?.focus();
}

const p = ref<Person>();
const failure = ref("");
const retry = ref(0);
const beforeDay = ref("");
const recent = ref<Person["speech"]>();
const search = ref("");
const date = ref("");
const shown = ref(20);
const groups = ["mine", "theirs"] as const;
const expanded = ref({ mine: false, theirs: false });
const newAlias = ref("");
const generation = ref(useMutation());
const aliasEdit = ref(useMutation());
const path = computed(() => "/api/person/" + encodeURIComponent(props.name));
const day = (iso: string) => localYmd(iso);
const stamp = (iso: string, seconds = false) =>
  day(iso) + " " + (seconds ? hhmmss(iso) : hhmm(iso));
const link = (id: string, at?: string | null) =>
  convPath(id) + (at ? "#" + encodeURIComponent(at) : "");

watch(
  [path, () => props.revision, retry, markConflict],
  async ([url], [previous], cleanup) => {
    const controller = new AbortController();
    cleanup(() => controller.abort());
    if (url !== previous) {
      beforeDay.value = date.value = search.value = newAlias.value = "";
      shown.value = 20;
      expanded.value = { mine: false, theirs: false };
    }
    failure.value = "";
    // Keep in-flight edits and their errors with the version of the person they started on.
    generation.value = useMutation();
    aliasEdit.value = useMutation();
    p.value = undefined;
    try {
      const person = await call<Person>(url, { signal: controller.signal });
      if (!controller.signal.aborted) p.value = person;
    } catch (e) {
      if (controller.signal.aborted) return;
      failure.value =
        e instanceof ApiError && e.status === 404
          ? t("person.missing", { name: speakerLabel(props.name) })
          : (e as Error).message;
    }
  },
  { immediate: true },
);

watch([beforeDay, p], async ([through, person], _, cleanup) => {
  recent.value = person?.speech;
  if (!person || !through) return;
  recent.value = undefined;
  const controller = new AbortController();
  cleanup(() => controller.abort());
  try {
    const rows = await call<Person["speech"]>(
      path.value + "/speech?" + new URLSearchParams({ through }),
      {
        signal: controller.signal,
      },
    );
    if (!controller.signal.aborted) recent.value = rows;
  } catch (e) {
    if (controller.signal.aborted) return;
    toast((e as Error).message);
    beforeDay.value = "";
  }
});

const todos = computed(() => ({
  mine: open(p.value?.mine ?? []),
  theirs: open(p.value?.theirs ?? []),
}));
const todoCount = computed(() => todos.value.mine.length + todos.value.theirs.length);
const counts = computed(() => ({
  overview: 0,
  conversations: 0,
  todos: todoCount.value,
  voice: props.similarCount,
}));
const sections = ["facts", "recent", "mentions", "open"] as const;
// Profiles based on the speaker's own sentences also cite the introduction.
const profile = computed<(Profile & { who_src?: ProfileLine["src"] }) | null | undefined>(
  () => p.value?.profile,
);
const introduction = computed(() => {
  const pf = profile.value;
  if (!pf) return "";
  const line = pf.who || pf.facts[0]?.text || pf.recent[0]?.text;
  if (line) return line;
  // Keep hearsay and outstanding promises distinct from what this person said.
  const key = pf.mentions.length ? "mentions" : "open";
  return pf[key].length
    ? t(`person.section.${key}`, { name: speakerLabel(props.name) }) + " · " + pf[key][0].text
    : t("person.emptyProfile");
});

// Only an explicit click starts generation.
function makeProfile() {
  const person = p.value;
  if (!person) return;
  return generation.value.run(async () => {
    person.profile = await post<Profile>(path.value + "/profile");
    person.profile_newer = 0;
  });
}

const suggestions = computed(() =>
  (props.aliasSuggestions ?? []).filter(
    (item) => item.name !== props.name && !p.value?.aliases.includes(item.name),
  ),
);
function setAlias(alias: string, remove = false) {
  const person = p.value;
  if (!person || !alias) return;
  return aliasEdit.value.run(async () => {
    const all = await post<Record<string, string>>("/api/aliases", {
      alias,
      name: remove ? "" : person.name,
    });
    if (p.value !== person) return;
    person.aliases = Object.keys(all).filter((a) => all[a] === person.name);
    if (!remove && alias === newAlias.value.trim()) newAlias.value = "";
    emit("aliases");
  });
}

watch([date, search], () => {
  shown.value = 20;
});
const query = computed(() =>
  tab.value === "conversations" ? search.value.trim().toLocaleLowerCase() : "",
);
const conversations = computed(() => {
  const items = p.value?.conversations ?? [];
  if (tab.value === "overview") return items.slice(0, 3);
  if (!date.value && !query.value) return items;
  return items.filter((c) => {
    if (date.value && !c.start.startsWith(date.value)) return false;
    return (
      !query.value ||
      [c.title, c.summary, ...c.points].some(
        (text) => text && labelText(text, c.participants).toLocaleLowerCase().includes(query.value),
      )
    );
  });
});
</script>

<template>
  <section class="person-detail" :aria-label="speakerLabel(name)">
    <div class="identity">
      <Avatar :name="name" :size="52" />
      <div>
        <h2>{{ displayName ?? speakerLabel(name) }}</h2>
        <div v-if="p" class="muted" :title="t('person.first', { at: stamp(p.first) })">
          {{ t("person.meta", { at: heard(p.last), n: p.count }, p.count) }}
        </div>
      </div>
    </div>

    <div role="tablist" class="tabs" :aria-label="speakerLabel(name)" @keydown="moveTab">
      <button
        v-for="key in tabs"
        :id="'person-tab-' + key"
        :key="key"
        role="tab"
        aria-controls="person-panel"
        :aria-selected="tab === key"
        :tabindex="tab === key ? 0 : -1"
        @click="selectTab(key)"
      >
        {{ t(`person.${key}`) }}
        <span
          v-if="counts[key]"
          class="count"
          :title="
            key === 'voice'
              ? t('person.similar', { n: similarCount }, similarCount ?? 0)
              : undefined
          "
          >{{ counts[key] }}</span
        >
      </button>
    </div>
    <div id="person-panel" role="tabpanel" :aria-labelledby="'person-tab-' + tab" tabindex="0">
      <template v-if="tab === 'voice'">
        <details v-if="p" class="aliases">
          <summary>
            {{ t("person.aliases") }}
            <span v-if="p.aliases.length" class="count">{{ p.aliases.length }}</span>
            <span v-if="suggestions.length" class="muted">{{
              t("person.suggested", { n: suggestions.length }, suggestions.length)
            }}</span>
            <Icon name="chevron-down" :size="16" />
          </summary>
          <p class="muted">{{ t("person.aliasHint") }}</p>
          <div class="alias-list" v-if="p.aliases.length">
            <span v-for="alias in p.aliases" :key="alias">
              {{ alias }}
              <button
                class="btn-ghost x"
                :disabled="aliasEdit.busy"
                :aria-label="t('person.removeAlias', { alias })"
                @click="setAlias(alias, true)"
              >
                <Icon name="x" :size="15" />
              </button>
            </span>
          </div>
          <form @submit.prevent="setAlias(newAlias.trim())">
            <input
              v-model="newAlias"
              :disabled="aliasEdit.busy"
              :placeholder="t('person.addAlias')"
              :aria-label="t('person.addAlias')"
            />
            <button class="add-alias" type="submit" :disabled="aliasEdit.busy || !newAlias.trim()">
              {{ t("person.add") }}
            </button>
          </form>
          <span v-if="aliasEdit.error" class="bad" role="alert" :title="aliasEdit.detail">{{
            aliasEdit.error
          }}</span>
          <div v-if="suggestions.length" class="alias-suggestions">
            <span class="muted">{{ t("speakers.alsoCalled") }}</span>
            <div v-for="item in suggestions" :key="item.name" class="row">
              <span>{{ t("speakers.calledIn", item) }}</span>
              <button class="btn-ghost" :disabled="aliasEdit.busy" @click="setAlias(item.name)">
                {{ t("speakers.asAlias") }}
              </button>
            </div>
          </div>
        </details>
        <slot name="voice">
          <p class="muted">{{ t("person.noVoice") }}</p>
        </slot>
      </template>
      <div v-else-if="failure" class="empty" role="alert">
        {{ failure }}
        <button @click="retry++">{{ t("common.retry") }}</button>
      </div>
      <p v-else-if="!p" class="muted" role="status">{{ t("common.loading") }}</p>
      <template v-else>
        <template v-if="tab === 'overview'">
          <section class="profile">
            <template v-if="profile">
              <div class="row">
                <h3><Icon name="sparkles" :size="17" /> {{ t("person.profile") }}</h3>
                <span v-if="p.profile_newer" class="muted">{{
                  t("person.newer", { n: p.profile_newer }, p.profile_newer)
                }}</span>
                <button class="btn-ghost" :disabled="generation.busy" @click="makeProfile">
                  {{ generation.busy ? t("person.making") : t("person.update") }}
                </button>
              </div>
              <p>{{ introduction }}</p>
              <details>
                <summary>{{ t("person.details") }} <Icon name="chevron-down" :size="16" /></summary>
                <div v-if="profile.who_src?.length" class="muted">
                  {{ t("person.sources") }}
                  <RouterLink
                    v-for="s in profile.who_src"
                    :key="s.id"
                    class="src"
                    :title="s.title ?? ''"
                    :to="link(s.conv, s.at)"
                    >{{ stamp(s.at || s.start, !!s.at) }}</RouterLink
                  >
                </div>
                <template v-for="key in sections" :key="key">
                  <template v-if="profile[key].length">
                    <h4>{{ t(`person.section.${key}`, { name: speakerLabel(name) }) }}</h4>
                    <ul>
                      <li v-for="(item, i) in profile[key]" :key="i">
                        {{ item.text }}
                        <RouterLink
                          v-for="s in item.src"
                          :key="s.id"
                          class="src"
                          :title="s.title ?? ''"
                          :to="link(s.conv, s.at)"
                          >{{ stamp(s.at || s.start, !!s.at) }}</RouterLink
                        >
                      </li>
                    </ul>
                  </template>
                </template>
                <div
                  class="muted foot"
                  :title="profile.model ? t('person.madeBy', { model: profile.model }) : ''"
                >
                  {{
                    t("person.profileFoot", {
                      convs: t(
                        "person.nConvs",
                        { n: profile.inputs.conversations },
                        profile.inputs.conversations,
                      ),
                      mentions: t(
                        "person.nMentions",
                        { n: profile.inputs.mentions },
                        profile.inputs.mentions,
                      ),
                      at: stamp(profile.at),
                    })
                  }}
                </div>
              </details>
            </template>
            <div v-else class="invitation">
              <p class="muted">{{ t("person.profileHint") }}</p>
              <button :disabled="generation.busy" @click="makeProfile">
                <Icon name="sparkles" :size="16" />
                {{ generation.busy ? t("person.making") : t("person.make") }}
              </button>
            </div>
            <span v-if="generation.error" class="bad" role="alert" :title="generation.detail">{{
              generation.error
            }}</span>
          </section>

          <section v-if="p.speech?.length" class="recent">
            <div class="row">
              <h3 :title="t('evidence.direct')">{{ t("evidence.recent") }}</h3>
              <label class="muted"
                >{{ t("evidence.until") }} <input v-model="beforeDay" type="date"
              /></label>
              <button v-if="beforeDay" class="btn-ghost" @click="beforeDay = ''">
                {{ t("evidence.reset") }}
              </button>
            </div>
            <SpeechExcerpt
              v-for="row in recent"
              :key="row.conv + row.at"
              :entry="row"
              :name="p.name"
            />
            <p v-if="!recent" class="muted" role="status">{{ t("speakers.loading") }}</p>
            <p v-else-if="!recent.length" class="muted">{{ t("evidence.none") }}</p>
          </section>
        </template>

        <section
          v-if="tab === 'conversations' || (tab === 'overview' && !p.speech?.length)"
          class="conversations"
        >
          <div v-if="tab === 'overview'" class="row">
            <h3>{{ t("person.recentConversations") }}</h3>
            <button class="btn-ghost" @click="selectTab('conversations')">
              {{ t("person.allConversations") }} <Icon name="chevron-right" :size="15" />
            </button>
          </div>
          <template v-else>
            <div class="filters">
              <label class="search">
                <Icon name="search" :size="17" />
                <input
                  v-model="search"
                  type="search"
                  :placeholder="t('person.searchPlaceholder')"
                  :aria-label="t('person.search')"
                />
              </label>
              <label class="muted"
                >{{ t("person.date") }}
                <input v-model="date" type="date" :min="day(p.first)" :max="day(p.last)"
              /></label>
            </div>
            <div v-if="query || date" class="row">
              <span class="muted" role="status">
                {{
                  conversations.length
                    ? t("person.nConvs", { n: conversations.length }, conversations.length)
                    : t("person.noMatches")
                }}
              </span>
              <button class="btn-ghost" @click="search = date = ''">{{ t("person.reset") }}</button>
            </div>
          </template>
          <article v-for="c in conversations.slice(0, shown)" :key="c.id" class="conv">
            <RouterLink class="title" :to="link(c.id)">
              {{ c.title ? labelText(c.title, c.participants) : t("person.untitled") }}
              <Icon name="chevron-right" :size="17" />
            </RouterLink>
            <div class="muted">
              <time :datetime="c.start">{{ stamp(c.start) }}</time>
              <template v-if="c.participants.length"> · {{ speakerList(c.participants) }}</template>
            </div>
            <ul v-if="c.points.length" class="points">
              <li v-for="(point, index) in c.points" :key="index">
                {{ labelText(point, c.participants) }}
              </li>
            </ul>
            <p
              v-if="
                c.summary &&
                (!c.points.length ||
                  (query &&
                    labelText(c.summary, c.participants).toLocaleLowerCase().includes(query)))
              "
              class="summary"
            >
              {{ labelText(c.summary, c.participants) }}
            </p>
          </article>
          <button v-if="conversations.length > shown" class="more" @click="shown += 20">
            {{ t("person.more") }}
          </button>
        </section>
        <section v-if="tab === 'overview' && (p.with.length || p.tags.length)" class="related">
          <div v-if="p.with.length">
            <span class="muted">{{ t("person.with") }}</span>
            <template v-for="w in p.with" :key="w">
              <button v-if="w !== '我'" class="btn-ghost" @click="emit('select', w)">
                {{ speakerLabel(w) }}
              </button>
              <span v-else>{{ speakerLabel(w) }}</span>
            </template>
          </div>
          <div v-if="p.tags.length">
            <span class="muted">{{ t("person.tags") }}</span>
            <RouterLink v-for="tag in p.tags" :key="tag" :to="{ path: '/', query: { tag } }"
              >#{{ tag }}</RouterLink
            >
          </div>
        </section>

        <template v-if="tab === 'todos'">
          <p v-if="!todoCount" class="empty">{{ t("person.noTodos") }}</p>
          <template v-for="group in groups" :key="group">
            <section v-if="todos[group].length" :id="group" class="todos">
              <h3>
                {{
                  t(group === "mine" ? "person.mineTitle" : "person.theirsTitle", {
                    name: speakerLabel(name),
                  })
                }}
                <span class="count">{{ todos[group].length }}</span>
              </h3>
              <ul>
                <li v-for="(x, i) in expanded[group] ? todos[group] : todos[group].slice(0, 8)" :key="x.id ?? i" class="todo">
                  <TodoMarks v-if="x.id" :id="x.id" :mark="x.mark" />
                  <div class="body">
                    <div>
                      <span v-if="group === 'theirs' && x.to" class="recipient">{{
                        x.to === "我"
                          ? t("person.promisedMe")
                          : t("person.promisedTo", { to: speakerLabel(x.to) })
                      }}</span>
                      <small v-if="x.revised" class="muted">{{ t("common.revised") }} · </small>
                      {{ x.text }}
                      <span v-if="x.due" class="muted due" :title="t('person.due')"
                        ><Icon name="clock" :size="14" /> {{ x.due }}</span
                      >
                    </div>
                    <RouterLink class="from" :to="link(x.conversation, x.at)">
                      <Icon name="message-circle" :size="14" />
                      {{ x.title || t("title.conversation") }}
                      <time v-if="x.at" class="muted" :datetime="x.at">{{ stamp(x.at) }}</time>
                    </RouterLink>
                  </div>
                </li>
              </ul>
              <button
                v-if="todos[group].length > 8 && !expanded[group]"
                class="btn-ghost"
                @click="expanded[group] = true"
              >
                {{ t("person.allTodos", { n: todos[group].length }) }}
              </button>
            </section>
          </template>
        </template>
      </template>
    </div>
  </section>
</template>

<style scoped>
.person-detail {
  container-type: inline-size;
  overflow-wrap: anywhere;
}
.identity,
.row,
.tabs,
.invitation,
.filters,
.aliases form,
.alias-list,
.related > div,
.title {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
.identity {
  gap: 14px;
  margin-bottom: var(--space-3);
}
h2,
h3,
p {
  margin: 0;
}
h2 {
  font-size: var(--fs-xl);
  margin-bottom: 2px;
}
.muted,
.bad,
.filters,
.summary,
ul,
.related {
  font-size: var(--fs-sm);
}
.tabs {
  border-bottom: 1px solid var(--line);
  gap: clamp(12px, 5cqi, 34px);
}
.tabs button {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 5px;
  min-height: 46px;
  margin-bottom: -1px;
  padding: 0 4px;
  border: 0;
  border-bottom: 2px solid transparent;
  border-radius: 0;
  background: none;
  color: var(--fg-2);
  font-weight: 500;
  font-size: var(--fs-md);
  white-space: nowrap;
}
.tabs [aria-selected="true"] {
  border-color: var(--accent);
  color: var(--accent);
  font-weight: 650;
}
.count {
  display: inline-block;
  padding: 0 5px;
  min-width: 19px;
  text-align: center;
  background: var(--accent-soft);
  border-radius: var(--radius-pill);
  font-size: var(--fs-xs);
  font-weight: 600;
  color: var(--accent);
  font-variant-numeric: tabular-nums;
}
[role="tabpanel"] {
  padding-top: 20px;
}
.row,
.invitation,
.filters,
.alias-list,
.related > div {
  flex-wrap: wrap;
}
.row > :first-child {
  margin-right: auto;
}
.btn-ghost {
  padding: 0;
}
.row h3 .icon,
.search .icon,
summary .icon {
  vertical-align: -3px;
  color: var(--accent);
}
.profile {
  margin-bottom: var(--space-4);
}
.invitation {
  gap: var(--space-2) var(--space-3);
}
.invitation p {
  flex: 1 1 14em;
}
.invitation button {
  border: 0;
  background: var(--accent-soft);
  font-weight: 600;
}
.invitation .icon {
  vertical-align: -3px;
  margin-right: 2px;
}
.profile p {
  color: var(--fg-2);
}
summary {
  display: inline-flex;
  gap: 3px;
  align-items: center;
  min-height: 36px;
  cursor: pointer;
  color: var(--accent);
  font-size: var(--fs-sm);
  list-style: none;
}
summary::-webkit-details-marker {
  display: none;
}
details[open] summary .icon {
  transform: rotate(180deg);
}
h4 {
  margin: var(--space-3) 0 var(--space-1);
  font-size: var(--fs-sm);
  font-weight: 600;
}
ul {
  margin: 0;
  padding-left: 1.25em;
}
li + li {
  margin-top: var(--space-1);
}
.src,
time {
  font-variant-numeric: tabular-nums;
  white-space: nowrap;
}
.src {
  display: inline-block;
  margin-left: 6px;
  font-size: var(--fs-xs);
  text-decoration: underline;
  text-underline-offset: 2px;
}
.foot {
  margin-top: var(--space-3);
  font-size: var(--fs-xs);
}
.recent,
.profile + .conversations,
.todos + .todos {
  border-top: 1px solid var(--line);
  padding-top: var(--space-4);
}
.recent :deep(.listen) {
  background: var(--accent-soft);
  border-color: transparent;
}
.recent :deep(.listen.playing) {
  background: var(--accent);
  color: var(--surface);
}
.related {
  margin-top: var(--space-4);
}
.related > div {
  gap: 0 var(--space-3);
}
.related a,
.related button,
.related span {
  line-height: 2.4;
}
.filters {
  gap: var(--space-2) var(--space-3);
}
.search {
  flex: 1 1 16em;
  position: relative;
  min-width: 0;
}
.search .icon {
  position: absolute;
  left: 11px;
  top: 50%;
  transform: translateY(-50%);
  color: var(--muted);
  pointer-events: none;
}
input {
  min-width: 0;
  min-height: 38px;
  padding: var(--space-1) var(--space-2);
}
input[type="search"] {
  width: 100%;
  padding-left: 36px;
}
input[type="date"] {
  min-height: 36px;
  margin-left: var(--space-1);
  max-width: 100%;
  font-variant-numeric: tabular-nums;
}
.conv {
  padding: var(--space-4) 0;
  border-bottom: 1px solid var(--line);
}
.title {
  justify-content: space-between;
  color: var(--fg);
  font-weight: 600;
}
.title .icon {
  color: var(--muted);
}
.points,
.summary {
  color: var(--fg-2);
  margin-top: 6px;
}
.more {
  width: 100%;
  margin-top: var(--space-3);
}
.todos + .todos {
  margin-top: var(--space-4);
}
.todos ul {
  list-style: none;
  margin: 0;
  padding: 0;
  font-size: var(--fs-md);
}
.todos .todo {
  display: flex;
  align-items: flex-start;
  gap: var(--space-2);
  padding-top: var(--space-2);
}
.todos .todo + .todo {
  margin-top: 0;
}
.todos .todo > .marks {
  flex: none;
  margin: -3px 0 0;
}
.todos .todo .body {
  flex: 1;
  min-width: 0;
}
.recipient {
  font-size: var(--fs-sm);
  margin-right: var(--space-1);
  color: var(--accent);
}
.from {
  display: inline-flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 0 4px;
  font-size: var(--fs-sm);
  padding: 3px 0 0;
}
.from .icon,
.due .icon {
  vertical-align: -2px;
}
.due {
  display: inline-block;
  max-width: 100%;
}
.aliases {
  border-bottom: 1px solid var(--line);
  padding-bottom: var(--space-2);
  margin: -8px 0 var(--space-3);
}
.aliases summary {
  display: flex;
  min-height: 40px;
  gap: var(--space-2);
}
.aliases summary .icon {
  margin-left: auto;
}
.alias-suggestions {
  margin-top: var(--space-3);
  font-size: var(--fs-sm);
}
.aliases form,
.alias-list {
  margin-top: var(--space-2);
}
.aliases form {
  max-width: 24rem;
}
.aliases input {
  flex: 1;
}
.alias-list span {
  display: inline-flex;
  align-items: center;
  max-width: 100%;
  padding-left: var(--space-3);
  background: var(--bg);
  border-radius: var(--radius-sm);
  font-size: var(--fs-sm);
}
.alias-list .x {
  flex: none;
  width: 36px;
  color: var(--fg-2);
}
@media (hover: hover) {
  .tabs button:hover,
  .title:hover,
  .title:hover .icon {
    color: var(--accent);
  }
  .related a:hover,
  .btn-ghost:hover,
  summary:hover,
  .from:hover {
    text-decoration: underline;
    text-underline-offset: 3px;
  }
}
@container (max-width: 460px) {
  .tabs {
    justify-content: space-between;
    gap: 0;
  }
  .tabs button {
    font-size: var(--fs-sm);
    padding: 0 2px;
    gap: 3px;
  }
  h2 {
    font-size: var(--fs-lg);
  }
  [role="tabpanel"] {
    padding-top: var(--space-4);
  }
  input {
    font-size: var(--fs-md);
  }
  .filters label {
    flex: 1 1 100%;
  }
  .filters .muted {
    display: flex;
    align-items: center;
    justify-content: space-between;
  }
}
@container (max-width: 315px) {
  .tabs button {
    padding: 0;
    gap: 2px;
  }
  .tabs .count {
    min-width: 17px;
    padding: 0 4px;
  }
  .recent :deep(.meta) {
    gap: var(--space-1);
    font-size: var(--fs-xs);
  }
  .recent :deep(.meta button) {
    font-size: inherit;
  }
}
</style>
