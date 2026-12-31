<script setup lang="ts">
import { onMounted, onUnmounted, ref } from "vue";
import { ApiError, get, post } from "../lib/api";
import { t } from "../i18n";

type PairRequest = { request_id: string; device_name: string; code: string; expires_in: number };
type Inbox = { enabled: boolean; requests: PairRequest[] };
const requests = ref<PairRequest[]>([]);
const busy = ref(false);
const note = ref("");
let timer: number | undefined;
let stopped = false;

async function refresh() {
  try {
    const inbox = await get<Inbox>("/api/pair/requests");
    requests.value = inbox.requests;
    if (!inbox.enabled) return;
  } catch (error) {
    if (requests.value.length) note.value = t("pair.unavailable");
    requests.value = [];
    if (error instanceof ApiError && error.status === 403) return;
  }
  if (!stopped) timer = window.setTimeout(refresh, 3000);
}

onMounted(refresh);
onUnmounted(() => {
  stopped = true;
  window.clearTimeout(timer);
});

async function decide(request: PairRequest, approve: boolean) {
  if (busy.value) return;
  busy.value = true;
  try {
    await post(`/api/pair/requests/${encodeURIComponent(request.request_id)}/${approve ? "approve" : "reject"}`, {
      code: request.code,
    });
    note.value = t(approve ? "pair.allowed" : "pair.denied");
  } catch {
    note.value = t("pair.unavailable");
  } finally {
    requests.value = requests.value.filter((p) => p.request_id !== request.request_id);
    busy.value = false;
  }
}
</script>

<template>
  <div aria-live="polite">
    <p v-if="note">{{ note }}</p>
    <section v-for="item in requests" :key="item.request_id" class="card">
      <h2>{{ t("pair.request") }}</h2>
      <p><bdi>{{ item.device_name }}</bdi></p>
      <strong>{{ item.code }}</strong>
      <p>{{ t("pair.compare", { seconds: item.expires_in }) }}</p>
      <div class="actions">
        <button class="btn" :disabled="busy" @click="decide(item, false)">{{ t("pair.reject") }}</button>
        <button class="btn btn-primary" :disabled="busy" @click="decide(item, true)">{{ t("pair.approve") }}</button>
      </div>
    </section>
  </div>
</template>

<style scoped>
section { margin-bottom: 16px; padding: 20px; border: 2px solid var(--accent); }
h2 { margin: 0 0 12px; font-size: var(--fs-lg); }
strong { font-size: 32px; letter-spacing: .14em; color: var(--accent); font-variant-numeric: tabular-nums; }
p { overflow-wrap: anywhere; line-height: 1.6; margin: 12px 0; }
.actions { display: flex; flex-wrap: wrap; gap: 12px; }
button { flex: auto; min-height: 44px; }
</style>
