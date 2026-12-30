<script setup lang="ts">
import { computed } from "vue";
import { useRoute, useRouter } from "vue-router";
import { lang, t } from "../i18n";
import Icon, { type IconName } from "./Icon.vue";

// inApp: what the header shows inside the Android app, which has its own navigation (nothing: hidden)
defineProps<{ inApp?: boolean }>();

// four places, each owning the pages under it (a conversation, the calendar and the todos are 时间线's; devices,
// progress, connect are 我的); a phone shows 我的 as the fourth tab, a wide screen too. label: the page title's key
const TABS: { to: string; label: string; icon: IconName; under: RegExp }[] = [
  {
    to: "/",
    label: "title.timeline",
    icon: "list",
    under: /^\/($|conversations|c\/|episode\/|calendar|todos)/,
  },
  { to: "/live", label: "title.live", icon: "captions", under: /^\/live/ },
  { to: "/speakers", label: "title.people", icon: "users", under: /^\/(speakers|p\/)/ },
  { to: "/me", label: "title.me", icon: "user", under: /^\/(me|connect|progress|device\/|record)/ },
];
const route = useRoute();
const router = useRouter();
// inside the app a page under a tab (进度, a device, the calendar...) has no way back: the app hides this header's
// navigation and has no back key on iOS, so such a page gets a 返回 row (CSS shows it in the app only)
const under = computed(() => TABS.find((x) => x.under.test(route.path)));
const sub = computed(
  () => !!under.value && under.value.to !== "/speakers" && route.path !== under.value.to,
);
const back = () => (history.state?.back ? router.back() : router.push(under.value?.to ?? "/"));
// the online demo (src/demo.ts): one label on every page, next to the name (a phone: above the page), to the docs home
const DEMO = import.meta.env.MODE === "demo";
</script>

<template>
  <header :class="{ bare: !inApp }">
    <div class="bar" :class="{ people: under?.to === '/speakers' }">
      <h1>
        <RouterLink to="/"
          ><img src="../brand/mark.svg" alt="" width="24" height="24" />AllDayRec</RouterLink
        >
      </h1>
      <a v-if="DEMO" class="demo-tag" :href="lang() === 'en' ? '../en/' : '../'">{{
        t("common.demo")
      }}</a>
      <!-- a wide screen: 时间线 / 实时 / 人物 next to the name, 我的 apart on the right -->
      <nav class="nav-top">
        <RouterLink
          v-for="tab in TABS.slice(0, 3)"
          :key="tab.to"
          :to="tab.to"
          :replace="tab.to === '/speakers' && tab.under.test(route.path)"
          :class="{ on: tab.under.test(route.path) }"
          ><Icon :name="tab.icon" :size="18" />{{ t(tab.label) }}</RouterLink
        >
      </nav>
      <slot />
      <nav class="nav-top me">
        <RouterLink :to="TABS[3].to" :class="{ on: TABS[3].under.test(route.path) }"
          ><Icon :name="TABS[3].icon" :size="18" />{{ t(TABS[3].label) }}</RouterLink
        >
      </nav>
    </div>
  </header>
  <div v-if="sub" class="back-row">
    <button class="btn-ghost" @click="back">
      <Icon name="chevron-left" :size="20" />{{ t("common.back") }}
    </button>
    <span class="where">{{ route.meta.title ? t(route.meta.title as string) : "" }}</span>
  </div>
  <!-- a phone: the same four as tabs at the bottom -->
  <nav class="nav-tabs">
    <RouterLink
      v-for="tab in TABS"
      :key="tab.to"
      :to="tab.to"
      :replace="tab.to === '/speakers' && tab.under.test(route.path)"
      :class="{ on: tab.under.test(route.path) }"
      ><Icon :name="tab.icon" :size="22" />{{ t(tab.label) }}</RouterLink
    >
  </nav>
  <a v-if="DEMO" class="demo-tag phone" :href="lang() === 'en' ? '../en/' : '../'">{{
    t("common.demo")
  }}</a>
</template>

<style scoped>
.back-row {
  display: none; /* the app only, below */
  align-items: center;
  gap: var(--space-2);
  padding: 0 var(--space-2);
  min-height: 40px;
  background: var(--surface);
  border-bottom: 1px solid var(--line);
  position: sticky;
  top: 0;
  z-index: 2;
}
.back-row .where {
  font-size: var(--fs-sm);
  color: var(--muted);
}
:global(html.in-app:not(.native-title) .back-row) {
  display: flex;
}
header {
  position: sticky;
  top: 0;
  background: var(--surface);
  box-shadow: var(--shadow);
  border-bottom: 1px solid var(--line);
  z-index: 2;
  /* --lift: how far it goes up over the top edge, the live page's day picker out of sight (useHeaderFollow) */
  transform: translateY(calc(-1 * var(--lift, 0px)));
  will-change: transform;
}
.bar {
  max-width: 860px;
  margin: 0 auto;
  padding: 0 var(--space-4);
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  column-gap: var(--space-4);
}
.bar.people {
  max-width: 1160px;
}
h1 {
  font-size: var(--fs-lg);
  margin: 0;
  white-space: nowrap;
}
/* the mark and the name: one link to 时间线 */
h1 a {
  display: flex;
  align-items: center;
  gap: var(--space-2);
}
nav {
  display: flex;
  white-space: nowrap;
}
nav a {
  display: inline-flex;
  align-items: center;
  color: var(--muted);
}
nav a.on {
  color: var(--accent);
  font-weight: 600;
}
/* each link is as tall as a finger: 44 px */
.nav-top {
  font-size: var(--fs-sm);
}
.nav-top.me {
  margin-left: auto;
}
.nav-top a {
  gap: 6px;
  min-height: 44px;
  padding: 0 var(--space-2);
}
.nav-tabs {
  display: none;
}
.demo-tag {
  font-size: var(--fs-xs);
  color: var(--muted);
  border: 1px solid var(--line);
  border-radius: 999px;
  padding: 2px var(--space-2);
  white-space: nowrap;
}
.demo-tag.phone {
  display: none;
}
/* the logo costs the bar 32 px: below this width (the online demo's tag included) it would push 我的 to a 2nd row */
@media (max-width: 680px) {
  h1 img {
    display: none;
  }
}
/* a phone: no name bar (a page with nothing in the header has none), the tabs at the bottom over the safe area */
@media (max-width: 600px) {
  .bar {
    padding: 0 var(--space-3);
  }
  h1,
  .nav-top,
  .bar .demo-tag,
  header.bare {
    display: none;
  }
  /* in the page's flow, above its content (main's own side padding): nothing to cover, nothing covers it */
  .demo-tag.phone {
    display: block;
    width: fit-content;
    margin: var(--space-2) var(--space-3) 0;
  }
  .nav-tabs {
    display: flex;
    position: fixed;
    left: 0;
    right: 0;
    bottom: 0;
    z-index: 3;
    height: var(--tabbar); /* exactly what the page keeps clear: border and safe area inside */
    padding-bottom: env(safe-area-inset-bottom);
    background: var(--surface);
    border-top: 1px solid var(--line);
    font-size: var(--fs-xs);
  }
  .nav-tabs a {
    flex: 1;
    flex-direction: column;
    justify-content: center;
    gap: 2px;
    line-height: 1.2;
  }
}
/* inside the app its own bottom bar navigates; the app adds the class after the page loads (CSS, not a JS check).
   :global() takes the whole selector (it drops anything after it), so the names are unique */
:global(html.in-app .nav-top),
:global(html.in-app .nav-tabs),
:global(html.in-app header h1),
:global(html.in-app header.bare) {
  display: none;
}
</style>
