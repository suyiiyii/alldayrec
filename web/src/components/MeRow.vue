<script setup lang="ts">
import Icon, { type IconName } from "./Icon.vue";

// One row of 我的: a page (to), one of the app's own pages (button), or a setting with its control in the slot
// (below: under the text)
const { to, button } = defineProps<{
  icon: IconName;
  title: string;
  sub?: string;
  to?: string;
  button?: boolean;
}>();
</script>

<template>
  <component
    :is="to ? 'RouterLink' : button ? 'button' : 'div'"
    class="row"
    :to="to"
    :type="button ? 'button' : undefined"
  >
    <Icon :name="icon" :size="22" class="lead" />
    <span class="text"
      ><b>{{ title }}</b
      ><span v-if="sub" class="muted">{{ sub }}</span
      ><slot name="below"
    /></span>
    <slot><Icon v-if="to || button" name="chevron-right" :size="18" class="muted" /></slot>
  </component>
</template>

<style scoped>
.row {
  display: flex;
  align-items: center;
  gap: var(--space-3);
  width: 100%;
  min-height: 56px;
  padding: var(--space-3) 0;
  border: 0;
  border-radius: 0;
  background: none;
  color: var(--fg);
  font-size: var(--fs-md);
  text-align: start;
}
.lead {
  color: var(--accent);
}
.text {
  flex: 1;
  min-width: 0;
  display: flex;
  flex-direction: column;
  line-height: 1.45;
  overflow-wrap: anywhere;
}
.text b {
  font-weight: 500;
}
.text .muted {
  font-size: var(--fs-sm);
}
</style>
