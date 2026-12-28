// Clear accidental text selection so iOS/Android WebViews do not stay in text-selection mode
// (where native selection handles and tap-to-dismiss gestures swallow button and backdrop clicks).
const INTERACTIVE = 'button, a, summary, [role="button"], [role="tab"]';
const EDITABLE = "input, textarea, select, [contenteditable=''], [contenteditable='true']";

function asElement(node: EventTarget | Node | null): Element | null {
  if (!node || typeof node !== "object") return null;
  if ("closest" in node && typeof node.closest === "function") return node as Element;
  if ("parentElement" in node && node.parentElement && typeof node.parentElement === "object")
    return node.parentElement as Element;
  return null;
}

export function isEditable(node: EventTarget | Node | null): boolean {
  const el = asElement(node);
  if (!el) return false;
  if ((el as HTMLElement).isContentEditable) return true;
  return !!el.closest(EDITABLE);
}

export function clearSelection(force = false): boolean {
  const sel = globalThis.getSelection?.();
  if (!sel || (sel.isCollapsed && !sel.toString())) return false;
  if (!force && (isEditable(sel.anchorNode) || isEditable(sel.focusNode))) return false;
  sel.removeAllRanges();
  return true;
}

export function isInteractiveTarget(target: EventTarget | null): boolean {
  const el = asElement(target);
  if (!el || isEditable(el)) return false;
  return el.tagName === "DIALOG" || !!el.closest(INTERACTIVE);
}

// Recovery guard: if a non-editable selection still appears on a touch device (for example in
// selectable prose such as Ask AI answers), tapping a button, link, or dialog backdrop clears it
// immediately on touchstart/pointerdown so the WebView exits selection mode instead of eating taps.
export function installSelectionGuard(doc: Document = document, win: Window = window): () => void {
  const onTouch = (e: Event) => {
    if (isInteractiveTarget(e.target)) clearSelection();
  };
  const onPointer = (e: PointerEvent) => {
    if (e.pointerType !== "mouse" && isInteractiveTarget(e.target)) clearSelection();
  };
  const onHidden = () => {
    clearSelection();
  };
  doc.addEventListener("touchstart", onTouch, { capture: true, passive: true });
  doc.addEventListener("pointerdown", onPointer, { capture: true, passive: true });
  win.addEventListener("app-hidden", onHidden);
  return () => {
    doc.removeEventListener("touchstart", onTouch, true);
    doc.removeEventListener("pointerdown", onPointer, true);
    win.removeEventListener("app-hidden", onHidden);
  };
}
