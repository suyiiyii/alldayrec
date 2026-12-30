import { stripTypeScriptTypes } from "node:module";
import { compileScript, parse } from "vue/compiler-sfc";
import { createRenderer, markRaw } from "vue";

// Compile the real page's client render function into a small Vue host renderer: no browser dependency in CI.
export type Node = {
  props: Record<string, any>;
  addEventListener(): void;
  getRootNode(): object;
  tag: string;
  text: string;
  children: Node[];
  options: never[]; // v-model on a select reads it
  parent?: Node;
};
export const node = (tag = "", text = ""): Node =>
  markRaw({
    tag,
    text,
    children: [],
    props: {},
    options: [],
    addEventListener() {},
    getRootNode: () => document,
  });
export const renderer = createRenderer<Node, Node>({
  createElement: (tag) => node(tag),
  createText: (text) => node("text", text),
  createComment: () => node(),
  setText: (n, text) => {
    n.text = text;
  },
  setElementText: (n, text) => {
    n.text = text;
    n.children = [];
  },
  patchProp(n, key, _, value) {
    n.props[key] = value;
  },
  insert(n, parent, anchor) {
    if (n.parent) n.parent.children.splice(n.parent.children.indexOf(n), 1);
    n.parent = parent;
    const index = anchor ? parent.children.indexOf(anchor) : -1;
    parent.children.splice(index < 0 ? parent.children.length : index, 0, n);
  },
  remove(n) {
    n.parent?.children.splice(n.parent.children.indexOf(n), 1);
  },
  parentNode: (n) => n.parent ?? null,
  nextSibling: (n) => n.parent?.children[n.parent.children.indexOf(n) + 1] ?? null,
});
export const text = (n: Node): string => n.text + n.children.map(text).join(" ");

export function compilePage(source: string, id: string) {
  const { descriptor } = parse(source, { filename: id });
  const compiled = compileScript(descriptor, { id: "page-check", inlineTemplate: true });
  return { code: stripTypeScriptTypes(compiled.content), map: null };
}
