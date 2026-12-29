<script setup lang="ts">
import { localStamp } from "../lib/time";
import { computed, ref, watch } from "vue";
import { t } from "../i18n";
import { convPath, get, post } from "../lib/api";
import { caption, type Identity } from "../lib/identity";
import { useMutation } from "../lib/mutation";
import { toast } from "../lib/toast";

interface Detail extends Identity {
  members: Identity[];
  conversations: { id: string; start: string }[];
  feedback: { id: number; at: string; action: string; details: { reason?: string } }[];
}

const props = defineProps<{ person?: Identity; directory: Identity[] }>();
const emit = defineEmits<{ saved: [name: string]; select: [name: string] }>();
const { busy, error, run } = useMutation();
const expanded = ref(false);
const display = ref("");
const nickname = ref("");
const role = ref("");
const target = ref("");
const reason = ref("");
const current = ref<Detail>();
const shown = ref(10);
const path = computed(() => "/api/people/" + encodeURIComponent(props.person?.id ?? ""));
const candidates = computed(() =>
  props.directory.filter((p) => !p.parent_id && p.id !== props.person?.root_id),
);
const parent = (p: Identity) => current.value?.members.find((m) => m.id === p.parent_id);
const joined = computed(() => current.value?.members.filter((p) => p.parent_id) ?? []);

function toggle() {
  expanded.value = !expanded.value;
  error.value = "";
  if (!expanded.value) return;
  display.value = props.person?.display_name ?? "";
  nickname.value = props.person?.nickname ?? "";
  role.value = props.person?.role ?? "";
  target.value = reason.value = "";
  current.value = undefined;
  shown.value = 10;
  if (props.person) void load();
}
async function load() {
  await run(async () => { current.value = await get<Detail>(path.value); });
}
// The parent keys this editor by id. Refresh the group after someone changes its membership.
watch(() => props.person?.root_id, () => {
  if (expanded.value && !busy.value) void load();
});
async function save() {
  await run(async () => {
    const result = await post<Identity>(props.person ? path.value : "/api/people",
      { display_name: display.value, nickname: nickname.value, role: role.value },
      props.person ? "PATCH" : "POST");
    expanded.value = false;
    toast(t("identity.saved"));
    emit("saved", result.name);
  });
}
async function group(edge?: Identity) {
  await run(async () => {
    const result = await post<Identity>(path.value + (edge ? "/split" : "/merge"),
      edge ? { feedback_id: edge.feedback_id } : { target_id: target.value, reason: reason.value });
    target.value = reason.value = "";
    current.value = undefined;
    emit("saved", props.person!.name);
    toast(t(edge ? "identity.separated" : "identity.merged"));
    current.value = await get<Detail>(path.value);
    if (!current.value.members.some((p) => p.id === result.id) && !edge) throw new Error(t("identity.reload"));
  });
}
</script>

<template>
  <div class="identity-editor">
    <button class="btn-ghost manage-person" :aria-expanded="expanded" :disabled="busy" @click="toggle">
      {{ t(person ? "identity.edit" : "identity.create") }}
    </button>
    <template v-if="expanded">
      <form class="fields" @submit.prevent="save">
        <label>{{ t("identity.display") }}<input v-model="display" required maxlength="20" /></label>
        <label>{{ t("identity.nick") }}<input v-model="nickname" maxlength="40" /></label>
        <label>{{ t("identity.role") }}<input v-model="role" maxlength="80" /></label>
        <p v-if="person">{{ t("identity.key", { name: person.name }) }}</p>
        <p v-else>{{ t("identity.different") }}</p>
        <button class="btn-primary" :disabled="busy || !display.trim()">
          {{ t(person ? "speakers.save" : "identity.create") }}
        </button>
      </form>
      <p v-if="error" role="alert">{{ error }}</p>
      <button v-if="person && !current && error" :disabled="busy" @click="load">{{ t("common.retry") }}</button>
      <template v-if="current">
        <section v-if="joined.length">
          <h3>{{ t("identity.members") }}</h3>
          <p>{{ t("identity.keep") }}</p>
          <div class="links">
            <button v-for="p in current.members" :key="p.id" :disabled="busy || p.id === person?.id"
              class="btn-ghost" @click="emit('select', p.name)">{{ caption(p) }}</button>
          </div>
          <div v-for="p in joined" :key="p.id" class="link">
            <span>{{ p.name }} → {{ parent(p)?.name }}</span>
            <button class="btn-ghost" :disabled="busy" @click="group(p)">{{ t("identity.split") }}</button>
          </div>
          <details v-if="current.conversations.length">
            <summary>{{ t("identity.recordings", { n: current.conversations.length }) }}</summary>
            <RouterLink v-for="c in current.conversations.slice(0, shown)" :key="c.id" :to="convPath(c.id)">
              {{ localStamp(c.start) }}
            </RouterLink>
            <button v-if="current.conversations.length > shown" @click="shown += 20">{{ t("identity.more") }}</button>
          </details>
        </section>
        <form v-if="!current.parent_id && candidates.length" class="fields" @submit.prevent="group()">
          <label>{{ t("identity.merge") }}
            <select v-model="target" required>
              <option disabled value="">{{ t("identity.choose") }}</option>
              <option v-for="p in candidates" :key="p.id" :value="p.id">{{ caption(p) }}</option>
            </select>
          </label>
          <template v-if="target">
            <p>{{ t("identity.keep") }}</p>
            <label>{{ t("identity.reason") }}<input v-model="reason" maxlength="500" /></label>
            <button :disabled="busy" class="btn-primary">{{ t("identity.confirm") }}</button>
          </template>
        </form>
        <details v-if="current.feedback.length">
          <summary>{{ t("identity.history") }}</summary>
          <p v-for="f in current.feedback" :key="f.id">
            {{ new Date(f.at).toLocaleString() }} · {{ t(`identity.event.${f.action}`) }}
            <span v-if="f.details.reason"> · {{ f.details.reason }}</span>
          </p>
        </details>
      </template>
    </template>
  </div>
</template>

<style scoped>
.identity-editor { padding: 0 var(--space-2); overflow-wrap: anywhere; overflow-y: auto; }
.manage-person { color: var(--accent); min-height: 42px; text-align: left; }
.fields, section, details { display: grid; gap: var(--space-2); padding: var(--space-2) 0; }
.fields { grid-template-columns: minmax(0, 1fr); }
label { font-size: var(--fs-sm); color: var(--muted); }
input, select { display: block; width: 100%; margin-top: 4px; padding: 8px; min-height: 42px; color: var(--fg); background: var(--bg); border: 0; border-radius: 8px; }
button, a { min-height: 40px; white-space: normal; }
.links, .link { display: flex; align-items: center; flex-wrap: wrap; gap: var(--space-2); }
.link { justify-content: space-between; }
details a { display: block; padding: 10px 0; }
summary { cursor: pointer; color: var(--accent); padding-block: 8px; }
p, h3 { margin: 0; line-height: 1.6; }
p { color: var(--muted); font-size: var(--fs-sm); }
[role="alert"] { color: var(--danger); }
</style>
