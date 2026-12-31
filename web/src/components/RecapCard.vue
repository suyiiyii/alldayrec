<script setup lang="ts">
import { legacyLabel } from "../lib/time";
import { computed } from "vue";
import { intl, lang, t } from "../i18n";
import Icon from "./Icon.vue";
import TodoItem from "./TodoItem.vue";
import { convPath, hhmm, type Recap } from "../lib/api";
import { shiftDay, deviceToday } from "../lib/calendar";
import { open as unmarked } from "../lib/todos";
import { labelText } from "../lib/speakers";

// the newest daily recap, folded to its headline unless open; a todo marked 完成 or 不对 leaves it at once
const props = defineProps<{ recap: Recap; open?: boolean }>();
const todos = computed(() => unmarked(props.recap.todos));
const index = computed(() => props.recap.index ?? []);
const hasRecap = computed(
  () => !!props.recap.headline || props.recap.highlights.length > 0 || todos.value.length > 0 || props.recap.people.length > 0,
);
// a conversation, or one of its topics, opens 原文 at that sentence
const link = (id: string, at?: string | null) =>
  at ? { path: convPath(id), query: { tab: "transcript", at } } : convPath(id);
// what closed itself that day, and what is due today: only on yesterday's recap, read this morning
const autoLine = computed(() => {
  const a = props.recap.auto;
  const parts = [
    a?.closed && t("recapCard.autoClosed", a.closed),
    a?.due && props.recap.date === shiftDay(deviceToday(), -1) && t("recapCard.dueToday", a.due),
  ];
  return parts.filter(Boolean).join(" · ");
});
// what of that day is not in here, outside the card's folding: a recap that looks whole may not be
const missing = computed(() => {
  const m = props.recap.missing;
  const min = (s: number) => t("common.min", { n: Math.round(s / 60) });
  return [
    m?.mic_s && t("recapCard.missingMic", { time: min(m.mic_s) }),
    m?.pending_s && t("recapCard.missingPending", { time: min(m.pending_s) }),
    m?.sending && t("recapCard.missingSending"),
  ]
    .filter(Boolean)
    .join(t("recapCard.missingSep"));
});
const when = computed(() =>
  props.recap.date === shiftDay(deviceToday(), -1)
    ? t("recapCard.yesterday")
    : t("recapCard.of", {
        day:
          lang() === "zh"
            ? props.recap.date.slice(5)
            : new Date(props.recap.date + "T12:00:00").toLocaleDateString(intl(), {
                month: "short",
                day: "numeric",
              }),
      }),
);
</script>

<template>
  <details v-if="hasRecap" class="card recap" :open="open">
    <summary>
      <span class="meta"
        ><Icon class="chev" name="chevron-right" :size="14" />{{ when }} ·
        {{ t("calendar.convs", recap.conversations)
        }}<template v-if="todos.length"> · {{ t("convItem.todos", todos.length) }}</template></span
      >
      <div v-if="recap.headline" class="title">{{ labelText(recap.headline) }}</div>
    </summary>
    <ul v-if="recap.highlights.length">
      <li v-for="(h, i) in recap.highlights" :key="i">
        <RouterLink v-if="h.conv" :to="link(h.conv, h.at)"
          >{{ labelText(h.text, h.participants)
          }}<Icon class="go" name="chevron-right" :size="16" /></RouterLink
        ><template v-else>{{ labelText(h.text, h.participants) }}</template>
      </li>
    </ul>
    <RouterLink v-if="autoLine" class="auto" to="/todos">{{ autoLine }}</RouterLink>
    <template v-if="todos.length">
      <div class="sub">{{ t("recapCard.mine") }}</div>
      <ul class="todos">
        <TodoItem v-for="x in todos" :key="x.id ?? x.text" :t="x" />
      </ul>
    </template>
    <template v-if="recap.people.length">
      <div class="sub">{{ t("recapCard.people") }}</div>
      <ul>
        <li v-for="p in recap.people" :key="p.who">
          {{ t("recapCard.person", { who: p.who, note: p.note }) }}
        </li>
      </ul>
    </template>
    <details v-if="index.length" class="index" :open="!recap.headline">
      <summary>
        <Icon class="chev" name="chevron-right" :size="12" />{{ t("recapCard.dayIndex") }}
      </summary>
      <ul class="dir">
        <li v-for="e in index" :key="e.id">
          <RouterLink class="conv" :to="link(e.id, e.start)">
            <span class="time">{{ hhmm(legacyLabel(e.start, e.start_local)) }}</span>
            <span class="ctitle">{{ labelText(e.title || t("conv.untitled"), e.participants) }}</span>
          </RouterLink>
          <ul v-if="e.topics.length" class="topics">
            <li v-for="(tp, i) in e.topics" :key="i">
              <RouterLink :to="link(e.id, tp.at || e.start)">{{ labelText(tp.title, e.participants) }}</RouterLink>
            </li>
          </ul>
        </li>
      </ul>
    </details>
  </details>
  <details v-else-if="index.length" class="card recap" :open="open">
    <summary>
      <span class="meta"
        ><Icon class="chev" name="chevron-right" :size="14" />{{ t("recapCard.index", index.length) }}</span
      >
    </summary>
    <ul class="dir">
      <li v-for="e in index" :key="e.id">
        <RouterLink class="conv" :to="link(e.id, e.start)">
          <span class="time">{{ hhmm(legacyLabel(e.start, e.start_local)) }}</span>
          <span class="ctitle">{{ labelText(e.title || t("conv.untitled"), e.participants) }}</span>
        </RouterLink>
        <ul v-if="e.topics.length" class="topics">
          <li v-for="(tp, i) in e.topics" :key="i">
            <RouterLink :to="link(e.id, tp.at || e.start)">{{ labelText(tp.title, e.participants) }}</RouterLink>
          </li>
        </ul>
      </li>
    </ul>
  </details>
  <RouterLink v-if="missing" class="missing" to="/progress">
    <Icon name="alert-circle" :size="16" /><span>{{ t("recapCard.missing", { what: missing }) }}</span>
  </RouterLink>
</template>

<style scoped>
.missing {
  display: flex;
  align-items: flex-start;
  gap: var(--space-1);
  padding: var(--space-2) var(--space-1);
  min-height: 44px;
  font-size: var(--fs-xs);
  line-height: 1.4;
  color: var(--muted);
  text-decoration: none;
}
/* the browser's ▼ is bigger and blacker than the line it opens: a small chevron that turns instead */
summary {
  cursor: pointer;
  list-style: none;
}
summary::-webkit-details-marker {
  display: none;
}
.meta {
  display: inline-flex;
  align-items: center;
  gap: 2px;
  font-size: var(--fs-xs);
  color: var(--muted);
}
.chev {
  margin-left: -2px;
}
@media (prefers-reduced-motion: no-preference) {
  .chev {
    transition: transform 0.15s;
  }
}
details[open] > summary .chev {
  transform: rotate(90deg);
}
.title {
  font-weight: 600;
  line-height: 1.4;
  margin: 2px 0;
}
/* the day's points read as text; a grey chevron at the row's end says which open a conversation */
ul a {
  display: flex;
  align-items: flex-start;
  gap: var(--space-2);
  color: inherit;
}
.go {
  margin: 4px 0 0 auto;
  color: var(--muted);
}
ul {
  margin: 6px 0 0;
  padding-left: 20px;
  font-size: var(--fs-sm);
}
/* the todos start with their tick box, no bullet */
.todos {
  list-style: none;
  padding-left: 0;
}
.sub {
  font-size: var(--fs-xs);
  color: var(--muted);
  margin-top: 8px;
}
.auto {
  display: flex;
  align-items: center;
  min-height: 32px;
  font-size: var(--fs-xs);
}
/* the day's directory: folded to one small line under the recap, a compact list when opened */
.index {
  margin-top: 8px;
}
.index > summary {
  display: inline-flex;
  align-items: center;
  gap: 2px;
  font-size: var(--fs-xs);
  color: var(--muted);
}
.index[open] > summary .chev {
  transform: rotate(90deg);
}
.dir {
  list-style: none;
  padding-left: 0;
  margin: 4px 0 0;
}
.dir > li {
  padding: 4px 0;
  border-top: 1px solid var(--line);
}
.dir .conv {
  display: flex;
  align-items: baseline;
  gap: var(--space-2);
  color: var(--fg);
  font-size: var(--fs-sm);
}
.dir .time {
  flex: none;
  color: var(--muted);
  font-size: var(--fs-xs);
  font-variant-numeric: tabular-nums;
}
.dir .ctitle {
  min-width: 0;
}
.topics {
  display: flex;
  flex-wrap: wrap;
  gap: 2px var(--space-3);
  margin: 2px 0 0;
  padding-left: 0;
  list-style: none;
  font-size: var(--fs-xs);
}
.topics a {
  display: inline;
  color: var(--accent);
}
</style>
