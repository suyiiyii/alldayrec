<script setup lang="ts">
import { t } from "../i18n";
import Icon from "./Icon.vue";

// 问 AI's hint that ChatGPT, Claude and the like can read the recordings too: to 接入 AI, or closed for good
defineEmits<{ close: [] }>();
</script>

<template>
  <div class="tip">
    <RouterLink to="/connect#ai">
      <Icon name="link" :size="18" /><span>{{ t("timeline.ownAiTip") }}</span
      ><Icon name="chevron-right" :size="18" />
    </RouterLink>
    <button
      type="button"
      class="btn-ghost"
      :title="t('timeline.close')"
      :aria-label="t('timeline.close')"
      @click="$emit('close')"
    >
      <Icon name="x" :size="18" />
    </button>
  </div>
</template>

<style scoped>
.tip {
  display: flex;
  align-items: center;
  margin-bottom: var(--space-3);
  border-radius: var(--radius);
  background: var(--accent-soft);
  font-size: var(--fs-sm);
  line-height: 1.45;
}
.tip a {
  flex: 1;
  min-width: 0;
  display: flex;
  align-items: center;
  gap: var(--space-2);
  min-height: 44px;
  padding: var(--space-2) 0 var(--space-2) var(--space-3);
}
.tip a span {
  color: var(--fg);
}
.tip svg {
  flex: none;
}
.tip button {
  flex: none;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 44px;
  min-height: 44px;
  padding: 0;
  color: var(--muted);
}
</style>
