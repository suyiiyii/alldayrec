// node --experimental-strip-types selection.check.ts:
// Guard against accidental text selection (especially on iOS/Android WebViews during long-press -> RowMenu)
// locking up button and dialog-backdrop taps, while preserving editable inputs, Ask AI prose, and copyText.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { copyText } from "./src/lib/clipboard.ts";
import { useLongPress } from "./src/lib/longpress.ts";
import { clearSelection, installSelectionGuard } from "./src/lib/selection.ts";

// Minimal DOM/Selection test harness (no browser dependency in CI).
type MockEl = {
  tagName: string;
  isContentEditable?: boolean;
  matches?: Set<string>;
  parentElement?: MockEl | null;
  closest(sel: string): MockEl | null;
};

function makeEl(tagName: string, selectorHits: string[] = [], editable = false): MockEl {
  const hits = new Set(selectorHits);
  const el: MockEl = {
    tagName: tagName.toUpperCase(),
    isContentEditable: editable,
    matches: hits,
    closest(sel: string) {
      const parts = sel.split(",").map((s) => s.trim());
      for (const p of parts) {
        if (p === this.tagName.toLowerCase() || hits.has(p)) return this;
      }
      return this.parentElement ? this.parentElement.closest(sel) : null;
    },
  };
  return el;
}

const listeners = new Map<string, Set<(e: any) => void>>();
function add(name: string, fn: (e: any) => void) {
  let set = listeners.get(name);
  if (!set) listeners.set(name, (set = new Set()));
  set.add(fn);
}
function remove(name: string, fn: (e: any) => void) {
  listeners.get(name)?.delete(fn);
}
function fire(name: string, event: any) {
  for (const fn of [...(listeners.get(name) ?? [])]) fn(event);
}

let selText = "";
let selAnchor: MockEl | { parentElement: MockEl } | null = null;
let removedCalls = 0;
const mockSelection = {
  get isCollapsed() {
    return !selText;
  },
  get anchorNode() {
    return selAnchor;
  },
  get focusNode() {
    return selAnchor;
  },
  toString() {
    return selText;
  },
  removeAllRanges() {
    removedCalls++;
    selText = "";
    selAnchor = null;
  },
};

function setSel(text: string, node: MockEl | { parentElement: MockEl }) {
  selText = text;
  selAnchor = node;
}

let nextTimerId = 1;
const timers = new Map<number, () => void>();
const winMock = {
  addEventListener: add,
  removeEventListener: remove,
  setTimeout(fn: () => void) {
    const id = nextTimerId++;
    timers.set(id, fn);
    return id;
  },
  clearTimeout(id: number) {
    timers.delete(id);
  },
};

Object.assign(globalThis, {
  window: winMock,
  addEventListener: add,
  removeEventListener: remove,
  setTimeout: winMock.setTimeout,
  clearTimeout: winMock.clearTimeout,
  getSelection: () => mockSelection,
});

// 1. CSS rules: dialogs and controls must disable touch selection/callout; inputs/textareas must restore it;
//    in-app and coarse-pointer rows/chrome must disable selection without disabling Ask AI prose.
{
  const css = readFileSync(new URL("./src/style.css", import.meta.url), "utf8");
  assert.match(
    css,
    /dialog\s*\{[^}]*-webkit-touch-callout:\s*none;[^}]*-webkit-user-select:\s*none;[^}]*user-select:\s*none;/s,
    "global CSS disables selection and callout on dialog/controls",
  );
  assert.match(
    css,
    /input,\s*textarea,[^}]*-webkit-user-select:\s*text;\s*user-select:\s*text;/s,
    "global CSS keeps inputs and textareas selectable",
  );
  assert.match(
    css,
    /html\.in-app header,[\s\S]*-webkit-user-select:\s*none;/,
    "global CSS disables chrome selection inside html.in-app",
  );
  assert.doesNotMatch(
    css,
    /body\s*\{[^}]*user-select:\s*none/,
    "body stays selectable so Ask AI answers and prose remain selectable",
  );

  const rowVue = readFileSync(new URL("./src/components/TranscriptRow.vue", import.meta.url), "utf8");
  assert.match(
    rowVue,
    /:global\(html\.in-app \.row\.pressable\)\s*\{[^}]*-webkit-user-select:\s*none;/s,
    "TranscriptRow disables selection on pressable rows in html.in-app too (whole selector inside :global())",
  );
  assert.doesNotMatch(
    rowVue,
    /:global\(html\.in-app\)\s/,
    "Vue :global() drops trailing selectors; must never emit bare html.in-app user-select: none",
  );

  const todoVue = readFileSync(new URL("./src/components/TodoItem.vue", import.meta.url), "utf8");
  assert.doesNotMatch(
    todoVue,
    /:global\(html\.in-app\)\s/,
    "TodoItem must keep whole selector inside :global()",
  );

  const menuVue = readFileSync(new URL("./src/components/RowMenu.vue", import.meta.url), "utf8");
  assert.match(menuVue, /clearSelection\(/, "RowMenu clears selection on open/close");
  assert.match(menuVue, /@close="onClose"/, "RowMenu clears selection when dialog closes");
  assert.match(menuVue, /@contextmenu="onContextMenu"/, "RowMenu guards against stray contextmenu");
}

// 2. clearSelection(): clears non-editable selection, preserves editable selection unless forced.
{
  const span = makeEl("span");
  setSel("18", { parentElement: span });
  assert.equal(clearSelection(), true, "clears non-editable selection");
  assert.equal(selText, "");

  const textarea = makeEl("textarea");
  setSel("draft note", { parentElement: textarea });
  assert.equal(clearSelection(), false, "preserves selection inside textarea");
  assert.equal(selText, "draft note");

  assert.equal(clearSelection(true), true, "force=true clears even editable selection on menu close");
  assert.equal(selText, "");
}

// 3. useLongPress(): clears selection on fire, pointerup after fire, and contextmenu after fire;
//    disarms click-eating on next touchstart so iOS button taps are never swallowed; preserves desktop mouse right-click selection.
{
  let opened: [number, number] | null = null;
  const press = useLongPress((x, y) => {
    opened = [x, y];
  });
  const span = makeEl("span");

  // Touch long-press opens menu and clears any selection
  setSel("18", { parentElement: span });
  press.pointerdown({ pointerType: "touch", clientX: 24, clientY: 615 } as PointerEvent);
  assert.equal(timers.size, 1, "long-press timer scheduled");
  for (const [, fn] of [...timers]) fn();
  timers.clear();
  assert.deepEqual(opened, [24, 615], "long-press opened menu");
  assert.equal(selText, "", "long-press fire cleared selection");

  // If iOS still selected text under the held finger before pointerup, pointerup clears it
  setSel("18", { parentElement: span });
  press.pointerup();
  assert.equal(selText, "", "pointerup after fired long-press clears stray selection");

  // If iOS sends no click on finger lift, the next touchstart disarms eat so the next button click works
  fire("touchstart", {});
  let prevented = false;
  let stopped = false;
  fire("click", {
    preventDefault() {
      prevented = true;
    },
    stopImmediatePropagation() {
      stopped = true;
    },
  });
  assert.equal(prevented, false, "next click after touchstart must not be eaten");
  assert.equal(stopped, false, "next click after touchstart must not be stopped");

  // Desktop mouse right-click on selected text keeps the browser menu
  opened = null;
  setSel("selected sentence", { parentElement: span });
  let ctxPrevented = false;
  press.contextmenu({
    clientX: 100,
    clientY: 100,
    preventDefault() {
      ctxPrevented = true;
    },
  } as unknown as MouseEvent);
  assert.equal(opened, null, "desktop right-click on selected text does not hijack browser menu");
  assert.equal(ctxPrevented, false);
  assert.equal(selText, "selected sentence");
  clearSelection(true);
}

// 4. installSelectionGuard(): touch on button/link/dialog backdrop clears non-editable selection,
//    while mouse clicks, plain prose touches, and editable inputs stay untouched.
{
  const docListeners = new Map<string, Set<(e: any) => void>>();
  const docMock = {
    addEventListener(name: string, fn: (e: any) => void) {
      let set = docListeners.get(name);
      if (!set) docListeners.set(name, (set = new Set()));
      set.add(fn);
    },
    removeEventListener(name: string, fn: (e: any) => void) {
      docListeners.get(name)?.delete(fn);
    },
  };
  const fireDoc = (name: string, ev: any) => {
    for (const fn of [...(docListeners.get(name) ?? [])]) fn(ev);
  };
  const uninstall = installSelectionGuard(docMock as unknown as Document, winMock as unknown as Window);

  const prose = makeEl("div");
  const btn = makeEl("button");
  const dlg = makeEl("dialog");
  const input = makeEl("input");

  // Mouse pointerdown on a button does NOT disturb desktop selection
  setSel("ask answer", { parentElement: prose });
  fireDoc("pointerdown", { pointerType: "mouse", target: btn });
  assert.equal(selText, "ask answer", "desktop mouse click does not trigger touch recovery");

  // Touch on plain prose does NOT clear selection
  fireDoc("touchstart", { target: prose });
  assert.equal(selText, "ask answer", "touch on prose preserves selection");

  // Touch on a button immediately clears non-editable selection
  fireDoc("touchstart", { target: btn });
  assert.equal(selText, "", "touch on button clears non-editable selection");

  // Touch on dialog backdrop clears non-editable selection
  setSel("18", { parentElement: prose });
  fireDoc("pointerdown", { pointerType: "touch", target: dlg });
  assert.equal(selText, "", "touch on dialog backdrop clears non-editable selection");

  // Touch on input or selection inside input is preserved
  setSel("query", { parentElement: input });
  fireDoc("touchstart", { target: btn });
  assert.equal(selText, "query", "selection inside input is never cleared by guard");

  // Native app tab switch (app-hidden) clears stray non-editable selection
  setSel("18", { parentElement: prose });
  fire("app-hidden", {});
  assert.equal(selText, "", "app-hidden clears stray non-editable selection");

  uninstall();
}

// 5. copyText() fallback works inside a user-select:none dialog and leaves no stray selection.
{
  let appended: any = null;
  let removed = false;
  let selected = false;
  let copied = false;
  const origNav = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  const origDoc = Object.getOwnPropertyDescriptor(globalThis, "document");
  Object.defineProperty(globalThis, "navigator", { value: {}, configurable: true });
  Object.defineProperty(globalThis, "document", {
    value: {
      createElement(tag: string) {
        assert.equal(tag, "textarea");
        return {
          value: "",
          readOnly: false,
          style: { cssText: "" },
          select() {
            selected = true;
          },
          setSelectionRange() {},
          remove() {
            removed = true;
          },
        };
      },
      execCommand(cmd: string) {
        assert.equal(cmd, "copy");
        copied = true;
        return true;
      },
    },
    configurable: true,
  });
  const host = {
    append(el: any) {
      appended = el;
    },
  } as unknown as Element;

  const beforeRemoved = removedCalls;
  await copyText("18:19 说话人 2：示例", host);
  assert.ok(appended, "fallback textarea appended to host");
  assert.match(appended.style.cssText, /user-select:\s*text/, "fallback textarea opts into user-select: text");
  assert.match(
    appended.style.cssText,
    /-webkit-user-select:\s*text/,
    "fallback textarea opts into -webkit-user-select: text",
  );
  assert.equal(selected, true);
  assert.equal(copied, true);
  assert.equal(removed, true);
  assert.ok(removedCalls > beforeRemoved, "copyText clears selection after fallback copy");

  if (origNav) Object.defineProperty(globalThis, "navigator", origNav);
  if (origDoc) Object.defineProperty(globalThis, "document", origDoc);
}

console.log("selection.check.ts: all checks passed");
