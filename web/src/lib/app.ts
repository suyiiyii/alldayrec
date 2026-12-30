import { recordBridgeError } from "./webPerf.ts";

// The AllDayRec app around the page. Its WebViews end their user agent with `AllDayRecApp/<version> (android|ios)`
// (home.dart); an older Android app's says only `; wv)` (its WebView's own mark), an older iOS app's nothing.
export const platformOf = (ua: string): "android" | "ios" | null =>
  (/AllDayRecApp\/\S+ \((android|ios)\)/.exec(ua)?.[1] as "android" | "ios" | undefined) ??
  (/; wv\)/.test(ua) ? "android" : null);
export const inApp = platformOf(navigator.userAgent);
// Another app's WebView (WeChat's browser: Android's `; wv)` mark, no AllDayRec channel): no file is saved or shared
// there, the page says to open it in a browser (导出原文, 导出音频)
export const foreignWebView = (ua: string, channel: boolean) => !!platformOf(ua) && !channel;

// The parts of 我的 the app opens alone (/me?view=) and their titles, as the server tells the app (routes_upload.py
// WEB_VIEWS). records and language are 1.8.0's: that app opens them without asking.
export const ME_VIEWS = new Map([
  ["records", "me.records"],
  ["language", "me.lang"],
  ["saved", "me.saved"],
  ["devices", "me.devices"],
]);

// Where an AI answer can be reported (Google Play: apps with AI-generated content take reports in the app): an app built
// with LR_REPORT_EMAIL adds ` AllDayRecReport/<the address, URI-encoded>` after its mark; none (a browser, the other
// builds) or not an address: no report link
export const reportOf = (ua: string): string | null => {
  const m = /AllDayRecReport\/(\S+)/.exec(ua);
  try {
    const a = m ? decodeURIComponent(m[1]!) : "";
    return /^[^\s@?&#/]+@[^\s@?&#/]+$/.test(a) ? a : null;
  } catch {
    return null; // malformed %
  }
};
export const reportTo = reportOf(navigator.userAgent);
// the report as a mail in the phone's own mail app (the app opens mailto: links outside it): nothing is sent from here
export const reportMail = (to: string, subject: string, body: string) =>
  `mailto:${to}?subject=${encodeURIComponent(subject)}&body=${encodeURIComponent(body)}`;
// the answer in it, cut by code point (an emoji is never split: encodeURIComponent throws on half of one).
// shortcut: 500 characters keep the link short enough for mail apps; a form on a site would take the whole answer
export const clipAnswer = (a: string) => {
  const c = Array.from(a);
  return c.length > 500 ? c.slice(0, 500).join("") + "…" : a;
};

// The app's own pages, opened from a page in it through its WebViews' AllDayRec channel (home.dart: the same apps that
// add AllDayRecApp to the user agent). add-recorder: 添加录音设备; record: this phone's microphone starts, its panel opens
type Native = "add-recorder" | "record";
const channel = () => (globalThis as { AllDayRec?: { postMessage(m: string): void } }).AllDayRec;
export const hasNative = () => !!channel();
const postNative = (msg: string) => {
  try {
    channel()?.postMessage(msg);
  } catch (e) {
    recordBridgeError("AllDayRec", e);
  }
};
export const openNative = (page: Native) => postNative(page);
// 导出音频 where the page cannot share a file (export.ts audioWay): the app downloads it and opens the share sheet
export const shareAudio = (id: string, fmt: string) => postNative(`share-audio:${id}:${fmt}`);

// What a new user does next, from what the server has seen; null once they have a conversation (or one goes on).
// connect: no device has sent audio, in a browser: install the app, scan the QR on 连接手机 (/connect).
// record: the same, in the app (installed and signed in, or it would show no page): add a recorder, or record with the phone.
// speak: some device has sent audio (a phone or a recorder: /api/status recorders), no conversation yet: say something,
// watch it come up on 实时
export type Stage = "connect" | "record" | "speak";
export const stage = (talked: boolean, recorders: number, app: boolean): Stage | null =>
  talked ? null : recorders ? "speak" : app ? "record" : "connect";

// A modal opened by the app has a native title and back button. An empty title restores
// the original entry label (in the system language) on return to the initial route.
const entryPath = globalThis.location?.pathname;
export function setModalTitle(path: string, title: string) {
  if (window.top === window.self && hasNative()) postNative("title:" + (path === entryPath ? "" : title));
}
