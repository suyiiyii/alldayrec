// Text to the clipboard, called inside the tap. A page over plain http (the app's) has no navigator.clipboard, and a
// WebView may refuse writeText: then a selected textarea and execCommand, put in host (an open modal <dialog> makes
// everything outside it inert)
export async function copyText(text: string, host: Element = document.body) {
  if (navigator.clipboard)
    try {
      return await navigator.clipboard.writeText(text);
    } catch {}
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.readOnly = true;
  ta.style.cssText = "position: fixed; top: 0; opacity: 0; user-select: text; -webkit-user-select: text";
  host.append(ta);
  ta.select();
  ta.setSelectionRange(0, text.length);
  const ok = document.execCommand("copy");
  ta.remove();
  globalThis.getSelection?.()?.removeAllRanges();
  if (!ok) throw new Error("copy");
}
