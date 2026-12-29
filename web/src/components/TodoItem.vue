<script setup lang="ts">
import { localYmd } from "../lib/time";
// One of my todos in two lines: what, then where it came from (the sentence, whom it is to, the conversation, the
// time said); a tap opens the transcript at that sentence. On a phone a swipe left of 60 px marks it done. Under it
// a sentence that suggests it is done (a hint: it opens that sentence, × undoes the hint) and, for the same todo said
// several times, each time (TodoSources)
import { computed, ref } from "vue";
import { t as tr } from "../i18n";
import { convPath, hhmm, type TodoView } from "../lib/api";
import { useMutation } from "../lib/mutation";
import { speakerLabel, speakerList } from "../lib/speakers";
import { toast } from "../lib/toast";
import { autoUndone, markOf, undoAuto } from "../lib/todos";
import Icon from "./Icon.vue";
import TodoMarks from "./TodoMarks.vue";
import TodoSources from "./TodoSources.vue";

const { t } = defineProps<{ t: TodoView }>();
const cut = (s: string, n: number) => ([...s].length > n ? [...s].slice(0, n).join("") + "…" : s);
const archived = computed(() => markOf(t) === "dismiss");
const context = computed(() =>
  [
    t.quote && tr("todoItem.quote", { q: cut(t.quote, 40) }),
    t.owner && t.owner !== "我" && speakerLabel(t.owner),
    t.with?.length &&
      tr(t.to ? "todoItem.promised" : "todoItem.with", { who: speakerList(t.with) }),
    t.title ? cut(t.title, 12) : t.start && tr("todoItem.conv", { t: hhmm(t.start) }),
    t.at && (archived.value || t.stale ? localYmd(t.at) + " " + hhmm(t.at) : hhmm(t.at)),
  ]
    .filter(Boolean)
    .join(" · "),
);
const when = computed(() =>
  [
    t.due_date && (archived.value || t.stale)
      ? t.due_date
      : t.age_days
        ? tr("todoItem.overdue", { n: t.age_days }, t.age_days)
        : t.due,
    t.due && t.due_certainty === "tentative" && tr("todoItem.tentative"),
  ]
    .filter(Boolean)
    .join(" · "),
);
const to = computed(
  () =>
    convPath(t.conv, t.episode_id ? "episode" : undefined) +
    (t.at ? "?" + new URLSearchParams({ tab: "transcript", at: t.at }) : ""),
);
const hint = computed(() => (t.done_hint && !t.mark && !autoUndone(t.id, t.done_hint) ? t.done_hint : null));
const { busy, run } = useMutation();
const dismiss = () =>
  run(async () => {
    await undoAuto(t.id!, hint.value!);
    toast(tr("common.undone"));
  });

// the swipe: touch only (a mouse drags text), a mostly vertical move is the page's scroll
const marks = ref<InstanceType<typeof TodoMarks>>();
const dx = ref(0);
let x0 = NaN,
  y0 = 0,
  swiped = false;
function down(e: PointerEvent) {
  if (e.pointerType !== "touch" || !t.id || markOf(t)) return;
  [x0, y0, swiped] = [e.clientX, e.clientY, false];
}
function move(e: PointerEvent) {
  if (Number.isNaN(x0)) return;
  const x = e.clientX - x0;
  if (!dx.value && Math.abs(e.clientY - y0) > Math.abs(x)) x0 = NaN;
  else dx.value = Math.min(0, x);
}
function up() {
  if (dx.value <= -60) {
    swiped = true;
    void marks.value?.mark("done");
  }
  cancel();
}
const cancel = () => ([x0, dx.value] = [NaN, 0]);
function guard(e: MouseEvent) {
  if (swiped) e.preventDefault(); // the swipe's own click: no opening
  swiped = false;
}
</script>

<template>
  <li class="todo-item" :class="{ swiping: dx }">
    <span v-if="dx" class="behind"><Icon name="check" :size="18" />{{ tr("todoItem.done") }}</span>
    <div
      class="slide"
      :style="dx ? { transform: `translateX(${dx}px)` } : undefined"
      @pointerdown="down"
      @pointermove="move"
      @pointerup="up"
      @pointercancel="cancel"
    >
      <TodoMarks v-if="t.id" :id="t.id" ref="marks" :mark="t.mark" />
      <div class="body">
        <RouterLink class="main" :to="to" @click.capture="guard">
          <div class="what">
            <small v-if="t.revised" class="muted">{{ tr("common.revised") }} · </small>
            {{ t.revised ? t.text : (t.short ?? t.text) }}<span v-if="when" class="when"> · {{ when }}</span>
          </div>
          <div v-if="context" class="ctx">{{ context }}</div>
        </RouterLink>
        <div v-if="archived && t.auto" class="ctx">{{ tr(`autoTodos.${t.auto.kind}`) }}</div>
        <div v-if="hint" class="hint">
          <RouterLink
            :to="{ path: convPath(hint.conv ?? ''), query: hint.at ? { tab: 'transcript', at: hint.at } : {} }"
            >{{
              tr("todoItem.maybeDone", { q: tr("todoItem.quote", { q: cut(hint.quote ?? "", 40) }) })
            }}</RouterLink
          ><button
            class="x"
            :disabled="busy"
            :title="tr('todoItem.notDone')"
            :aria-label="tr('todoItem.notDone')"
            @click="dismiss"
          >
            <Icon name="x" :size="14" />
          </button>
        </div>
        <TodoSources v-if="t.sources?.length" :sources="t.sources" />
      </div>
    </div>
  </li>
</template>

<style scoped>
.todo-item {
  position: relative;
  list-style: none;
}
.todo-item.swiping {
  overflow: hidden; /* the row slides under the card's edge (not always: the ⋯ menu hangs below the row) */
}
.todo-item + .todo-item {
  border-top: 1px solid var(--line);
}
/* what a swipe uncovers */
.behind {
  position: absolute;
  inset: 0;
  display: flex;
  align-items: center;
  justify-content: flex-end;
  gap: var(--space-1);
  padding-right: var(--space-4);
  background: var(--ok-soft);
  color: var(--ok);
  font-size: var(--fs-sm);
}
.slide {
  position: relative;
  display: flex;
  align-items: flex-start;
  gap: var(--space-2);
  padding: var(--space-2) 0;
  background: var(--surface);
  touch-action: pan-y; /* a sideways move is the swipe's, not the browser's */
}
@media (pointer: coarse) {
  .slide {
    -webkit-touch-callout: none;
    -webkit-user-select: none;
    user-select: none;
  }
}
:global(html.in-app .todo-item .slide) {
  -webkit-touch-callout: none;
  -webkit-user-select: none;
  user-select: none;
}
.slide > .marks {
  margin: -2px 0 0;
}
.body {
  flex: 1;
  min-width: 0;
  font-size: var(--fs-sm);
}
.main {
  display: block;
  color: var(--fg);
}
.when {
  color: var(--muted);
  font-size: var(--fs-xs);
  white-space: nowrap; /* keep a short date on one line */
}
.hint {
  display: flex;
  align-items: center;
  font-size: var(--fs-xs);
}
.hint a {
  color: var(--ok);
}
/* the glyph is small, the button around it 32 px */
.x {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-width: 32px;
  min-height: 32px;
  padding: 0;
  border: 0;
  background: none;
  color: var(--muted);
}
.ctx {
  font-size: var(--fs-xs);
  color: var(--muted);
  overflow-wrap: anywhere;
}
</style>
