// Exercise People through the directory and real query navigation, with synthetic speakers and evidence.
import assert from "node:assert/strict";
import { createServer } from "vite-plus";
import { createMemoryHistory, createRouter } from "vue-router";
import { compilePage, node, renderer, text, type Node } from "./checkPage.ts";

const server = await createServer({
  configFile: false,
  server: { middlewareMode: true },
  plugins: [
    {
      name: "people-pages",
      transform(source, id) {
        if (!id.endsWith(".vue")) return;
        if (/\/(Speakers|Person|PersonEditor|PersonPicker|VoiceGroup|SpeechExcerpt|NameCheck|TodoMarks)\.vue$/.test(id))
          return compilePage(source, id);
        return "export default { render: () => null }";
      },
    },
  ],
});
function ui(n: Node, selector: string): Node[] {
  const matches = selector.startsWith(".")
    ? n.props.class?.split(" ").includes(selector.slice(1))
    : selector.startsWith("#")
      ? n.props.id === selector.slice(1)
      : n.tag === selector;
  return [...(matches ? [n] : []), ...n.children.flatMap((c) => ui(c, selector))];
}
function find(root: Node, selector: string, words = "") {
  const found = ui(root, selector).find((n) => text(n).includes(words));
  assert.ok(found, `Missing ${selector} ${words}`);
  return found;
}
const button = (root: Node, words: string) => find(root, "button", words);
const flush = () => new Promise<void>((resolve) => setImmediate(resolve));
async function click(n: Node) {
  assert.ok(!n.props.disabled, text(n));
  n.props.onClick();
  await flush();
}
async function type(root: Node, value: string, kind?: string) {
  const input = ui(root, "input").find((n) => !kind || n.props.type === kind);
  assert.ok(input, "Missing input " + kind);
  input.props["onUpdate:modelValue"](value);
  await flush();
}
async function mount(path = "/speakers") {
  const { default: Page } = await server.ssrLoadModule("/src/pages/Speakers.vue");
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [{ path: "/:pathMatch(.*)*", component: Page }],
  });
  await router.push(path);
  const root = node("root");
  const app = renderer.createApp(Page).use(router);
  app.mount(root);
  await flush();
  return { root, app, router };
}

const name = "Example #2",
  other = "Other",
  encoded = encodeURIComponent(name),
  person = "/api/person/" + encoded,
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
const details = {
  name,
  count: 2,
  first: at,
  last: "2026-01-02T09:00:00",
  tags: [],
  aliases: [],
  with: [other],
  mine: [{ id: "one:todo", text: "Send slides", conversation: "one", at }],
  theirs: [
    { id: "two:todo", text: "Read agenda", revised: true, conversation: "two", at: null },
    { id: "two:deck", text: "Share deck", conversation: "two", at: null },
  ],
  speech: [{ conv: "recent", at, quote: "Recent quote" }],
  conversations: [
    { id: "two", start: "2026-01-02T09:00:00", title: "Review", points: [], participants: [name] },
    {
      id: "one",
      start: at,
      title: "Agenda",
      points: ["Budget"],
      summary: "Forecast",
      participants: [name],
    },
  ],
  profile: null,
};
const calls: string[] = [];
const writes: string[] = [];
const todoMarks: { url: string; method?: string; body?: unknown }[] = [];
const unexpected: string[] = [];
let wide = false;
let changed = false;
let deferSuggestion = false;
const mixed = () =>
  Response.json({
    mixed: true,
    halves: ["one", "two"].map((conv) => ({
      voices: [conv + "|S1"],
      count: 1,
      speech_s: 45,
      samples: [sample(conv)],
    })),
  });
let memberRequest: AbortSignal | undefined;
let answerCheck!: (response: Response) => void;
let answerOther!: (response: Response) => void;
let submitted!: {
  name: string;
  group?: string;
  check?: boolean;
  alias?: string;
  suggestion?: string;
};
Object.assign(globalThis, {
  window: {
    addEventListener() {},
    removeEventListener() {},
    scrollTo() {},
    history: { state: { back: "/speakers" } },
    matchMedia: () => ({ matches: wide, addEventListener() {}, removeEventListener() {} }),
    setTimeout() {},
  },
  document: { addEventListener() {} },
  addEventListener() {},
  removeEventListener() {},
  Document: class {},
  ShadowRoot: class {},
  Audio: class {
    async play() {}
    pause() {}
  },
});
let blankDirectory = false;
const homonyms = ["Coach", "Designer"].map((role, i) => ({
  id: "person-" + i, name: i ? "Sam #2" : "Sam", display_name: "Sam", nickname: "", role,
  parent_id: i ? "person-0" : null, root_id: "person-0", feedback_id: i ? 7 : null,
}));
globalThis.fetch = async (input, init) => {
  assert.ok(typeof input === "string");
  const url = input;
  calls.push(url);
  if (url === "/api/todos/marks" || (url.startsWith("/api/todos/") && url.endsWith("/mark"))) {
    const body = init?.body ? JSON.parse(String(init.body)) : undefined;
    todoMarks.push({ url, method: init?.method, body });
    return Response.json({ id: decodeURIComponent(url.split("/")[3]), mark: body?.mark ?? null });
  }
  if (init?.method === "POST") {
    writes.push(url);
    assert.ok(typeof init.body === "string" || !init.body);
    submitted = JSON.parse(init.body || "{}");
  }
  if (blankDirectory && url === "/api/speakers") return Response.json({ cards: [], identities: homonyms, others: 0 });
  if (blankDirectory && url === "/api/names") return Response.json([]);
  if (blankDirectory && url === "/api/people/person-1") return Response.json({
    ...homonyms[1], members: homonyms, conversations: [], feedback: [],
  });
  if (url === "/api/speakers") return Response.json({ cards, evidence, others: 1 });
  if (url === "/api/speakers?others=1")
    return Response.json({ cards: [{ ...group, id: "quiet", name: null }], others: 0 });
  if (url === "/api/speakers/name") {
    if (submitted.suggestion && !deferSuggestion) return Response.json({ renamed: 1, undo: null });
    return new Promise<Response>((resolve) => {
      answerCheck = resolve;
    });
  }
  if (url === "/api/names") return Response.json([name, other, "我"]);
  if (url === "/api/aliases") return Response.json({ [submitted.alias!]: submitted.name });
  if (url.startsWith("/api/conversation/")) {
    const recent = url.endsWith("/recent");
    return Response.json({
      id: url.split("/").pop(),
      device: "mock",
      rows: [
        {
          id: changed ? "revised" : "line",
          text: recent ? "Recent quote" : name,
          speaker: recent ? name : "S1",
          start: at,
          end: "2026-01-01T09:00:01",
        },
      ],
    });
  }
  if (url === "/api/speakers/" + encoded) {
    memberRequest = init!.signal!;
    return new Promise((_, reject) =>
      init!.signal!.addEventListener("abort", () => reject(Error("closed"))),
    );
  }
  if (url === person) return Response.json(details);
  if (url === person + "/profile") return Response.json(profile);
  if (url === person + "/speech?through=2025-12-31") return Response.json([]);
  if (url === "/api/person/" + other)
    return new Promise<Response>((resolve) => {
      answerOther = resolve;
    });
  unexpected.push(url);
  throw Error("Unexpected request: " + url);
};
try {
  const { i18n, t } = await server.ssrLoadModule("/src/i18n.ts");
  const { player } = await server.ssrLoadModule("/src/lib/audio.ts");
  const { toasted } = await server.ssrLoadModule("/src/lib/toast.ts");
  for (const lang of ["zh", "en"]) {
    i18n.global.locale.value = lang;
    calls.length = writes.length = todoMarks.length = 0;
    const { root, app, router } = await mount();
    const query = () => router.currentRoute.value.query;
    const tab = (key: string) => find(root, "#person-tab-" + key);
    const select = async (key: string) => {
      await click(tab(key));
      assert.equal(tab(key).props["aria-selected"], true);
      assert.equal(find(root, "#person-panel").props["aria-labelledby"], tab(key).props.id);
      assert.equal(query().tab, key === "overview" ? undefined : key);
    };
    const contacts = () => ui(root, ".contact").map((c) => text(find(c, ".label")).trim());
    const directory = find(root, ".directory");
    assert.deepEqual(contacts(), [name, other], "deduplicate by name and exclude Me");
    await type(directory, "EXAMPLE", "search");
    assert.deepEqual(contacts(), [name]);
    assert.deepEqual(calls, ["/api/speakers", "/api/names"]);
    await click(find(root, ".contact", name));
    assert.equal(directory.props.hidden, true);
    assert.equal(router.currentRoute.value.path, "/speakers");
    assert.deepEqual(query(), { person: name });
    assert.equal(tab("overview").props["aria-selected"], true);
    assert.deepEqual(calls, ["/api/speakers", "/api/names", person]);
    assert.doesNotMatch(text(root), /clip-|Alias|Speaker Z|sample point/);

    // Opening a person neither generates a profile nor loads audio or transcripts.
    const summary = find(root, ".profile");
    const recent = find(root, ".recent");
    assert.ok(text(summary).includes(t("person.profileHint")));
    assert.ok(text(recent).includes(t("evidence.recent")));
    assert.deepEqual(writes, []);
    await click(button(summary, t("person.make")));
    assert.deepEqual(writes, [person + "/profile"]);
    assert.ok(text(summary).includes(t("person.update")));
    const source = "/c/one#" + encodeURIComponent(at);
    assert.equal(find(summary, ".src").props.href, source);
    writes.length = 0;
    await click(find(recent, ".listen"));
    assert.equal(calls.at(-1), "/api/conversation/recent");
    assert.ok(player.playing);
    await type(recent, "2025-12-31", "date");
    assert.equal(calls.at(-1), person + "/speech?through=2025-12-31");
    assert.ok(text(recent).includes(t("evidence.none")));
    assert.equal(player.playing, "");

    const before = calls.length;
    await select("conversations");
    const titles = () => ui(root, ".conv").map((c) => find(c, ".title").props.href);
    assert.deepEqual(titles(), ["/c/two", "/c/one"]);
    const chats = find(root, ".conversations");
    for (const term of ["agenda", "budget", "forecast"]) {
      await type(chats, term, "search");
      assert.deepEqual(titles(), ["/c/one"]);
      assert.ok(text(chats).toLowerCase().includes(term));
    }
    await type(chats, "2026-01-02", "date");
    assert.deepEqual(titles(), []);
    await type(chats, "", "search");
    assert.deepEqual(titles(), ["/c/two"]);
    await select("todos");
    const tabTodos = find(root, "#person-tab-todos");
    const countOf = (n: Node) => text(find(n, ".count")).trim();
    assert.equal(countOf(tabTodos), "3", "the tab counts open todos");
    assert.equal(countOf(find(root, "#theirs", "Read agenda")), "2", "the group counts open todos");
    assert.equal(find(find(root, "#mine", "Send slides"), ".from").props.href, source);
    const theirs = find(root, "#theirs", "Read agenda");
    assert.equal(find(theirs, ".from").props.href, "/c/two");
    await select("voice");
    assert.ok(text(find(root, ".speaker")).includes("clip-base"));
    assert.equal(calls.length, before, "switching tabs and filtering use the loaded data");
    await select("todos");
    const marked = find(find(root, "#theirs"), ".todo", "Read agenda");
    assert.ok(text(marked).includes(t("common.revised")), "identify a correction separately from its source");
    assert.equal(ui(marked, ".marks").length, 1, "a todo on the person page carries its 完成 / 不对 marks");
    await click(button(marked, t("todoMarks.notTodo")));
    await flush();
    await flush();
    assert.deepEqual(todoMarks, [{ url: "/api/todos/two%3Atodo/mark", method: "PUT", body: { mark: "wrong" } }]);
    assert.equal(countOf(tabTodos), "2", "标不对后 tab 计数减少");
    assert.equal(countOf(find(root, "#theirs", "Share deck")), "1", "标不对后分组计数减少");
    assert.doesNotMatch(text(find(root, "#theirs")), /Read agenda/, "marked 不对, the todo leaves the person page at once");
    assert.equal(find(root, "#mine", "Send slides").props.id, "mine", "the other list stays");
    assert.equal(typeof toasted.undo, "function");
    toasted.undo!();
    await flush();
    await flush();
    assert.deepEqual(todoMarks[1], {
      url: "/api/todos/marks", method: "POST", body: { ids: ["two:todo"], mark: null, if_mark: "wrong" },
    });
    assert.equal(countOf(tabTodos), "3", "撤销后 tab 计数恢复");
    assert.equal(countOf(find(root, "#theirs", "Read agenda")), "2", "撤销后分组计数恢复");
    assert.equal(find(root, "#theirs", "Read agenda").props.id, "theirs", "撤销 brings it back");
    const undone = find(find(root, "#theirs"), ".todo", "Read agenda");
    await click(find(undone, ".check"));
    await flush();
    await flush();
    assert.equal(todoMarks[2]?.url, "/api/todos/two%3Atodo/mark");
    assert.equal(todoMarks[2]?.method, "PUT");
    assert.deepEqual(todoMarks[2]?.body, { mark: "done" });
    assert.equal(countOf(tabTodos), "2", "完成后 tab 计数减少");
    assert.equal(countOf(find(root, "#theirs", "Share deck")), "1", "完成后分组计数减少");
    assert.doesNotMatch(text(find(root, "#theirs")), /Read agenda/, "marked 完成, the todo leaves the person page at once");
    assert.equal(toasted.msg, t("todoMarks.doneToast"));
    assert.equal(typeof toasted.undo, "function");
    toasted.undo!();
    await flush();
    await flush();
    assert.deepEqual(todoMarks[3], {
      url: "/api/todos/marks", method: "POST", body: { ids: ["two:todo"], mark: null, if_mark: "done" },
    });
    assert.equal(countOf(tabTodos), "3", "完成后撤销恢复 tab 计数");
    assert.equal(countOf(find(root, "#theirs", "Read agenda")), "2", "完成后撤销恢复分组计数");
    assert.equal(find(root, "#theirs", "Read agenda").props.id, "theirs", "完成后撤销 brings it back");
    await select("voice");
    const aliases = find(root, ".aliases");
    assert.match(text(aliases), /Alias/);
    assert.ok(!aliases.props.open);
    assert.doesNotMatch(text(find(root, ".speaker")), /Alias|Speaker Z|sample point/);
    await type(aliases, "Nickname");
    assert.deepEqual(writes, []);
    assert.equal(find(aliases, ".add-alias").props.type, "submit");
    find(aliases, "form").props.onSubmit({ preventDefault() {} });
    await flush();
    assert.deepEqual(submitted, { name, alias: "Nickname" });
    assert.match(text(aliases), /Nickname/);
    await click(find(aliases, ".x"));
    assert.deepEqual(submitted, { name: "", alias: "Nickname" });
    assert.doesNotMatch(text(aliases), /Nickname/);
    assert.deepEqual(writes, ["/api/aliases", "/api/aliases"]);
    writes.length = 0;
    await click(button(find(root, ".speaker"), "clip-base"));
    await click(find(root, ".back-people"));
    assert.equal(player.playing, "");
    assert.deepEqual(query(), {});
    assert.equal(directory.props.hidden, false);
    assert.deepEqual(contacts(), [name], "back keeps the directory search");

    await click(find(root, ".organize"));
    assert.deepEqual(query(), { voices: "1" });
    const manage = find(find(find(root, ".voice-inbox"), ".speaker", name), ".manage");
    assert.equal(manage.props["aria-expanded"], undefined);
    assert.ok(text(manage).includes("20"));
    assert.doesNotMatch(text(find(root, ".voice-inbox")), /clip-|Alias|Speaker Z|sample point/);
    window.history.state.back = "/speakers?voices=1";
    await click(manage);
    assert.deepEqual(query(), { person: name, tab: "voice" }, "one editor for named voices");
    const named = find(root, ".speaker");
    assert.ok(text(named).includes("clip-base"));
    assert.equal(find(named, ".option").props["aria-expanded"], false);
    const collapsed = calls.length;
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
    assert.equal(calls.length, collapsed, "opening clips and suggestions stays local");
    await click(button(named, t("speakers.list")));
    await click(find(find(named, ".more-actions"), "button"));
    assert.equal(memberRequest?.aborted, false);
    await click(button(find(named, ".actions"), t("speakers.rename")));
    await click(button(named, t("speakers.cancel")));
    assert.equal(ui(named, "input").length, 0);
    // A similarity result must not open a confirmation after switching to another candidate.
    deferSuggestion = true;
    await click(button(named, t("speakers.isThem", { name })));
    await click(choices[0]);
    answerCheck(mixed());
    await flush();
    assert.equal(ui(named, ".mixed").length, 0);
    assert.deepEqual(writes, ["/api/speakers/name"]);
    deferSuggestion = false;
    writes.length = 0;
    await click(button(named, "clip-base"));
    await click(find(root, ".back-people"));
    window.history.state.back = "/speakers";
    assert.equal(player.playing, "");
    assert.ok(memberRequest?.aborted);
    assert.deepEqual(query(), { voices: "1" });
    const inbox = find(root, ".voice-inbox");
    const me = find(inbox, ".speaker", t("speaker.me"));
    const anon = find(inbox, ".speaker", t("speakers.voice", { n: 1 }));
    await click(find(me, ".manage"));
    assert.ok(!text(me).includes(t("speakers.asAlias")));
    await click(find(anon, ".manage"));
    assert.ok(text(anon).includes(t("speaker.isMe")));
    assert.equal(find(me, ".manage").props["aria-expanded"], false);
    assert.ok(!calls.includes("/api/speakers?others=1"));
    await click(find(inbox, ".fold"));
    assert.equal(calls.at(-1), "/api/speakers?others=1");
    assert.equal(ui(inbox, ".speaker").length, 4);

    const review = find(inbox, ".evidence");
    const fold = find(review, ".disclosure");
    assert.equal(fold.props["aria-expanded"], false);
    assert.ok(text(fold).includes("2"));
    assert.ok(!calls.includes("/api/conversation/one"));
    await click(fold);
    assert.deepEqual(calls.slice(-2), ["/api/conversation/one", "/api/conversation/two"]);
    await click(button(review, t("evidence.yes")));
    await click(button(review, t("speakers.cancel")));
    await click(button(review, t("evidence.yes")));
    await click(fold);
    await click(fold);
    assert.ok(!text(review).includes(t("evidence.confirm")));
    await click(button(review, t("evidence.later")));
    assert.ok(text(fold).includes("1"));
    await click(button(review, t("evidence.yes")));
    changed = true;
    await click(button(review, t("evidence.confirm")));
    changed = false;
    assert.equal(toasted.msg, t("evidence.changed"));
    assert.deepEqual(writes, []);

    // A late name check on one card must not replace the editor or confirmation on another.
    await click(find(me, ".manage"));
    await click(find(find(me, ".more-actions"), "button"));
    await click(button(find(me, ".actions"), t("speakers.rename")));
    await type(me, "First");
    await click(button(me, t("speakers.save")));
    assert.deepEqual(submitted, { group: "self", name: "First", check: true });
    const first = answerCheck;
    await click(find(me, ".manage"));
    await click(find(me, ".manage"));
    await click(find(find(me, ".more-actions"), "button"));
    assert.ok(
      button(find(me, ".actions"), t("speakers.rename")).props.disabled,
      "reopening a busy group cannot submit twice",
    );
    await click(find(anon, ".manage"));
    assert.equal(ui(me, "input").length, 0);
    await click(button(find(anon, ".actions"), t("speakers.giveName")));
    await type(anon, "Second");
    await click(button(anon, t("speakers.save")));
    assert.deepEqual(submitted, { group: "anonymous", name: "Second", check: true });
    const check = (name: string) =>
      Response.json({
        check: { same: { name, free: name + " 2", convs: 1, alike: null }, like: [] },
      });
    answerCheck(check("Second"));
    await flush();
    first(check("First"));
    await flush();
    assert.ok(!text(me).includes(t("nameCheck.other")));
    await click(button(anon, t("nameCheck.other")));
    await type(anon, "Third");
    await click(button(anon, t("speakers.save")));
    assert.equal(submitted.name, "Third");
    assert.equal(submitted.check, true);
    await type(anon, "Fourth");
    answerCheck(check("Third"));
    await flush();
    assert.ok(!text(anon).includes(t("nameCheck.other")));
    assert.deepEqual(writes, Array(3).fill("/api/speakers/name"));

    // Neither a changed draft nor a cancelled quick pick may resurrect a split decision.
    const saveMixed = async () => {
      await click(button(anon, t("speakers.save")));
      answerCheck(mixed());
      await flush();
    };
    await saveMixed();
    assert.ok(text(find(anon, ".mixed")).includes("Fourth"));
    await type(anon, "Fifth");
    assert.equal(ui(anon, ".mixed").length, 0);
    await saveMixed();
    assert.ok(text(find(anon, ".mixed")).includes("Fifth"));
    await click(button(anon, t("speakers.cancel")));
    assert.equal(ui(anon, ".mixed").length, 0);
    await click(button(find(anon, ".actions"), t("speakers.giveName")));
    await click(button(find(anon, ".chips"), other));
    await click(button(anon, t("speakers.cancel")));
    answerCheck(mixed());
    await flush();
    assert.equal(ui(anon, ".mixed").length, 0);
    assert.deepEqual(writes, Array(6).fill("/api/speakers/name"));
    app.unmount();
    writes.length = 0;

    // A bookmarked person may have conversations even without a voice group or speech evidence.
    const bookmark = await mount("/speakers?person=" + other);
    answerOther(Response.json({ ...details, name: other, speech: [], with: [] }));
    await flush();
    assert.equal(ui(bookmark.root, ".recent").length, 0);
    assert.equal(ui(bookmark.root, ".conv").length, 2);
    await click(find(bookmark.root, "#person-tab-voice"));
    assert.ok(text(bookmark.root).includes(t("peopleHub.noVoice")));
    assert.equal(ui(bookmark.root, ".speaker").length, 0);
    bookmark.app.unmount();

    // On a wide screen the latest person opens beside the directory.
    wide = true;
    const desktop = await mount();
    const pane = desktop.root;
    assert.equal(find(pane, ".directory").props.hidden, false);
    assert.equal(find(pane, ".contact", name).props["aria-current"], "page");
    await click(button(find(pane, ".related"), other));
    assert.equal(desktop.router.currentRoute.value.query.person, other);
    assert.equal(ui(pane, ".profile").length, 0);
    await click(find(pane, ".contact", name));
    answerOther(Response.json({ ...details, name: other, profile }));
    await flush();
    assert.equal(text(find(find(pane, ".identity"), "h2")).trim(), name);
    assert.doesNotMatch(text(pane), /Profile summary/);
    await click(find(pane, "#person-tab-voice"));
    const voice = find(pane, ".speaker");
    await click(find(find(voice, ".suggest"), ".disclosure"));
    assert.deepEqual(writes, []);
    await click(button(voice, t("speakers.isThem", { name })));
    assert.deepEqual(writes, ["/api/speakers/name"]);
    assert.deepEqual(submitted, { name, group: name, suggestion: "s0" });
    desktop.app.unmount();
    assert.deepEqual(unexpected, []);
    wide = false;

    // Two contacts can share their name before either one has any recording. A deep link
    // should wait for the directory, then open that exact key without fetching a missing profile.
    blankDirectory = true;
    calls.length = 0;
    const blank = await mount("/speakers?person=Sam%20%232");
    assert.deepEqual(calls, ["/api/speakers", "/api/names"]);
    const panel = find(blank.root, ".person-panel");
    assert.ok(text(panel).includes("Designer"));
    await click(button(panel, t("identity.edit")));
    assert.equal(calls.at(-1), "/api/people/person-1");
    assert.ok(text(panel).includes(t("identity.split")));
    assert.ok(text(panel).includes("Coach"));
    await click(find(blank.root, ".back-people"));
    await type(find(blank.root, ".directory"), "Designer", "search");
    assert.equal(ui(blank.root, ".contact").length, 1);
    assert.ok(text(find(blank.root, ".contact")).includes("Sam #2"));
    blank.app.unmount();
    blankDirectory = false;
    assert.deepEqual(unexpected, []);
  }
  console.log(
    "people ok: navigation, profiles, playback, filters, to-dos, voices and evidence, zh/en",
  );
} finally {
  await server.close();
}
