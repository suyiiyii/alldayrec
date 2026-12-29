<script setup lang="ts">
import { localYmd } from "../lib/time";
import { computed, onMounted, onUnmounted, ref, shallowRef } from "vue";
import { t } from "../i18n";
import { hhmmss, type Row, type SpeechQuote } from "../lib/api";
import { player, playWhenReady, stopClip, toggle } from "../lib/audio";
import { speakerLabel } from "../lib/speakers";
import { loadSpeech, speechClip, type NameQuote, type SpeechReview } from "../lib/speech";
import Icon from "./Icon.vue";

// Keyed by the evidence pair or the history entry. Only the visible pair is
// fetched up front. In a person's history a tap loads just that conversation.
const props = defineProps<{ entry: SpeechQuote | NameQuote; name: string }>();
const emit = defineEmits<{ matched: [review: SpeechReview] }>();
const hint = "label" in props.entry ? props.entry : undefined;
const excerpt = shallowRef<Awaited<ReturnType<typeof loadSpeech>>>();
const busy = ref(false),
  missing = ref(false),
  context = ref(false);
const controller = new AbortController();
async function load() {
  busy.value = true;
  missing.value = false;
  try {
    const result = await loadSpeech(props.entry, props.name, controller.signal);
    if (controller.signal.aborted) return;
    excerpt.value = result;
    missing.value = !result;
    if (result?.review) emit("matched", result.review);
    if (result) return speechClip(result.quote);
  } catch {
    missing.value = true;
  } finally {
    busy.value = false;
  }
}
onMounted(() => {
  if (hint) void load();
});
onUnmounted(() => {
  controller.abort();
  if (lines.value.some(({ clip }) => clip?.id === player.playing)) stopClip();
});
function expand() {
  context.value = !context.value;
  if (context.value && !excerpt.value) void load();
}
const lines = computed(() => {
  const result = excerpt.value;
  if (!result) return [{ row: undefined, clip: undefined, target: false, neighbor: false }];
  return result.context.map((row) => {
    const target = row === result.candidate;
    const neighbor = !target && row !== result.quote;
    return { row, clip: neighbor ? undefined : speechClip(row), target, neighbor };
  });
});
const hasContext = computed(() => lines.value.some((line) => line.neighbor));
const visible = computed(() => lines.value.filter((line) => context.value || !line.neighbor));
const original = computed(() => excerpt.value?.candidate?.start ?? props.entry.at);
const playing = (r?: Row) => !!r && player.playing === r.id;
const stamp = (at: string) => localYmd(at) + " " + hhmmss(at);
</script>

<template>
  <div class="excerpt">
    <div class="meta">
      <time :datetime="original">{{ stamp(original) }}</time>
      <button
        v-if="hasContext || (!hint && !excerpt && !missing)"
        class="btn-ghost"
        :disabled="busy"
        :aria-expanded="context"
        @click="expand"
      >
        {{ context ? t("evidence.collapse") : t("evidence.context") }}
      </button>
      <RouterLink :to="'/c/' + encodeURIComponent(entry.conv) + '#' + encodeURIComponent(original)">
        {{ t("evidence.original") }}
      </RouterLink>
    </div>
    <div
      v-for="({ row, clip, target, neighbor }, i) in visible"
      :key="clip?.id || i"
      :class="{ turn: !neighbor, target, neighbor }"
    >
      <button
        v-if="clip || (!row && !hint && !missing)"
        class="listen"
        :class="{ playing: playing(clip) }"
        :disabled="busy"
        :aria-label="
          (playing(clip) ? t('speakers.stop') : t('evidence.listen')) +
          ' · ' +
          speakerLabel(row ? row.speaker : name)
        "
        @click="clip ? toggle(clip) : playWhenReady(load())"
      >
        <Icon :name="playing(clip) ? 'square' : 'play'" :size="16" />
      </button>
      <div>
        <div v-if="hint && !neighbor" class="role">
          {{ target ? t("evidence.candidate") : t("evidence.clue") }}
          <template v-if="row"> · {{ speakerLabel(row.speaker) }}</template>
          <template v-if="target && excerpt?.review">
            · {{ t("evidence.count", excerpt.review.count) }}</template
          >
          <template v-if="row && row.start !== original">
            ·
            {{
              localYmd(row.start) === localYmd(original)
                ? hhmmss(row.start)
                : stamp(row.start)
            }}
          </template>
        </div>
        <template v-if="neighbor && row"
          >{{ hhmmss(row.start) }} · {{ speakerLabel(row.speaker) }} ·
        </template>
        {{ row?.text || entry.quote }}
        <div v-if="clip && player.failed.has(clip.id)" class="bad">
          {{ t("transcriptRow.failed") }}
        </div>
      </div>
    </div>
    <div v-if="busy" class="muted">{{ t("speakers.loading") }}</div>
    <div v-else-if="missing || (hint && !excerpt?.candidate)" class="muted">
      {{
        hint
          ? t("evidence.noCandidate", { label: speakerLabel(hint.label) })
          : t("evidence.unavailable")
      }}
      <button class="btn-ghost" @click="load">{{ t("common.retry") }}</button>
    </div>
    <div v-else-if="lines.some((line) => line.row && !line.neighbor && !line.clip)" class="muted">
      {{ t("evidence.noClip") }}
    </div>
  </div>
</template>

<style scoped>
.excerpt {
  overflow-wrap: anywhere;
  font-size: var(--fs-sm);
  padding: var(--space-2) 0;
  border-bottom: 1px solid var(--line);
}
.meta,
.turn,
.listen {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
.meta {
  flex-wrap: wrap;
  color: var(--muted);
  font-variant-numeric: tabular-nums;
}
time {
  margin-right: auto;
}
.meta button,
.meta a {
  padding: 6px 2px;
}
.turn {
  padding: var(--space-1) 0;
}
.role {
  font-size: var(--fs-xs);
  color: var(--muted);
}
.target {
  background: var(--accent-soft);
  border-radius: var(--radius-sm);
  padding: var(--space-2);
}
.target .role {
  color: var(--accent);
  font-weight: 600;
}
.listen {
  justify-content: center;
  flex: 0 0 38px;
  min-height: 38px;
  padding: 0;
  border-radius: 50%;
}
.playing {
  border-color: var(--accent);
}
.neighbor {
  color: var(--fg-2);
  padding: var(--space-1) 0;
}
</style>
