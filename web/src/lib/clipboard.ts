// Text to the clipboard, called inside the tap. A page over plain http (the app's) has no navigator.clipboard: a
// selected textarea and execCommand, put in host (an open modal <dialog> makes everything outside it inert)
export async function copyText(text: string, host: Element = document.body) {
  if (navigator.clipboard) return navigator.clipboard.writeText(text);
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.readOnly = true;
  ta.style.cssText = "position: fixed; top: 0; opacity: 0";
  host.append(ta);
  ta.select();
  ta.setSelectionRange(0, text.length);
  const ok = document.execCommand("copy");
  ta.remove();
  if (!ok) throw new Error("copy");
}
