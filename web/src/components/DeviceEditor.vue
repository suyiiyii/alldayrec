<script setup lang="ts">
import { ref } from "vue";
import { t } from "../i18n";
import { editDevice, type RegisteredDevice } from "../lib/deviceRegistry";
import { toast } from "../lib/toast";

const props = defineProps<{ entry: RegisteredDevice; compact?: boolean }>();
const emit = defineEmits<{ saved: [entry: RegisteredDevice] }>();
const alias = ref(props.entry.alias);
const saving = ref(false);
async function save(archive: boolean) {
  if (saving.value) return;
  const device = props.entry;
  saving.value = true;
  try {
    const updated = await editDevice(
      device.id,
      archive ? device.alias : alias.value.trim(),
      archive ? !device.archived : device.archived,
    );
    if (props.entry.id !== device.id) return;
    alias.value = updated.alias;
    emit("saved", updated);
    toast(t("device.saved"));
  } catch (e) {
    toast(e instanceof Error ? e.message : String(e));
  } finally {
    saving.value = false;
  }
}
</script>

<template>
  <details class="card identity">
    <summary>
      <template v-if="compact">
        {{ entry.alias || entry.raw_device || t("import.unknown") }}
        <span class="muted"> · {{ entry.raw_device ? t("device.noRecordings") : t("device.history") }}</span>
      </template>
      <template v-else>{{ t("device.edit") }} · {{ entry.raw_device }}</template>
    </summary>
    <label>
      {{ t("device.alias") }}
      <input v-model="alias" maxlength="80" :placeholder="entry.raw_device || t('import.newDeviceName')" :disabled="saving" />
    </label>
    <p class="muted">{{ t("device.archiveHelp") }}</p>
    <button
      class="btn-primary"
      :disabled="saving || entry.alias === alias.trim() || (!entry.raw_device && !alias.trim())"
      @click="save(false)"
    >{{ t("device.save") }}</button>
    <button class="btn-ghost" :disabled="saving" @click="save(true)">
      {{ entry.archived ? t("device.restore") : t("device.archive") }}
    </button>
  </details>
</template>

<style scoped>
.identity {
  margin: 12px 0;
  font-size: var(--fs-sm);
}
.identity summary {
  cursor: pointer;
  overflow-wrap: anywhere;
}
.identity label {
  display: grid;
  gap: var(--space-1);
  margin-top: var(--space-3);
}
.identity input {
  width: 100%;
  min-height: 40px;
  padding: var(--space-2);
}
</style>
