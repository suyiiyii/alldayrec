<script setup lang="ts">
import { localYmd } from "../lib/time";
import { computed, onMounted, onUnmounted, ref, watch } from "vue";
import { t } from "../i18n";
import { get, hhmm, post } from "../lib/api";
import { play, player, stopClip } from "../lib/audio";
import { dayLabel, deviceToday } from "../lib/calendar";
import { checkDone } from "../lib/speakers";
import Icon from "./Icon.vue";

interface Card {
  id: string;
  remaining: number;
  kind: "a" | "b" | "c"; // a: 我? b: a name the voice is near; c: the name the server gave it
  conv: string;
  label: string;
  name: string;
  start: string;
  clip: { start: string; end: string; device: string | null; text: string | null };
}

const card = ref<Card | null>(null),
  busy = ref(false),
  err = ref(""),
  done = ref(""),
  undo = ref(""),
  panel = ref<HTMLElement>();
let revision = 0;
async function load() {
  const seq = ++revision;
  try {
    const r = await get<{ card: Card | null }>("/api/voice-check");
    if (seq === revision) {
      card.value = r.card;
      err.value = "";
    }
  } catch {
    // A background refresh should leave the timeline alone while offline.
  }
}
defineExpose({ load });
onMounted(load);

// A background tab or a card below the fold is not a skip.
let visible = false;
let acknowledged = "";
function shown() {
  const id = card.value?.id;
  if (!visible || document.hidden || !id || id === acknowledged) return;
  acknowledged = id;
  post("/api/voice-check", { answer: "shown", id }).catch(() => {
    if (acknowledged === id) acknowledged = "";
  });
}
const observer = new IntersectionObserver(([entry]) => {
  visible = !!entry?.isIntersecting;
  shown();
});
watch(
  [panel, () => card.value?.id],
  () => {
    observer.disconnect();
    visible = false;
    if (panel.value && card.value) observer.observe(panel.value);
  },
  { flush: "post" },
);
onMounted(() => document.addEventListener("visibilitychange", shown));
onUnmounted(() => {
  observer.disconnect();
  document.removeEventListener("visibilitychange", shown);
});

const clipId = computed(() => "check" + card.value?.clip.device + card.value?.clip.start);
const heard = computed(() => player.heard.has(clipId.value));
// Show the date too for older clips.
const when = (iso: string) =>
  (localYmd(iso) === deviceToday() ? "" : dayLabel(localYmd(iso)) + " ") + hhmm(iso);
const src = (c: Card["clip"]) =>
  `/api/audio?${new URLSearchParams({ start: c.start, end: c.end, ...(c.device && { device: c.device }) })}`;

async function answer(a: "yes" | "no" | "later" | "not_a_person" | "undo") {
  if (busy.value) return;
  busy.value = true;
  err.value = "";
  if (player.playing === clipId.value) stopClip();
  try {
    const id = a === "undo" ? undo.value : card.value?.id;
    const r = await post<{ ok: boolean; undo?: string }>("/api/voice-check", { answer: a, id });
    done.value = a === "undo" ? "common.undone" : checkDone(a, r);
    undo.value = r.undo ?? "";
    card.value = null;
    await load();
  } catch {
    err.value = a === "undo" ? "voiceCheck.undoFailed" : "voiceCheck.failed";
  } finally {
    busy.value = false;
  }
}
</script>

<template>
  <div v-if="card || done" ref="panel" class="card ask">
    <div v-if="done" class="receipt" role="status">
      {{ t(done) }}
      <button v-if="undo" :disabled="busy" @click="answer('undo')">{{ t("common.undo") }}</button>
    </div>
    <p v-if="err" class="bad" role="alert">{{ t(err) }}</p>
    <template v-if="card">
      <div class="title">
        {{
          card.kind === "a" ? t("voiceCheck.titleMe") : t("voiceCheck.title", { name: card.name })
        }}
      </div>
      <p class="hint">
        {{ t("voiceCheck.hint", { at: when(card.clip.start) }) }}
        <span v-if="card.remaining">{{ t("voiceCheck.more", { n: card.remaining }) }}</span>
      </p>
      <button
        class="clip"
        :class="{ playing: player.playing === clipId }"
        :disabled="player.failed.has(clipId)"
        @click="play(clipId, src(card.clip))"
      >
        <Icon :name="player.playing === clipId ? 'square' : 'play'" :size="14" />
        <span>{{ card.clip.text || t("selfVoice.noText") }}</span>
      </button>
      <div class="acts">
        <button class="btn-primary" :disabled="busy || !heard" @click="answer('yes')">
          {{ t("voiceCheck.yes") }}
        </button>
        <button :disabled="busy || !heard" @click="answer('no')">{{ t("voiceCheck.no") }}</button>
        <button :disabled="busy || !heard" @click="answer('not_a_person')">
          {{ t("voiceCheck.ignore") }}
        </button>
        <button :disabled="busy" @click="answer('later')">{{ t("voiceCheck.skip") }}</button>
      </div>
      <p v-if="player.failed.has(clipId)" class="bad">{{ t("voiceCheck.missing") }}</p>
      <p v-else-if="!heard" class="hint">{{ t("voiceCheck.listen") }}</p>
    </template>
  </div>
</template>

<style scoped>
/* as 「哪个是你？」: the cards that ask something are on the accent's light ground */
.ask {
  background: var(--accent-soft);
}
.receipt {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  font-size: var(--fs-sm);
}
.receipt + .title {
  margin-top: 12px;
}
.title {
  font-weight: 600;
}
.hint {
  font-size: var(--fs-sm);
  color: var(--fg-2);
  margin: 4px 0 8px;
}
.clip {
  display: flex;
  align-items: center;
  gap: 6px;
  max-width: 100%;
  text-align: left;
}
.clip span {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}
.clip.playing {
  border-color: var(--accent);
  color: var(--accent);
}
.acts button {
  min-height: 44px;
  padding-inline: 9px;
  min-width: 44px;
}
.acts {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  align-items: center;
  margin-top: 8px;
  font-size: var(--fs-sm);
}
</style>
