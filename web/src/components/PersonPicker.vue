<script setup lang="ts">
import { computed, onUnmounted, ref } from "vue";
import { t } from "../i18n";
import { call } from "../lib/api";
import { caption, type Identity } from "../lib/identity";

const props = defineProps<{ exclude?: string | null; directory?: Identity[]; disabled?: boolean }>();
const emit = defineEmits<{ choose: [person: Identity] }>();
const people = ref<Identity[]>();
const selected = ref("");
const choices = computed(() => (props.directory ?? people.value ?? []).filter((p) => p.name !== props.exclude));
const chosen = computed(() => choices.value.find((p) => p.id === selected.value));
const controller = new AbortController();
onUnmounted(() => controller.abort());
if (!props.directory) {
  // Older servers and offline pages retain the existing label editor.
  void call<Identity[]>("/api/people", { signal: controller.signal })
    .then((rows) => { if (Array.isArray(rows)) people.value = rows; })
    .catch(() => {});
}
</script>
<template>
  <div v-if="choices.length" class="pick-person">
    <select v-model="selected" :aria-label="t('identity.choose')" :disabled="disabled">
      <option value="">{{ t("identity.choose") }}</option>
      <option v-for="p in choices" :key="p.id" :value="p.id">{{ caption(p) }}</option>
    </select>
    <button type="button" class="btn-ghost" :disabled="disabled || !chosen" @click="chosen && emit('choose', chosen)">
      {{ t("rowMenu.save") }}
    </button>
  </div>
</template>
<style scoped>
.pick-person { display: flex; gap: var(--space-2); align-items: center; margin-block: var(--space-2); }
select { flex: 1; min-width: 0; min-height: 42px; color: var(--fg); background: var(--bg); border: 0; padding: 8px; border-radius: 8px; }
</style>
