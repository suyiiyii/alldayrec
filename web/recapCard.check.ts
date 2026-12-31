// node --experimental-strip-types recapCard.check.ts: without an LLM recap the day's directory is the card's own
// title with its count, and with a recap the count stays in the recap header and the directory toggle drops it.
import assert from "node:assert/strict";
import { createServer } from "vite-plus";
import vue from "@vitejs/plugin-vue";
import { createSSRApp, type Component } from "vue";
import { renderToString } from "vue/server-renderer";
Object.defineProperty(globalThis, "localStorage", {
  value: { getItem: () => null, setItem() {}, removeItem() {} },
  configurable: true,
});
// lib/audio.ts (TranscriptRow's ▶) listens on both as it loads
for (const name of ["document", "window"])
  Object.defineProperty(globalThis, name, {
    value: { addEventListener() {} },
    configurable: true,
  });
Object.defineProperty(globalThis, "matchMedia", {
  value: () => ({ matches: true, addEventListener() {}, removeEventListener() {} }),
  configurable: true,
});
const server = await createServer({
  configFile: false,
  plugins: [vue()],
  server: { middlewareMode: true },
  define: {
    __VUE_I18N_FULL_INSTALL__: true,
    __VUE_I18N_LEGACY_API__: false,
    __INTLIFY_PROD_DEVTOOLS__: false,
  },
});
try {
  const { i18n, t } = await server.ssrLoadModule("/src/i18n.ts");
  const { shiftDay, today } = await server.ssrLoadModule("/src/lib/calendar.ts");
  const { default: RecapCard } = await server.ssrLoadModule("/src/components/RecapCard.vue");
  const render = async (component: Component, props: Record<string, unknown>) => {
    const app = createSSRApp(component, props);
    app.use(i18n);
    app.component("RouterLink", { props: ["to"], template: "<a><slot /></a>" });
    return await renderToString(app);
  };
  const date = shiftDay(today(), -1);
  const index = [
    { id: "c1", start: `${date}T09:00:00`, end: `${date}T09:10:00`, title: "Morning standup", participants: [], topics: [] },
    { id: "c2", start_local: `${date}T21:15:00+10:00`, start: `${date}T10:00:00`, end: `${date}T10:20:00`, title: "Design review", participants: [], topics: [] },
  ];
  const base = { date, conversations: index.length, headline: "", highlights: [], todos: [], people: [], index };
  for (const lang of ["zh", "en"]) {
    i18n.global.locale.value = lang;
    // no LLM recap yet: one card whose title is the directory and its count; no empty recap header
    const bare = (await render(RecapCard, { open: true, recap: base })).replace(/&#39;/g, "'");
    const indexTitle = t("recapCard.index", index.length);
    assert.ok(bare.includes(indexTitle), bare);
    assert.ok(!bare.includes(t("recapCard.yesterday")), bare);
    assert.ok(!bare.includes(t("calendar.convs", index.length)), bare);
    assert.equal(bare.split(indexTitle).length - 1, 1, "the day's count appears once");
    assert.ok(bare.includes("Morning standup") && bare.includes("Design review"), bare);
    assert.equal((bare.match(/<details/g) ?? []).length, 1, "no nested empty recap shell");
    assert.ok(bare.includes("21:15") && !bare.includes("10:00"), bare);
    assert.match(bare, /<details[^>]*\bopen\b/, bare);
    // what the day lacks: said under the card with either title, nothing when the server knows of none
    assert.ok(!bare.includes('class="missing"'), bare);
    for (const headline of ["", "Plan agreed"]) {
      const lacking = await render(RecapCard, {
        recap: { ...base, headline, missing: { mic_s: 1080, pending_s: 720, sending: true } },
      });
      assert.equal(lacking.split('class="missing"').length - 1, 1, lacking);
      assert.ok(lacking.includes("18") && lacking.includes("12") && lacking.includes(t("recapCard.missingSending")), lacking);
    }
    // with an LLM recap: the header keeps the count and the directory toggle is count-free
    const full = (
      await render(RecapCard, {
        open: true,
        recap: { ...base, headline: "A calm day", highlights: [{ text: "One point", conv: "c1" }] },
      })
    ).replace(/&#39;/g, "'");
    const header = `${t("recapCard.yesterday")} · ${t("calendar.convs", index.length)}`;
    assert.ok(full.includes(header), full);
    assert.ok(full.includes("21:15") && !full.includes("10:00"), full);
    assert.ok(full.includes(t("recapCard.dayIndex")), full);
    assert.ok(!full.includes(indexTitle), full);
    assert.equal(full.split(t("calendar.convs", index.length)).length - 1, 1, "conversation count once");
    assert.equal(full.split(t("recapCard.dayIndex")).length - 1, 1, "one directory toggle");
    assert.ok(full.includes("Morning standup") && full.includes("Design review"), full);
  }
  console.log("recapCard.check ok");
} finally {
  await server.close();
}
