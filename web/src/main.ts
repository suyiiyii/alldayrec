import { createApp } from "vue";
import App from "./App.vue";
import { i18n, setLang } from "./i18n";
import { get } from "./lib/api";
import { installAccountTime } from "./lib/accountTime";
import { inApp } from "./lib/app";
import { installNativeSession } from "./lib/nativeSession";
import { installSelectionGuard } from "./lib/selection";
import { installWebPerf } from "./lib/webPerf";
import { router } from "./router";
import "./style.css";

// in the app (lib/app.ts): it has its own navigation
if (inApp) document.documentElement.classList.add("in-app");
installNativeSession();
// iOS WebKit applies :active (style.css's press feedback) on a touch only where some touch listener is
document.addEventListener("touchstart", () => {}, { passive: true });
installSelectionGuard();
// the online demo (vp build --mode demo): its snapshot, clock and socket in place before anything asks (demo.ts)
if (import.meta.env.MODE === "demo") await import("./demo");
else installAccountTime();
// the language picked on 我的 in this browser; none: the browser's, then the tenant's (what the models write in)
const picked = localStorage.lang;
setLang(
  picked === "en" || picked === "zh" ? picked : navigator.language.startsWith("zh") ? "zh" : "en",
);
if (picked !== "en" && picked !== "zh")
  get<{ lang: "zh" | "en" }>("/api/lang").then(
    (r) => setLang(r.lang),
    () => {},
  );
const app = createApp(App).use(router).use(i18n);
installWebPerf(app, router);
app.mount("#app");
