<script setup lang="ts">
import { computed } from "vue";
import { convPath, hhmm, hhmmss, hitSegments, MOSTLY_MEDIA, type Conversation } from "../lib/api";
import { dayLabel } from "../lib/calendar";
import { t } from "../i18n";
import { labelText, speakerLabel, speakerList } from "../lib/speakers";
import SoundTags from "./SoundTags.vue";

// one conversation (or folded L2 Episode main card) in a list: a card on a time line down the left (a grey dot for L1,
// subtle accent dot + part/interruption pills for an Episode). Under search, matched sentences (c.hits) render below
// the card body with HH:MM:SS and highlight spans, each jumping straight to that sentence in the transcript.
const { c, dated = false } = defineProps<{ c: Conversation; dated?: boolean }>();
const isEp = computed(() => c.kind === "episode");
const media = computed(() => !isEp.value && (c.summary?.media_share ?? 0) >= MOSTLY_MEDIA);
const toPath = computed(() => convPath(c.id, c.kind));
const partCount = computed(() => c.member_count ?? c.member_ids?.length ?? 0);
const interruptCount = computed(() => c.interruption_count ?? 0);
const when = computed(() => {
  const start = c.start_local ?? c.start;
  return dated ? `${dayLabel(start.slice(0, 10))} ${hhmm(start)}` : hhmm(start);
});
</script>

<template>
  <div class="item">
    <span class="dot" :class="{ ep: isEp }" />
    <div v-if="c.hits?.length" class="card card-hits" :class="{ media, epCard: isEp }">
      <RouterLink class="card-main" :to="toPath">
        <div class="meta">
          <span>{{ media ? t("convItem.media") : "" }}{{ when }}</span> ·
          <span>{{ speakerList(c.participants || []) || "—" }}</span>
          <template v-if="isEp">
            <span class="ep-pill">{{ t("convItem.episodeParts", { n: partCount }, partCount) }}</span>
            <span v-if="interruptCount > 0" class="ep-pill warn">{{
              t("convItem.episodeInterruptions", { n: interruptCount }, interruptCount)
            }}</span>
          </template>
        </div>
        <div
          class="title"
          :class="{
            bad: c.summary?.status === 'failed',
            muted: c.summary?.status !== 'done' && c.summary?.status !== 'failed',
          }"
        >
          {{
            c.summary?.status === "done"
              ? c.summary.title || t("convItem.untitled")
              : c.summary?.status === "failed"
                ? t("api.summaryFailed")
                : t("api.summaryPending")
          }}
        </div>
        <div v-if="!media && c.summary?.summary" class="gist">
          {{ labelText(c.summary.summary, c.participants) }}
        </div>
        <SoundTags v-if="c.sounds" :s="c.sounds" />
      </RouterLink>
      <div class="hits">
        <RouterLink
          v-for="h in c.hits"
          :key="h.id + h.start"
          class="hit"
          :to="{ path: toPath, query: { tab: 'transcript', at: h.start } }"
        >
          <span class="hit-at">{{ hhmmss(h.start_local ?? h.start) }}</span>
          <span class="hit-body"
            ><span v-if="h.speaker" class="hit-who">{{ speakerLabel(h.speaker) }}：</span
            ><template v-for="(seg, i) in hitSegments(h.text, h.spans)" :key="i"
              ><mark v-if="seg.hit" class="hl">{{ seg.text }}</mark
              ><template v-else>{{ seg.text }}</template></template
            ></span
          >
        </RouterLink>
      </div>
    </div>
    <RouterLink v-else class="card" :class="{ media, epCard: isEp }" :to="toPath">
      <div class="meta">
        <span>{{ media ? t("convItem.media") : "" }}{{ when }}</span> ·
        <span>{{ speakerList(c.participants || []) || "—" }}</span>
        <template v-if="isEp">
          <span class="ep-pill">{{ t("convItem.episodeParts", { n: partCount }, partCount) }}</span>
          <span v-if="interruptCount > 0" class="ep-pill warn">{{
            t("convItem.episodeInterruptions", { n: interruptCount }, interruptCount)
          }}</span>
        </template>
      </div>
      <div
        class="title"
        :class="{
          bad: c.summary?.status === 'failed',
          muted: c.summary?.status !== 'done' && c.summary?.status !== 'failed',
        }"
      >
        {{
          c.summary?.status === "done"
            ? c.summary.title || t("convItem.untitled")
            : c.summary?.status === "failed"
              ? t("api.summaryFailed")
              : t("api.summaryPending")
        }}
      </div>
      <div v-if="!media && c.summary?.summary" class="gist">
        {{ labelText(c.summary.summary, c.participants) }}
      </div>
      <SoundTags v-if="c.sounds" :s="c.sounds" />
    </RouterLink>
    <details v-if="c.other_recordings?.length" class="recordings">
      <summary>{{ t("timeline.recordings", { n: 1 + c.other_recordings.length }) }}</summary>
      <RouterLink :to="toPath">{{ c.device || t("timeline.primary") }}</RouterLink>
      <RouterLink v-for="r in c.other_recordings" :key="r.id" :to="convPath(r.id)">{{ r.device }}</RouterLink>
    </details>
  </div>
</template>

<style scoped>
.recordings {
  color: var(--accent);
  font-size: var(--fs-sm);
  padding-inline: var(--space-3);
}
.recordings summary { padding-block: 8px; cursor: pointer; }
.recordings a {
  display: block;
  padding: 9px 0;
  border-top: 1px solid var(--line);
  overflow-wrap: anywhere;
}

/* the line runs through the gap to the next card; the dot sits level with the card's first line */
.item {
  position: relative;
  padding: 0 0 var(--space-3) 22px;
}
.item::before {
  content: "";
  position: absolute;
  left: 5px;
  top: 0;
  bottom: 0;
  width: 2px;
  background: var(--line);
}
.dot {
  position: absolute;
  left: 0;
  top: 20px;
  width: 12px;
  height: 12px;
  border-radius: 50%;
  background: var(--muted);
  box-shadow: 0 0 0 3px var(--bg);
}
.dot.ep {
  background: var(--accent);
}
.card {
  margin-bottom: 0;
}
.epCard {
  border-left: 3px solid var(--accent);
}
.card-hits {
  display: block;
}
.card-main {
  display: block;
  color: inherit;
}
/* mostly media: told apart by a quiet title (muted text keeps 4.9:1; a faded card did not) */
.media .title:not(.bad) {
  color: var(--muted);
  font-weight: 400;
}
.meta {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 4px 6px;
  font-size: var(--fs-xs);
  color: var(--muted);
  font-variant-numeric: tabular-nums;
}
/* a line breaks between the parts, never inside one (「等 3 / 人」) */
.meta span {
  white-space: nowrap;
}
.ep-pill {
  display: inline-flex;
  align-items: center;
  padding: 0 7px;
  min-height: 20px;
  border-radius: var(--radius-pill);
  background: var(--accent-soft);
  color: var(--accent);
  font-size: 11px;
  font-weight: 600;
}
.ep-pill.warn {
  background: var(--warn-soft);
  color: var(--warn);
}
.title {
  font-weight: 600;
  line-height: 1.4;
  margin: 2px 0;
}
.gist {
  font-size: var(--fs-sm);
  color: var(--fg-2);
}
.hits {
  margin-top: var(--space-2);
  padding-top: var(--space-2);
  border-top: 1px solid var(--line);
  display: flex;
  flex-direction: column;
  gap: 6px;
}
.hit {
  display: flex;
  align-items: baseline;
  gap: 8px;
  padding: 4px 6px;
  margin: 0 -6px;
  border-radius: var(--radius-sm);
  color: var(--fg-2);
  font-size: var(--fs-sm);
  line-height: 1.45;
  min-height: 32px;
}
.hit:hover,
.hit:active {
  background: var(--accent-soft);
}
.hit-at {
  flex: none;
  font-size: var(--fs-xs);
  color: var(--accent);
  font-variant-numeric: tabular-nums;
  font-weight: 500;
}
.hit-body {
  min-width: 0;
  overflow-wrap: anywhere;
}
.hit-who {
  color: var(--muted);
}
.hl {
  background: var(--warn-soft);
  color: var(--fg);
  border-radius: 3px;
  padding: 0 2px;
  font-weight: 600;
}
</style>
