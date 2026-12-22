<script setup lang="ts">
import { computed } from "vue";
import { hhmm, hhmmss, hitSegments, MOSTLY_MEDIA, type Conversation } from "../lib/api";
import { dayLabel } from "../lib/calendar";
import { t } from "../i18n";
import { labelText, speakerLabel, speakerList } from "../lib/speakers";
import SoundTags from "./SoundTags.vue";

// one conversation in a list: a card on a time line down the left (a grey dot: person colours are for avatars). Slim:
// its start and its people, the title, the gist, its sound tags (SoundTags); the end, minutes, todos and tags are on
// the conversation page. Under search, matched sentences (c.hits) render below the card body with HH:MM:SS and
// highlight spans, each jumping straight to that sentence in the transcript.
const { c, dated = false } = defineProps<{ c: Conversation; dated?: boolean }>();
const media = computed(() => (c.summary?.media_share ?? 0) >= MOSTLY_MEDIA);
const when = computed(() =>
  dated ? `${dayLabel(c.start.slice(0, 10))} ${hhmm(c.start)}` : hhmm(c.start),
);
</script>

<template>
  <div class="item">
    <span class="dot" />
    <div v-if="c.hits?.length" class="card card-hits" :class="{ media }">
      <RouterLink class="card-main" :to="'/c/' + c.id">
        <div class="meta">
          <span>{{ media ? t("convItem.media") : "" }}{{ when }}</span> ·
          <span>{{ speakerList(c.participants || []) || "—" }}</span>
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
          :to="{ path: '/c/' + c.id, query: { tab: 'transcript', at: h.start } }"
        >
          <span class="hit-at">{{ hhmmss(h.start) }}</span>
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
    <RouterLink v-else class="card" :class="{ media }" :to="'/c/' + c.id">
      <div class="meta">
        <span>{{ media ? t("convItem.media") : "" }}{{ when }}</span> ·
        <span>{{ speakerList(c.participants || []) || "—" }}</span>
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
  </div>
</template>

<style scoped>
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
.card {
  margin-bottom: 0;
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
  font-size: var(--fs-xs);
  color: var(--muted);
  font-variant-numeric: tabular-nums;
}
/* a line breaks between the parts, never inside one (「等 3 / 人」) */
.meta span {
  white-space: nowrap;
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
