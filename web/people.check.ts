// Click through the two People pages with synthetic speakers and evidence. No browser or recordings needed.
import assert from "node:assert/strict";
import { createServer } from "vite-plus";
import { h } from "vue";
import { compilePage, node, renderer, text, type Node } from "./checkPage.ts";

const server = await createServer({
  configFile: false,
  server: { middlewareMode: true },
  plugins: [
    {
      name: "people-pages",
      transform(source, id) {
        if (!id.endsWith(".vue")) return;
        if (/\/(Speakers|Person|SpeechExcerpt|NameCheck)\.vue$/.test(id))
          return compilePage(source, id);
        return "export default { render: () => null }";
      },
    },
  ],
});
const ui = (n: Node, tag: string): Node[] => [
  ...(n.tag === tag ? [n] : []),
  ...n.children.flatMap((c) => ui(c, tag)),
];
const button = (root: Node, words: string) => {
  const found = ui(root, "button").find((n) => text(n).includes(words));
  assert.ok(found, "No button: " + words);
  return found;
};
const flush = () => new Promise<void>((resolve) => setImmediate(resolve));
async function click(n: Node) {
  assert.ok(!n.props.disabled, text(n));
  n.props.onClick();
  await flush();
}
async function mount(page: string, props?: Record<string, string>) {
  const { default: Page } = await server.ssrLoadModule("/src/pages/" + page + ".vue");
  const root = node("root");
  const app = renderer.createApp(Page, props);
  app.component("RouterLink", {
    props: ["to"],
    setup:
      (props, { slots }) =>
      () =>
        h("a", { href: props.to }, slots.default?.()),
  });
  app.mount(root);
  await flush();
  return { root, app };
}

const name = "Example #2",
  encoded = encodeURIComponent(name),
  at = "2026-01-01T09:00:00";
const sample = (conv: string) => ({
  conv,
  label: "S1",
  clip: "demo.ogg",
  clip_text: "clip-" + conv,
  points: ["sample point"],
  start: at,
});
const group = {
  last: at,
  speech_s: 90,
  count: 4,
  samples: [sample("base")],
  co: ["Speaker Z"],
  called: [{ name: "Alias", n: 2 }],
  suggested: [],
};
const cards = [
  {
    ...group,
    id: name,
    name,
    suggested: Array.from({ length: 20 }, (_, i) => ({
      ...group,
      id: "s" + i,
      samples: [sample("s" + i)],
      score: 0.8,
    })),
  },
  { ...group, id: "self", name: "我" },
  { ...group, id: "anonymous", name: null },
];
const pair = ["one", "two"].map((conv) => ({ conv, at, label: "S1", quote: name, kind: "self" }));
const evidence = ["e1", "e2"].map((id) => ({ id, name, pair }));
const profile = {
  who: "Profile summary",
  at,
  inputs: { conversations: 1, mentions: 0 },
  facts: [{ text: "An example", src: [{ id: "line", conv: "one", start: at, at }] }],
  mentions: [],
  recent: [],
  open: [],
};
const calls: string[] = [];
const writes: string[] = [];
let memberRequest: AbortSignal | undefined;
let answerCheck: (response: Response) => void;
let submitted: { name: string; check: boolean };
Object.assign(globalThis, {
  window: { addEventListener() {}, setTimeout() {} },
  document: { addEventListener() {} },
  Document: class {},
  ShadowRoot: class {},
  Audio: class {
    async play() {}
    pause() {}
  },
});
globalThis.fetch = async (input, init) => {
  const url = String(input);
  calls.push(url);
  if (init?.method === "POST") writes.push(url);
  if (url === "/api/speakers") return Response.json({ cards, evidence, others: 0 });
  if (url === "/api/speakers/name") {
    submitted = JSON.parse(String(init?.body));
    return new Promise<Response>((resolve) => {
      answerCheck = resolve;
    });
  }
  if (url === "/api/names") return Response.json([]);
  if (url.startsWith("/api/conversation/"))
    return Response.json({
      id: url.split("/").pop(),
      device: "mock",
      rows: [
        {
          id: "line",
          text: name,
          speaker: "S1",
          start: at,
          end: "2026-01-01T09:00:01",
        },
      ],
    });
  if (url === "/api/speakers/" + encoded) {
    memberRequest = init!.signal!;
    return new Promise((_, reject) =>
      init!.signal!.addEventListener("abort", () => reject(Error("closed"))),
    );
  }
  if (url === "/api/person/" + encoded)
    return Response.json({
      name,
      count: 1,
      first: at,
      last: at,
      tags: [],
      aliases: [],
      with: [],
      mine: [],
      theirs: [],
      speech: [{ conv: "one", at, quote: "Example" }],
      conversations: [],
      profile: null,
    });
  if (url === "/api/person/" + encoded + "/profile") return Response.json(profile);
  throw Error("Unexpected request: " + url);
};
try {
  const { i18n, t } = await server.ssrLoadModule("/src/i18n.ts");
  const { player } = await server.ssrLoadModule("/src/lib/audio.ts");
  for (const lang of ["zh", "en"]) {
    i18n.global.locale.value = lang;
    calls.length = writes.length = 0;
    const { root, app } = await mount("Speakers");
    const [review, named, me, anon] = ui(root, "section");
    assert.deepEqual(calls, ["/api/speakers", "/api/names"]);
    assert.deepEqual(
      ui(root, "a").map((a) => a.props.href),
      ["/p/" + encoded],
    );
    assert.match(text(named), lang === "zh" ? /人物侧写/ : /Profile/);
    assert.doesNotMatch(text(root), /clip-|Alias|Speaker Z|sample point/);
    const manage = button(named, t("speakers.manage"));
    assert.equal(manage.props["aria-expanded"], false);
    assert.ok(text(manage).includes("20"));
    await click(manage);
    assert.ok(text(named).includes("Alias"));
    assert.ok(text(named).includes("clip-base"));
    const choices = ui(named, "button").filter((b) => text(b).includes(t("speaker.veryLike")));
    assert.equal(choices.length, 20);
    assert.doesNotMatch(text(named), /clip-s/);
    await click(choices[0]);
    await click(button(named, "clip-s0"));
    assert.ok(player.playing);
    await click(choices[1]);
    assert.equal(player.playing, "");
    assert.match(text(named), /clip-s1/);
    assert.doesNotMatch(text(named), /clip-s0/);
    assert.equal(calls.length, 2, "opening clips and suggestions stays local");
    await click(button(named, t("speakers.list", { n: 4 })));
    await click(button(named, t("speakers.rename")));
    await click(button(named, "clip-base"));
    await click(manage);
    assert.equal(player.playing, "");
    assert.ok(memberRequest?.aborted);
    assert.equal(ui(named, "input").length, 1, "the active edit remains visible");
    await click(button(named, t("speakers.cancel")));
    assert.equal(ui(named, "input").length, 0);
    await click(button(me, t("speakers.manage")));
    assert.ok(!text(me).includes(t("speakers.asAlias")));
    await click(button(anon, t("speakers.manage")));
    assert.ok(text(anon).includes(t("speaker.isMe")));

    const fold = ui(review, "button")[0];
    assert.equal(fold.props["aria-expanded"], false);
    assert.ok(text(fold).includes("2"));
    await click(fold);
    assert.equal(calls.filter((u) => u.startsWith("/api/conversation/")).length, 2);
    await click(button(review, t("evidence.yes")));
    await click(button(review, t("speakers.cancel")));
    await click(button(review, t("evidence.yes")));
    await click(fold);
    await click(fold);
    assert.ok(!text(review).includes(t("evidence.confirm")));
    await click(button(review, t("evidence.later")));
    assert.ok(text(fold).includes("1"));
    assert.deepEqual(writes, []);

    // A late name check on one card must not replace the editor or confirmation on another.
    const type = (card: Node, value: string) =>
      ui(card, "input")[0].props["onUpdate:modelValue"](value);
    await click(manage);
    await click(button(named, t("speakers.rename")));
    type(named, "First");
    await click(button(named, t("speakers.save")));
    const first = answerCheck;
    await click(button(anon, t("speakers.giveName")));
    type(anon, "Second");
    await click(button(anon, t("speakers.save")));
    const check = (name: string) =>
      Response.json({
        check: { same: { name, free: name + " 2", convs: 1, alike: null }, like: [] },
      });
    answerCheck(check("Second"));
    await flush();
    first(check("First"));
    await flush();
    assert.ok(!text(named).includes(t("nameCheck.other")));
    await click(button(anon, t("nameCheck.other")));
    type(anon, "Third");
    await click(button(anon, t("speakers.save")));
    assert.equal(submitted.name, "Third");
    assert.equal(submitted.check, true);
    type(anon, "Fourth");
    answerCheck(check("Third"));
    await flush();
    assert.ok(!text(anon).includes(t("nameCheck.other")));
    app.unmount();

    writes.length = 0;
    const person = await mount("Person", { name });
    const [, summary, recent] = ui(person.root, "section");
    assert.ok(text(summary).includes(t("person.profile")));
    assert.ok(text(recent).includes(t("evidence.recent")));
    assert.deepEqual(writes, []);
    await click(button(summary, t("person.make")));
    assert.deepEqual(writes, ["/api/person/" + encoded + "/profile"]);
    assert.ok(text(summary).includes(t("person.update")));
    assert.equal(ui(summary, "a")[0].props.href, "/c/one#" + encodeURIComponent(at));
    person.app.unmount();
  }
  console.log("people pages ok: folded clips, evidence, profiles, zh/en");
} finally {
  await server.close();
}
