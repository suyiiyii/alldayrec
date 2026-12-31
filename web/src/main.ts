import { createApp } from "vue";
import App from "./App.vue";
import { i18n, setLang } from "./i18n";
import { get } from "./lib/api";
import { installAccountTime } from "./lib/accountTime";
import { inApp } from "./lib/app";
import { installNativeSession } from "./lib/nativeSession";
import { nativeBridge } from "./lib/nativeBridge";
import { installSelectionGuard } from "./lib/selection";
import { installWebPerf } from "./lib/webPerf";
import { router } from "./router";
import "./style.css";

// in the app (lib/app.ts): it has its own navigation
if (inApp) document.documentElement.classList.add("in-app");
installNativeSession();
if (nativeBridge) void nativeBridge.capabilities();
// iOS WebKit applies :active (style.css's press feedback) on a touch only where some touch listener is
document.addEventListener("touchstart", () => {}, { passive: true });
installSelectionGuard();
// the online demo (vp build --mode demo): its snapshot, clock and socket in place before anything asks (demo.ts)
const setup = location.pathname === "/setup";
if (import.meta.env.MODE === "demo") await import("./demo");
else if (!setup) installAccountTime();
// the language picked on 我的 in this browser; none: the browser's, then the tenant's (what the models write in)
const picked = localStorage.lang;
setLang(
  picked === "en" || picked === "zh" ? picked : navigator.language.startsWith("zh") ? "zh" : "en",
);
// Native saves the server preference first, then notifies each loaded WebView.
// A newly created WebView also reconciles stale storage (for example after a process restart).
let changed = false;
if (inApp) {
  window.addEventListener("app-language", (event) => {
    event.preventDefault();
    changed = true;
    const value = localStorage.lang;
    if (value === "zh" || value === "en") setLang(value);
  });
}
if (!setup && (inApp || (picked !== "en" && picked !== "zh")))
  get<{ lang: "zh" | "en" }>("/api/lang").then(
    (r) => {
      if (changed) return;
      // Another WebView may already have reconciled shared storage during this GET.
      const current = localStorage.lang;
      if (current !== picked && (current === "en" || current === "zh")) return setLang(current);
      if (inApp) localStorage.lang = r.lang;
      setLang(r.lang);
    },
    () => {},
  );
const app = setup
  ? createApp((await import("./pages/Setup.vue")).default).use(i18n)
  : createApp(App).use(router).use(i18n);
if (!setup) installWebPerf(app, router);
app.mount("#app");
