<script setup lang="ts">
// Hide a reminder without making a claim about the result. Fetch the history only when opened.
import { computed, ref, watch } from "vue";
import AppHeader from "../components/AppHeader.vue";
import AutoTodos from "../components/AutoTodos.vue";
import Icon from "../components/Icon.vue";
import Skeleton from "../components/Skeleton.vue";
import TodoItem from "../components/TodoItem.vue";
import { t } from "../i18n";
import { errorTitle, get, type Due, type TodoView } from "../lib/api";
import { useMutation } from "../lib/mutation";
import { bulkLimit, dismissEarlier, listRevision, markOf, open } from "../lib/todos";

const due = ref<Due[] | null>(null);
const auto = ref<TodoView[]>([]);
const { busy, error, detail, run } = useMutation();
const failed = ref<unknown>();
const historyOpen = ref(false);
const history = ref<TodoView[] | null>(null);
const historyFailed = ref<unknown>();
const reload = () => listRevision.value++;

watch(listRevision, async (_, __, onCleanup) => {
  let live = true;
  onCleanup(() => { live = false; });
  failed.value = null;
  try {
    const [current, automatic] = await Promise.all([
      get<Due[]>("/api/todos/due"),
      get<TodoView[]>("/api/todos/auto"),
    ]);
    if (live) [due.value, auto.value] = [current, automatic];
  } catch (e) {
    if (live) failed.value = e;
  }
}, { immediate: true });

watch([historyOpen, listRevision], async ([expanded], _, onCleanup) => {
  history.value = null;
  historyFailed.value = null;
  if (!expanded) return;
  let live = true;
  onCleanup(() => { live = false; });
  try {
    const rows = await get<TodoView[]>("/api/todos/auto", { dismissed: "true" });
    if (live) history.value = rows.filter((x) => x.mark === "dismiss");
  } catch (e) {
    if (live) historyFailed.value = e;
  }
});
const dismissed = computed(() => history.value?.filter((x) => markOf(x) === "dismiss"));
function toggleHistory(event: Event) {
  historyOpen.value = (event.currentTarget as HTMLDetailsElement).open;
}
const latest = (ts: Due[]) => [...ts].sort((a, b) => b.due_date.localeCompare(a.due_date));
const groups = computed(() => {
  const ts = open(due.value ?? []);
  return [
    { key: "today", title: t("common.today"), items: ts.filter((x) => !x.age_days && !x.stale) },
    {
      key: "week",
      title: t("todos.week"),
      items: latest(ts.filter((x) => x.age_days && !x.stale)),
    },
    { key: "old", title: t("todos.old"), items: latest(ts.filter((x) => x.stale)) },
  ].filter((g) => g.items.length);
});
const dismiss = (items: Due[]) => run(() => dismissEarlier(items));
</script>

<template>
  <AppHeader />
  <main>
    <RouterLink class="back" to="/"
      ><Icon name="chevron-left" :size="18" />{{ t("common.today") }}</RouterLink
    >
    <h1>{{ t("title.todos") }}</h1>
    <p v-if="error" class="bad" role="alert" :title="detail">{{ error }}</p>
    <p v-if="failed" class="bad" role="alert" :title="errorTitle(failed)">
      {{ t("todos.failed") }} <button class="btn-ghost" @click="reload">{{ t("common.retry") }}</button>
    </p>
    <Skeleton v-else-if="!due" />
    <p v-else-if="!groups.length" class="card muted">{{ t("todos.none") }}</p>
    <p v-else class="hint">{{ t("todos.about") }}</p>
    <section v-for="g in groups" :key="g.key" class="card" :class="g.key">
      <div class="head">
        <h2>
          {{ g.title }}<span class="n">{{ g.items.length }}</span>
        </h2>
        <button v-if="g.key === 'old'" class="btn" :disabled="busy" @click="dismiss(g.items)">
          {{ g.items.length > bulkLimit ? t("todos.dismissBatch", { n: bulkLimit }) : t("todos.dismissAll") }}
        </button>
      </div>
      <p v-if="g.key === 'old'" class="hint">{{ t("todos.oldHint") }}</p>
      <ul>
        <TodoItem v-for="x in g.items" :key="x.id" :t="x" />
      </ul>
    </section>
    <details class="card history" @toggle="toggleHistory">
      <summary>
        <Icon class="chev" name="chevron-right" :size="16" />
        {{ t("todos.history") }}
        <span v-if="dismissed" class="n">{{ dismissed.length }}</span>
      </summary>
      <template v-if="historyOpen">
        <p v-if="historyFailed" class="bad" role="alert" :title="errorTitle(historyFailed)">
          {{ t("todos.failed") }} <button class="btn-ghost" @click="reload">{{ t("common.retry") }}</button>
        </p>
        <p v-else-if="!dismissed" class="hint" role="status">{{ t("common.loading") }}</p>
        <p v-else-if="!dismissed.length" class="hint">{{ t("todos.historyEmpty") }}</p>
        <template v-else>
          <p class="hint">{{ t("todos.historyHint") }}</p>
          <ul>
            <TodoItem v-for="x in dismissed" :key="x.id" :t="x" />
          </ul>
        </template>
      </template>
    </details>
    <AutoTodos :items="auto" @changed="reload" />
  </main>
</template>

<style scoped>
.back {
  display: inline-flex;
  align-items: center;
  min-height: 36px;
  margin-left: -4px;
}
h1 {
  margin: var(--space-1) 0 var(--space-4);
}
.head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: var(--space-2);
}
h2 {
  font-size: var(--fs-md);
  margin: 0;
}
.n {
  margin-left: var(--space-2);
  font-size: var(--fs-sm);
  font-weight: 400;
  color: var(--muted);
}
.hint {
  margin: var(--space-1) 0 0;
  font-size: var(--fs-xs);
  color: var(--muted);
}
ul {
  margin: var(--space-2) 0 0;
  padding-left: 0;
}
main > .hint {
  margin-bottom: var(--space-3);
}
.history > summary {
  display: flex;
  align-items: center;
  list-style: none;
  gap: var(--space-1);
  min-height: 36px;
  font-weight: 600;
  cursor: pointer;
}
.history > summary::-webkit-details-marker {
  display: none;
}
.history[open] .chev {
  transform: rotate(90deg);
}
.old :deep(.what) {
  color: var(--fg-2);
}
</style>
