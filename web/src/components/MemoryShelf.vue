<script setup lang="ts">
import { localStamp } from "../lib/time";
import { onBeforeUnmount, ref, shallowRef, watch } from "vue";
import { t } from "../i18n";
import { convPath, get, onSessionEnd } from "../lib/api";
import {
  basisKeys, category, evidenceTime, kinds, memoryPage, memoryParams, pageSize, statusKey,
  type Evidence, type MemoryItem, type MemoryQuery,
} from "../lib/memory";
import { resolveScope } from "../lib/snapshot";
import { speakerLabel } from "../lib/speakers";
import Icon from "./Icon.vue";
import MeRow from "./MeRow.vue";

const props = defineProps<{ account: string }>();
const panel = ref<HTMLDetailsElement>();
const query = shallowRef<MemoryQuery | null>(null);
const result = shallowRef<ReturnType<typeof memoryPage> | null>(null);
const failed = ref(false);

function close() {
  query.value = null;
  if (panel.value) panel.value.open = false;
}
function currentAccount() {
  if ((resolveScope()?.account ?? "") === props.account) return true;
  close();
  return false;
}
function toggle() {
  query.value = panel.value?.open ? { kind: "fact", offset: 0 } : null;
}
const unsubscribe = onSessionEnd(close);
window.addEventListener("pagehide", close);
window.addEventListener("focus", currentAccount);
onBeforeUnmount(() => {
  unsubscribe();
  window.removeEventListener("pagehide", close);
  window.removeEventListener("focus", currentAccount);
});

// Only the expanded view owns its data. A late page cannot replace a newer query or a different account.
watch(query, async (next, _, onCleanup) => {
  result.value = null;
  failed.value = false;
  if (!next || !currentAccount()) return;
  let live = true;
  onCleanup(() => { live = false; });
  try {
    const { items } = await get<{ items: MemoryItem[] }>("/api/memory", memoryParams(next));
    if (live && currentAccount()) result.value = memoryPage(items, next);
  } catch {
    if (live && currentAccount()) failed.value = true;
  }
}, { flush: "sync" });

function select(next: MemoryQuery) {
  query.value = next;
  if (panel.value && panel.value.getBoundingClientRect().top < 0) panel.value.scrollIntoView({ block: "start" });
}
function sourceLink(source: Evidence) {
  const at = evidenceTime(source);
  return { path: convPath(source.conversation), query: at ? { at } : {} };
}
const timeLabel = (iso: string) => localStamp(iso).slice(0, 16);
</script>

<template>
  <details ref="panel" class="memories" @toggle="toggle">
    <summary>
      <MeRow icon="list" :title="t('memory.title')" :sub="t('me.memorySub')">
        <Icon name="chevron-right" class="arrow muted" :size="18" />
      </MeRow>
    </summary>
    <template v-if="query">
      <div class="filters" role="group" :aria-label="t('memory.title')">
        <button
          v-for="kind in kinds"
          :key="kind"
          type="button"
          class="chip"
          :class="{ on: query.kind === kind }"
          :aria-pressed="query.kind === kind"
          @click="select({ kind, offset: 0 })"
        >{{ t(`memory.kind.${kind}`) }}</button>
      </div>
      <div v-if="query.linked" class="project">
        <button type="button" class="btn-ghost" @click="select(query.linked.back)">
          <Icon name="chevron-left" :size="16" />{{ t("memory.backToList") }}
        </button>
      </div>
      <div v-else-if="query.project" class="project">
        <button type="button" class="btn-ghost" @click="select({ kind: 'project', offset: query.project.returnOffset })">
          <Icon name="chevron-left" :size="16" />{{ t("memory.back") }}
        </button>
        <h3>{{ query.project.text }}</h3>
      </div>
      <p v-if="failed" role="alert">
        {{ t("memory.failed") }}
        <button type="button" @click="select({ ...query })">{{ t("common.retry") }}</button>
      </p>
      <p v-else-if="!result" class="muted" role="status">{{ t("common.loading") }}</p>
      <template v-else>
        <p v-if="!result.items.length" class="muted" role="status">
          {{ t(query.project || query.linked ? "memory.noRelated" : "memory.empty") }}
        </p>
        <article v-for="item in result.items" :key="item.id">
          <div class="meta muted">
            <b v-if="query.project || query.linked">{{ t(`memory.kind.${category(item)}`) }}</b>
            <span v-if="item.details.subject">{{ speakerLabel(item.details.subject) }}</span>
            <span v-for="key in basisKeys(item)" :key="key" :class="{ possible: key === 'memory.inferred' }">
              {{ t(key) }}
            </span>
          </div>
          <h3 :class="{ superseded: item.superseded_by?.length || !item.active }">{{ item.text }}</h3>
          <p v-if="!item.revised && item.details.object && !item.text.includes(item.details.object)" class="muted">
            {{ t("memory.about", { name: item.details.object }) }}
          </p>
          <p v-if="item.effective_at" class="muted">
            {{ t(category(item) === "event" ? "memory.when" : "memory.effective", { time: timeLabel(item.effective_at) }) }}
          </p>
          <p v-if="item.kind === 'todo'">
            {{ t("memory.owner", { name: item.details.owner && item.details.owner !== '未知' ? speakerLabel(item.details.owner) : t("common.unknown") }) }}
            · {{ t(statusKey(item)) }}
            <span v-if="item.details.due"> · {{ item.details.due }}</span>
          </p>
          <p v-if="!item.revised && (item.details.reason || item.details.rationale)">
            <b>{{ t("memory.reason") }}</b> {{ item.details.reason || item.details.rationale }}
          </p>
          <p v-if="!item.revised && item.details.alternatives?.length">
            <b>{{ t("memory.alternatives") }}</b> {{ item.details.alternatives.join(t("common.list")) }}
          </p>
          <RouterLink v-for="(source, i) in item.sources" :key="i" class="evidence" :to="sourceLink(source)">
            <span>{{ t(item.revised ? "memory.originalSource" : "memory.source") }} {{ evidenceTime(source) ? timeLabel(evidenceTime(source)) : i + 1 }}</span>
            <span v-if="source.quote" class="quote">{{ source.quote }}</span>
            <Icon name="chevron-right" :size="14" />
          </RouterLink>
          <div v-if="!query.linked && (item.supersedes || item.superseded_by?.length)" class="related">
            <button v-if="item.supersedes" type="button"
              @click="select({ kind: query.kind, offset: 0, linked: { id: item.supersedes, back: query } })"
            >{{ t("memory.priorRecord") }}</button>
            <button v-for="(id, i) in item.superseded_by" :key="id" type="button"
              @click="select({ kind: query.kind, offset: 0, linked: { id, back: query } })"
            >{{ t("memory.laterRecord") }}{{ (item.superseded_by?.length ?? 0) > 1 ? ' ' + (i + 1) : '' }}</button>
          </div>
          <template v-if="item.kind === 'project'">
            <details v-if="item.members?.length">
              <summary>{{ t("memory.members", { n: item.members.length }) }}</summary>
              <RouterLink v-for="(id, i) in item.members" :key="id" class="evidence" :to="convPath(id)">
                {{ t(id.startsWith("e") ? "title.episode" : "title.conversation") }} {{ i + 1 }}
                <Icon name="chevron-right" :size="14" />
              </RouterLink>
            </details>
            <button
              v-if="!query.project"
              type="button"
              @click="select({ kind: 'project', offset: 0, project: { id: item.id, text: item.text, returnOffset: query.offset } })"
            >{{ t("memory.related") }}</button>
          </template>
        </article>
        <div v-if="query.offset || result.more" class="pager">
          <button v-if="query.offset" type="button" @click="select({ ...query, offset: query.offset - pageSize })">
            {{ t("memory.previous") }}
          </button>
          <button v-if="result.more" type="button" @click="select({ ...query, offset: query.offset + pageSize })">
            {{ t("memory.next") }}
          </button>
        </div>
      </template>
    </template>
  </details>
</template>

<style scoped>
.memories { container-type: inline-size; overflow-wrap: anywhere; scroll-margin-top: 64px; }
summary { cursor: pointer; }
.filters, .meta, .evidence, .pager {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
.memories > summary::-webkit-details-marker { display: none; }
.memories[open] { padding-bottom: var(--space-3); }
.memories[open] > summary .arrow { transform: rotate(90deg); }
.meta { flex-wrap: wrap; }
.superseded { color: var(--muted); }
.related { display: flex; flex-wrap: wrap; gap: var(--space-2); }
.filters {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  margin: var(--space-3) 0;
}
.filters button {
  justify-content: center;
  padding: 0 var(--space-1);
  font-size: var(--fs-sm);
  min-height: 36px;
  white-space: normal;
}
@container (min-width: 600px) {
  .filters { grid-template-columns: repeat(6, minmax(0, 1fr)); }
}
@container (max-width: 300px) {
  .filters { grid-template-columns: repeat(2, minmax(0, 1fr)); }
}
.project .btn-ghost { display: inline-flex; align-items: center; padding: 0; }
.project h3, .pager { margin-top: var(--space-2); }
article, .pager { border-top: 1px solid var(--line); padding-top: var(--space-3); }
article, .project { padding-bottom: var(--space-2); }
article:last-child { padding-bottom: 0; }
article h3, .project h3 { margin: 0; font-size: var(--fs-md); }
.meta, .evidence, p, article details { font-size: var(--fs-sm); }
.meta:not(:empty) { margin-bottom: var(--space-1); }
p, article details, article button { margin: var(--space-2) 0 0; }
article p b { color: var(--fg-2); }
.possible { color: var(--warn); }
.evidence { min-height: 36px; }
.evidence > :first-child { flex: 0 1 auto; }
.quote { min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; color: var(--muted); }
.evidence .icon { margin-left: auto; flex: none; }
.pager { justify-content: space-between; }
</style>
