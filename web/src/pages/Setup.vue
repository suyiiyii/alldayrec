<script setup lang="ts">
import { onMounted, ref } from "vue";
import { t } from "../i18n";

const session = location.hash.slice(1);
history.replaceState(null, "", location.pathname);
const step = ref(1);
const value = ref("");
const saved = ref(false);
const busy = ref(false);
const error = ref("");

async function setup(path: string, body?: string) {
  const response = await fetch("/api/setup/" + path, {
    method: body === undefined ? "GET" : "POST",
    headers: { Authorization: "Bearer " + session },
    body,
    cache: "no-store",
    redirect: "error",
  });
  const result = await response.json();
  if (!response.ok) throw new Error(response.status === 401 ? "session" : result.detail);
  return result;
}

function showError(e: unknown) {
  const reason = e instanceof Error ? e.message : "";
  const message = ["session", "invalid", "limited", "auth_required"].includes(reason) ? reason : "unavailable";
  error.value = t(`setup.${message}`);
}

onMounted(async () => {
  try {
    saved.value = (await setup("status")).configured;
  } catch (e) {
    showError(e);
  }
});

async function submit() {
  if (busy.value) return;
  busy.value = true;
  error.value = "";
  try {
    if (step.value === 1) {
      await setup("key", value.value.trim());
      value.value = "";
      step.value = 2;
    } else {
      const { login_required } = await setup("lan", "allow");
      step.value = 3;
      if (login_required) {
        error.value = t("setup.login");
        return;
      }
      for (let i = 0; i < 180; i++) {
        await new Promise((resolve) => setTimeout(resolve, 1000));
        try {
          const health = await fetch("/api/health", { cache: "no-store", credentials: "omit" });
          const data = await health.json();
          if (data.ok && !data.setup) return location.replace("/connect");
        } catch {
          // The loopback listener closes while the models and server start.
        }
      }
      error.value = t("setup.slow");
    }
  } catch (e) {
    showError(e);
  } finally {
    busy.value = false;
  }
}
</script>

<template>
  <main class="wizard">
    <header><strong>AllDayRec</strong><span>{{ step }} / 3</span></header>
    <div class="track"><div :style="{ width: (step / 3) * 100 + '%' }"></div></div>
    <form class="card" @submit.prevent="submit">
      <template v-if="step === 1">
        <h1>{{ t("setup.start") }}</h1>
        <p>{{ t("setup.intro") }}</p>
        <label for="key">DashScope API Key</label>
        <input id="key" v-model="value" type="password" autocomplete="off" spellcheck="false"
          :placeholder="saved ? t('setup.saved') : t('setup.placeholder')" :disabled="busy" />
        <p class="muted">{{ t("setup.privacy") }}</p>
      </template>
      <template v-else-if="step === 2">
        <h1>{{ t("setup.network") }}</h1>
        <p class="ok">{{ t("setup.checked") }}</p>
        <p>{{ t("setup.http") }}</p>
        <p>{{ t("setup.sleep") }}</p>
        <p>{{ t("setup.away") }}</p>
      </template>
      <template v-else>
        <h1>{{ t("setup.wait") }}</h1>
        <p>{{ t("setup.models") }}</p>
      </template>
      <p v-if="error" role="alert">{{ error }}</p>
      <button v-if="step < 3" class="btn btn-primary" :disabled="busy || (step === 1 && !saved && !value.trim())">
        {{ t(busy ? "setup.busy" : step === 1 ? "setup.verify" : "setup.allow") }}
      </button>
    </form>
  </main>
</template>

<style scoped>
.wizard { max-width: 520px; margin: 10vh auto; padding: 0 20px; }
header { display: flex; justify-content: space-between; color: var(--accent); }
.track { height: 4px; margin: 14px 0 24px; background: var(--line); }
.track div { background: var(--accent); height: 100%; }
.card { padding: 24px; }
h1 { font-size: var(--fs-xl); margin: 0 0 12px; }
p { line-height: 1.65; color: var(--fg-2); margin: 12px 0; }
label { display: block; margin: 24px 0 8px; font-weight: 600; }
input { padding: 12px; border: 1px solid var(--line); border-radius: var(--radius-sm); color: var(--fg); background: var(--bg); }
input, button { width: 100%; font-size: var(--fs-md); box-sizing: border-box; }
button { margin-top: 12px; min-height: 46px; }
.muted { font-size: var(--fs-sm); }
.ok { color: var(--ok); }
[role="alert"] { color: var(--err); }
</style>
