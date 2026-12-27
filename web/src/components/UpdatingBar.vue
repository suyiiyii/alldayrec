<script setup lang="ts">
import { t } from "../i18n";

defineProps<{ active: boolean }>();
</script>

<template>
  <div v-if="active" class="updating-bar" role="status" aria-live="polite">
    <span class="track" aria-hidden="true"><span class="runner" /></span>
    <span class="label">{{ t("common.updating") }}</span>
  </div>
</template>

<style scoped>
.updating-bar {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  margin: 0 0 var(--space-2);
  color: var(--muted);
  font-size: var(--fs-xs);
  line-height: 1.2;
}
.track {
  position: relative;
  flex: 1;
  height: 2px;
  border-radius: var(--radius-pill);
  background: var(--line);
  overflow: hidden;
}
.runner {
  position: absolute;
  inset: 0 auto 0 0;
  width: 38%;
  border-radius: var(--radius-pill);
  background: var(--accent);
  animation: updating-slide 1.1s ease-in-out infinite;
}
.label {
  flex: none;
  white-space: nowrap;
}
@keyframes updating-slide {
  0% {
    transform: translateX(-110%);
  }
  100% {
    transform: translateX(280%);
  }
}
@media (prefers-reduced-motion: reduce) {
  .runner {
    width: 50%;
    animation: none;
  }
}
</style>
