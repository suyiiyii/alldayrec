<script setup lang="ts">
import QRCode from "qrcode";
import { computed, nextTick, onMounted, ref, watch } from "vue";
import { I18nT } from "vue-i18n";
import { useRoute } from "vue-router";
import AppHeader from "../components/AppHeader.vue";
import Icon from "../components/Icon.vue";
import { lang, t } from "../i18n";
import { aiGuide } from "../lib/aiGuide";
import { get, post, type Status } from "../lib/api";
import { copyText } from "../lib/clipboard";
import { toast } from "../lib/toast";

// Three steps for a new user: the app, the QR, the first caption. A step is ticked when the server can tell: a
// device appears once an app uploads (so it is installed and logged in), /api/days once a sentence is in
const REPO = "https://github.com/suyiiyii/alldayrec";
const DOCS = "https://suyiiyii.github.io/alldayrec";
// in the AllDayRec app (/me › AI 助手 opens /connect#ai) it is installed: no install step, no other platform's app
// (App Store 2.3.10). Its own mark only: lib/app.ts's inApp also takes any Android WebView (WeChat's browser)
const ourApp = /AllDayRecApp\//.test(navigator.userAgent);
// building the iOS app, on the docs site
const IOS_DOCS = { zh: `${DOCS}/how-to/install-app.html#ios`, en: `${DOCS}/en/how-to/install-app.html#ios` };
const apk = ref(false),
  phone = ref(false),
  heard = ref(false);
onMounted(async () => {
  const [a, s, d] = await Promise.all([
    get("/api/app/latest").catch(() => null), // 404: no APK on this server, the Releases page has one
    get<Status>("/api/status").catch(() => null),
    get<string[]>("/api/days").catch(() => []),
  ]);
  apk.value = !!a;
  phone.value = !!s?.recorders?.length; // a phone has sent audio here (devices: only the pipelines running now)
  heard.value = d.length > 0;
});

// 手机用哪个地址: the page's own origin is often 127.0.0.1 (opened on the server's machine), which a phone can't reach;
// /api/addresses lists the machine's Tailscale / LAN / public IPs (none in a container: then 自己填). The QR, the
// manual entry and the MCP snippets all use the one picked; remembered in localStorage (connect.address)
type Addr = { ip: string; kind: "tailscale" | "lan" | "public" };
type Addrs = { addresses: Addr[]; port: number; bind: string; in_container: boolean; proxied: boolean };
const here = location.origin;
const loopback = /^(localhost|127\.|\[::1\])/.test(location.hostname);
const found = ref<Addrs | null>(null);
const options = computed(() => [
  { url: here, label: t("connect.here") },
  ...(found.value?.addresses ?? []).map((a) => ({
    url: `http://${a.ip}:${found.value!.port}`,
    label: t(`connect.kind.${a.kind}`),
  })),
]);
const pick = ref(""), // an option's url, or "custom"
  custom = ref("");
function valid(s: string): string {
  // http(s)://host[:port], nothing after it: the app appends the paths itself
  try {
    const u = new URL(s.trim());
    return /^https?:$/.test(u.protocol) && u.pathname === "/" && !u.search && !u.hash ? u.origin : "";
  } catch {
    return "";
  }
}
const address = computed(() => (pick.value === "custom" ? valid(custom.value) : pick.value));
function load(key: string) {
  try {
    return localStorage.getItem(key) ?? "";
  } catch {
    return "";
  }
}
function remember() {
  // only what was picked by hand: a default stays a default (the LAN address may change)
  try {
    if (address.value) localStorage.setItem("connect.address", address.value);
  } catch {}
}
onMounted(async () => {
  found.value = await get<Addrs>("/api/addresses").catch(() => null);
  const saved = load("connect.address"),
    urls = options.value.map((o) => o.url);
  if (saved && !urls.includes(saved)) [pick.value, custom.value] = ["custom", saved];
  else pick.value = saved || (loopback && urls[1]) || here; // not 127.0.0.1 when there is something better
});

// The QR is this web app's URL with the token: the app's settings page scans it for server + token (no typing; manual
// entry stays), a phone camera opens it and the server signs that browser in (auth.py).
// The token comes from the server, not from the cookie the browser holds (it's HttpOnly, page JS can't read it).
const qr = ref(""),
  error = ref(""),
  token = ref("");
onMounted(async () => {
  try {
    token.value = (await get<{ token: string }>("/api/app-setup")).token;
    if (openAi) nextTick(() => document.getElementById("ai")?.scrollIntoView());
  } catch (e) {
    error.value = (e as Error).message;
  }
});
watch([address, token], async ([a, tok]) => {
  if (!a || error.value) return void (qr.value = "");
  const url = `${a}/?token=${encodeURIComponent(tok)}`;
  qr.value = await QRCode.toDataURL(url, { width: 320, margin: 2 });
});
const tokenCopied = ref(false);
async function copyToken() {
  await copyText(token.value);
  tokenCopied.value = true;
  setTimeout(() => (tokenCopied.value = false), 2000);
}

// 接入 AI: dual tabs separating Web / Cloud AI (per-app revocable links, read-only by default, requires public HTTPS)
// from Local / Desktop Agents (/mcp + master Bearer token, or reusing a read-only link even on LAN/localhost).
// Both connect to the same MCP tools and are not mutually exclusive.
// Folded by default; /connect#ai opens it (/me links there).
type CloudPlatform = "chatgpt" | "grok" | "dots" | "other";
const PLATFORMS: CloudPlatform[] = ["chatgpt", "grok", "dots", "other"];
type LocalClientId = "claude" | "codex" | "cursor" | "cherry";
const route = useRoute();
const aiDetails = ref<HTMLDetailsElement | null>(null);
const stepScan = ref<HTMLLIElement | null>(null);

function isPublicHttpsUrl(raw: string): boolean {
  if (!raw) return false;
  let u: URL;
  try {
    u = new URL(raw);
  } catch {
    return false;
  }
  if (u.protocol !== "https:") return false;
  const h = u.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (
    !h ||
    h === "localhost" ||
    h === "::1" ||
    /^0\./.test(h) ||
    h.endsWith(".localhost") ||
    h.endsWith(".local") ||
    /^127\./.test(h) ||
    /^10\./.test(h) ||
    /^192\.168\./.test(h) ||
    /^172\.(1[6-9]|2\d|3[01])\./.test(h) ||
    /^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./.test(h) ||
    /^169\.254\./.test(h) ||
    (h.includes(":") && /^(fe80:|fc|fd)/i.test(h))
  ) {
    return false;
  }
  return true;
}

// Before /api/addresses returns, fall back to saved connect.address or page origin so public-HTTPS state doesn't flash.
const effectiveAddress = computed(
  () => address.value || (!pick.value ? valid(load("connect.address")) || here : ""),
);
const isPublicHttps = computed(() => isPublicHttpsUrl(effectiveAddress.value));
const mcp = computed(() => `${effectiveAddress.value || here}/mcp`);
const tunnelDocs = computed(
  () => `${DOCS}/${lang() === "en" ? "en/" : ""}how-to/cloudflare-tunnel.html`,
);

const aiTab = ref<"cloud" | "local">("cloud"); // fixed default: Web / Cloud AI
const platform = ref<CloudPlatform>("chatgpt");
const activeClientId = ref<LocalClientId>("claude");

type AiLink = {
  id: string;
  label: string;
  prefix: string;
  created_at: string;
  last_used_at: string | null;
  can_write: boolean; // may mark todos (完成 / 不对); read only otherwise
};
const aiLinks = ref<AiLink[]>([]),
  linkLabel = ref(t("connect.platforms.chatgpt.defaultLabel")),
  linkLabelDirty = ref(false),
  linkWrite = ref(false),
  linkError = ref(""),
  linkBusy = ref(false);
const linkNotice = ref("");
const freshLink = ref<{ id: string; path: string; label: string; platform: CloudPlatform } | null>(
    null,
  ),
  linkCopied = ref(false);
const freshUrl = computed(() =>
  freshLink.value ? `${effectiveAddress.value || here}${freshLink.value.path}` : "",
);
watch(freshUrl, () => (linkCopied.value = false));

const localRoOpen = ref(false),
  localRoLabel = ref(""),
  localFreshLink = ref<{ id: string; path: string; label: string } | null>(null),
  localLinkCopied = ref(false);
const localFreshUrl = computed(() =>
  localFreshLink.value ? `${effectiveAddress.value || here}${localFreshLink.value.path}` : "",
);
watch(localFreshUrl, () => (localLinkCopied.value = false));

watch(
  () => lang(),
  () => {
    if (!linkLabelDirty.value) {
      linkLabel.value = t(`connect.platforms.${platform.value}.defaultLabel`);
    }
  },
);

function selectPlatform(p: CloudPlatform) {
  platform.value = p;
  linkLabelDirty.value = false;
  linkLabel.value = t(`connect.platforms.${p}.defaultLabel`);
  freshLink.value = null;
}
function scrollToAddressPicker() {
  stepScan.value?.scrollIntoView({ behavior: "smooth", block: "start" });
}
const activeGuidePlatform = computed(() => freshLink.value?.platform ?? platform.value);
const platformPrompts = (p: CloudPlatform) => [
  t(`connect.platforms.${p}.prompt1`),
  t(`connect.platforms.${p}.prompt2`),
];
async function copyPrompt(text: string) {
  try {
    await copyText(text);
    toast(t("connect.copied"));
  } catch {
    linkError.value = t("connect.linkCopyError");
  }
}

const linkDate = (value: string) =>
  new Date(value).toLocaleString(lang() === "zh" ? "zh-CN" : "en-US");
onMounted(async () => {
  try {
    aiLinks.value = await get<AiLink[]>("/api/mcp-links");
  } catch (e) {
    linkError.value = (e as Error).message;
  }
});
async function createLink() {
  if (!isPublicHttps.value || !linkLabel.value.trim()) return;
  linkBusy.value = true;
  linkError.value = "";
  try {
    const row = await post<AiLink & { path: string }>("/api/mcp-links", {
      label: linkLabel.value.trim(),
      can_write: linkWrite.value,
    });
    const { path, ...metadata } = row;
    freshLink.value = { id: row.id, path, label: row.label, platform: platform.value };
    linkCopied.value = false;
    aiLinks.value.unshift(metadata);
    linkLabelDirty.value = false;
    linkLabel.value = t(`connect.platforms.${platform.value}.defaultLabel`);
    linkWrite.value = false;
  } catch (e) {
    linkError.value = (e as Error).message;
  } finally {
    linkBusy.value = false;
  }
}
async function createLocalRoLink() {
  if (!localRoLabel.value.trim()) return;
  linkBusy.value = true;
  linkError.value = "";
  try {
    const row = await post<AiLink & { path: string }>("/api/mcp-links", {
      label: localRoLabel.value.trim(),
      can_write: false,
    });
    const { path, ...metadata } = row;
    localFreshLink.value = { id: row.id, path, label: row.label };
    localLinkCopied.value = false;
    aiLinks.value.unshift(metadata);
    localRoLabel.value = "";
  } catch (e) {
    linkError.value = (e as Error).message;
  } finally {
    linkBusy.value = false;
  }
}
async function copyLink() {
  try {
    await copyText(freshUrl.value);
    linkCopied.value = true;
  } catch {
    linkError.value = t("connect.linkCopyError");
  }
}
async function copyLocalLink() {
  try {
    await copyText(localFreshUrl.value);
    localLinkCopied.value = true;
  } catch {
    linkError.value = t("connect.linkCopyError");
  }
}
async function revokeLink(link: AiLink) {
  if (!window.confirm(t("connect.linkConfirm", { label: link.label }))) return;
  linkBusy.value = true;
  linkError.value = "";
  linkNotice.value = "";
  try {
    const result = await post<{ pending?: boolean }>(`/api/mcp-links/${link.id}`, undefined, "DELETE");
    if (result.pending) linkNotice.value = t("connect.linkDraining");
    aiLinks.value = aiLinks.value.filter((x) => x.id !== link.id);
    if (freshLink.value?.id === link.id) freshLink.value = null;
    if (localFreshLink.value?.id === link.id) localFreshLink.value = null;
  } catch (e) {
    linkError.value = (e as Error).message;
  } finally {
    linkBusy.value = false;
  }
}
const json = (server: object) => JSON.stringify({ mcpServers: { alldayrec: server } }, null, 2);
const CLIENTS: { id: LocalClientId; name: string; where: string; text: (tok: string) => string }[] =
  [
    {
      id: "claude",
      name: "Claude Code",
      where: "connect.where.claude",
      text: (tok) =>
        `claude mcp add --transport http alldayrec ${mcp.value} --header "Authorization: Bearer ${tok}" --scope user`,
    },
    {
      id: "codex",
      name: "Codex",
      where: "connect.where.codex",
      text: (tok) =>
        `[mcp_servers.alldayrec]\nurl = "${mcp.value}"\nhttp_headers = { "Authorization" = "Bearer ${tok}" }`,
    },
    {
      id: "cursor",
      name: "Cursor",
      where: "connect.where.cursor",
      text: (tok) => json({ url: mcp.value, headers: { Authorization: `Bearer ${tok}` } }),
    },
    {
      id: "cherry",
      name: "Cherry Studio",
      where: "connect.where.cherry",
      text: (tok) =>
        json({ type: "streamableHttp", url: mcp.value, headers: { Authorization: `Bearer ${tok}` } }),
    },
  ];
const activeClient = computed(
  () => CLIENTS.find((c) => c.id === activeClientId.value) ?? CLIENTS[0],
);
// 引导语: collapsed inside Local tab, marked as containing the full-access master token
const guide = (tok: string) => aiGuide(lang(), effectiveAddress.value || here, tok);
const guideCopied = ref(false),
  guideError = ref(false);
async function copyGuide() {
  try {
    await copyText(guide(token.value));
    guideCopied.value = true;
    guideError.value = false;
    setTimeout(() => (guideCopied.value = false), 2000);
  } catch {
    guideError.value = true;
  }
}
const openAi = route.hash === "#ai";
watch(
  () => route.hash,
  (h) => {
    if (h === "#ai" && aiDetails.value) {
      aiDetails.value.open = true;
      nextTick(() => aiDetails.value?.scrollIntoView());
    }
  },
);
const shown = ref(false),
  copied = ref("");
async function copy(c: (typeof CLIENTS)[number]) {
  await copyText(c.text(token.value));
  copied.value = c.name;
  setTimeout(() => copied.value === c.name && (copied.value = ""), 2000);
}
</script>

<template>
  <AppHeader />
  <main>
    <h1>{{ t("title.connect") }}</h1>
    <ol class="steps">
      <li v-if="!ourApp" class="card step" :class="{ done: phone }">
        <span class="num"
          ><Icon v-if="phone" name="check" :size="16" /><template v-else>1</template></span
        >
        <div class="body">
          <h2>{{ t("connect.install") }}</h2>
          <p>
            <a v-if="apk" class="btn btn-primary" href="/app.apk">{{ t("connect.apk") }}</a>
            <a
              v-else
              class="btn btn-primary"
              :href="REPO + '/releases'"
              target="_blank"
              rel="noopener"
              >{{ t("connect.apkGithub") }}</a
            >
          </p>
          <I18nT keypath="connect.ios" tag="p" class="muted" scope="global">
            <template #link
              ><a :href="IOS_DOCS[lang()]" target="_blank" rel="noopener">{{
                t("connect.iosLink")
              }}</a></template
            >
          </I18nT>
        </div>
      </li>
      <li ref="stepScan" class="card step" :class="{ done: phone }">
        <span class="num"
          ><Icon v-if="phone" name="check" :size="16" /><template v-else>2</template></span
        >
        <div class="body">
          <h2>{{ t("connect.scan") }}</h2>
          <p class="muted">{{ t("connect.scanHow") }}</p>
          <fieldset class="where" @change="remember">
            <legend>{{ t("connect.which") }}</legend>
            <label v-for="o in options" :key="o.url" class="opt">
              <input v-model="pick" type="radio" name="addr" :value="o.url" />
              <span class="what"
                ><b>{{ o.label }}</b> <code>{{ o.url }}</code>
                <span v-if="o.url === here && loopback" class="muted hint">{{
                  t("connect.unreachable")
                }}</span></span
              >
            </label>
            <label class="opt">
              <input v-model="pick" type="radio" name="addr" value="custom" />
              <span class="what"
                ><b>{{ t("connect.custom") }}</b></span
              >
            </label>
            <template v-if="pick === 'custom'">
              <input
                v-model="custom"
                class="custom"
                type="url"
                inputmode="url"
                placeholder="http://192.168.1.5:8770"
                :aria-label="t('connect.server')"
                @input="remember"
              />
              <p v-if="custom && !address" class="bad">{{ t("connect.badUrl") }}</p>
            </template>
            <p v-if="found?.in_container" class="muted">{{ t("connect.docker") }}</p>
            <p
              v-else-if="
                found && !found.addresses.length && !['0.0.0.0', '::'].includes(found.bind)
              "
              class="muted"
            >
              {{ t("connect.bind", { bind: found.bind }) }}
            </p>
          </fieldset>
          <p v-if="error" class="bad">{{ t("connect.qrFailed", { error }) }}</p>
          <template v-else-if="address">
            <div class="frame">
              <img v-if="qr" :src="qr" width="320" height="320" :alt="t('connect.qrAlt')" />
            </div>
            <p class="muted">
              <I18nT keypath="connect.manual" scope="global"
                ><template #address
                  ><code>{{ address }}</code></template
                ></I18nT
              >
              <button v-if="token" class="inline" @click="copyToken">
                {{ tokenCopied ? t("connect.copied") : t("connect.copyToken") }}
              </button>
            </p>
          </template>
          <p v-if="phone" class="ok">{{ t("connect.connected") }}</p>
        </div>
      </li>
      <li class="card step" :class="{ done: heard }">
        <span class="num"
          ><Icon v-if="heard" name="check" :size="16" /><template v-else>3</template></span
        >
        <div class="body">
          <h2>{{ t("connect.first") }}</h2>
          <p class="muted">{{ t("connect.firstHow") }}</p>
          <p>
            <RouterLink class="btn" to="/live"
              ><Icon name="mic" :size="16" />{{ t("connect.openLive") }}</RouterLink
            >
          </p>
          <I18nT keypath="connect.diy" tag="p" class="muted" scope="global">
            <template #board><span class="nw">LR-P3</span></template>
            <template #link
              ><a
                :href="REPO + '/blob/main/hardware/lr-p3/README.md'"
                target="_blank"
                rel="noopener"
                >{{ t("connect.diyLink") }}</a
              ></template
            >
          </I18nT>
        </div>
      </li>
    </ol>

    <details v-if="token" id="ai" ref="aiDetails" class="card ai" :open="openAi">
      <summary>
        <Icon name="sparkles" :size="18" />{{ t("connect.ai")
        }}<Icon class="chev" name="chevron-down" :size="18" />
      </summary>

      <div class="ai-body">
        <div class="relation-banner">
          <p class="relation-text">{{ t("connect.aiRelation") }}</p>
          <details class="relation-more">
            <summary>{{ t("connect.diffSummary") }}</summary>
            <div class="diff-wrap">
              <table class="mini-diff">
                <thead>
                  <tr>
                    <th>{{ t("connect.diff.aspect") }}</th>
                    <th>{{ t("connect.diff.linkCol") }}</th>
                    <th>{{ t("connect.diff.tokenCol") }}</th>
                  </tr>
                </thead>
                <tbody>
                  <tr>
                    <td>{{ t("connect.diff.scope") }}</td>
                    <td>{{ t("connect.diff.scopeLink") }}</td>
                    <td>{{ t("connect.diff.scopeToken") }}</td>
                  </tr>
                  <tr>
                    <td>{{ t("connect.diff.iso") }}</td>
                    <td>{{ t("connect.diff.isoLink") }}</td>
                    <td>{{ t("connect.diff.isoToken") }}</td>
                  </tr>
                  <tr>
                    <td>{{ t("connect.diff.net") }}</td>
                    <td>{{ t("connect.diff.netLink") }}</td>
                    <td>{{ t("connect.diff.netToken") }}</td>
                  </tr>
                </tbody>
              </table>
            </div>
          </details>
        </div>

        <div class="mode-tabs" role="tablist" :aria-label="t('connect.tabsLabel')">
          <button
            id="tab-cloud"
            type="button"
            class="mode-tab"
            :class="{ on: aiTab === 'cloud' }"
            role="tab"
            :aria-selected="aiTab === 'cloud'"
            @click="aiTab = 'cloud'"
          >
            <span class="mode-tab-title">
              <Icon name="globe" :size="16" />{{ t("connect.tabCloud") }}
            </span>
            <span class="mode-tab-sub">{{ t("connect.tabCloudSub") }}</span>
          </button>
          <button
            id="tab-local"
            type="button"
            class="mode-tab"
            :class="{ on: aiTab === 'local' }"
            role="tab"
            :aria-selected="aiTab === 'local'"
            @click="aiTab = 'local'"
          >
            <span class="mode-tab-title">
              <Icon name="keyboard" :size="16" />{{ t("connect.tabLocal") }}
            </span>
            <span class="mode-tab-sub">{{ t("connect.tabLocalSub") }}</span>
          </button>
        </div>
        <p class="tabs-caption">{{ t("connect.tabsCaption") }}</p>

        <div v-if="aiTab === 'cloud'" id="panel-cloud" role="tabpanel" aria-labelledby="tab-cloud">
          <div v-if="!isPublicHttps" id="lan-warning" class="callout callout-warn" role="status">
            <Icon name="alert-circle" :size="18" />
            <div class="callout-body">
              <p>{{ t("connect.lanWarn") }}</p>
              <div class="callout-actions">
                <button type="button" class="btn-sm" @click="scrollToAddressPicker">
                  {{ t("connect.jumpAddr") }}
                </button>
                <a :href="tunnelDocs" target="_blank" rel="noopener"
                  >{{ t("connect.linkTunnel") }} →</a
                >
              </div>
            </div>
          </div>

          <p class="section-label">{{ t("connect.pickPlatform") }}</p>
          <div class="chip-row" role="group" :aria-label="t('connect.platformGroup')">
            <button
              v-for="p in PLATFORMS"
              :key="p"
              type="button"
              class="chip"
              :class="{ on: platform === p }"
              @click="selectPlatform(p)"
            >
              {{ t(`connect.platforms.${p}.chip`) }}
            </button>
          </div>

          <div class="create-box">
            <form class="link-form" @submit.prevent="createLink">
              <label for="link-label" class="section-label">{{ t("connect.createStep") }}</label>
              <div class="link-controls">
                <input
                  id="link-label"
                  v-model="linkLabel"
                  type="text"
                  :placeholder="t(`connect.platforms.${platform}.defaultLabel`)"
                  :aria-label="t('connect.linkLabel')"
                  maxlength="80"
                  required
                  :disabled="linkBusy || !isPublicHttps"
                  @input="linkLabelDirty = true"
                />
                <button
                  type="submit"
                  class="btn btn-primary"
                  :disabled="linkBusy || !isPublicHttps || !linkLabel.trim()"
                >
                  {{ t("connect.linkCreate") }}
                </button>
              </div>
              <label class="link-write"
                ><input
                  v-model="linkWrite"
                  type="checkbox"
                  :disabled="linkBusy || !isPublicHttps"
                />{{ t("connect.linkWrite") }}</label
              >
            </form>
          </div>

          <div v-if="freshLink" class="fresh-box">
            <div class="fresh-link">
              <div class="fresh-top">
                <span class="fresh-title">
                  <Icon name="check" :size="16" />{{
                    t("connect.linkFreshTitle", { label: freshLink.label })
                  }}
                </span>
                <span class="muted fresh-once">{{ t("connect.linkOnce") }}</span>
              </div>
              <label for="fresh-link" class="sr-only">{{ t("connect.linkTitle") }}</label>
              <textarea id="fresh-link" :value="freshUrl" readonly rows="3" spellcheck="false" />
              <div class="fresh-btns">
                <button type="button" class="btn btn-primary btn-sm" @click="copyLink">
                  {{ t(linkCopied ? "connect.copied" : "connect.linkCopy") }}
                </button>
                <button type="button" class="btn-sm" @click="freshLink = null">
                  {{ t("connect.linkHide") }}
                </button>
              </div>
            </div>
            <div class="guide-card">
              <div class="guide-card-head">
                <span class="guide-card-title">{{
                  t("connect.guideAfter", {
                    name: t(`connect.platforms.${activeGuidePlatform}.chip`),
                  })
                }}</span>
                <span class="info-tag">{{
                  t(`connect.platforms.${activeGuidePlatform}.tag`)
                }}</span>
              </div>
              <ol class="step-list">
                <li>
                  <span class="step-badge">1</span
                  ><span>{{ t(`connect.platforms.${activeGuidePlatform}.step1`) }}</span>
                </li>
                <li>
                  <span class="step-badge">2</span
                  ><span>{{ t(`connect.platforms.${activeGuidePlatform}.step2`) }}</span>
                </li>
                <li>
                  <span class="step-badge">3</span
                  ><span>{{ t(`connect.platforms.${activeGuidePlatform}.step3`) }}</span>
                </li>
              </ol>
              <div class="prompt-try">
                <span>{{ t("connect.tryPrompt") }}</span>
                <button
                  v-for="pr in platformPrompts(activeGuidePlatform)"
                  :key="pr"
                  type="button"
                  class="prompt-chip"
                  @click="copyPrompt(pr)"
                >
                  {{ pr }}
                </button>
              </div>
              <p class="guide-note">{{ t(`connect.platforms.${activeGuidePlatform}.note`) }}</p>
            </div>
          </div>

          <div v-else class="guide-card">
            <div class="guide-card-head">
              <span class="guide-card-title">{{
                t("connect.guideBefore", { name: t(`connect.platforms.${platform}.chip`) })
              }}</span>
              <span class="info-tag">{{ t(`connect.platforms.${platform}.tag`) }}</span>
            </div>
            <ol class="step-list">
              <li>
                <span class="step-badge">1</span
                ><span>{{ t(`connect.platforms.${platform}.step1`) }}</span>
              </li>
              <li>
                <span class="step-badge">2</span
                ><span>{{ t(`connect.platforms.${platform}.step2`) }}</span>
              </li>
              <li>
                <span class="step-badge">3</span
                ><span>{{ t(`connect.platforms.${platform}.step3`) }}</span>
              </li>
            </ol>
            <div class="prompt-try">
              <span>{{ t("connect.tryPrompt") }}</span>
              <button
                v-for="pr in platformPrompts(platform)"
                :key="pr"
                type="button"
                class="prompt-chip"
                @click="copyPrompt(pr)"
              >
                {{ pr }}
              </button>
            </div>
            <p class="guide-note">{{ t(`connect.platforms.${platform}.note`) }}</p>
          </div>
        </div>

        <div v-else id="panel-local" role="tabpanel" aria-labelledby="tab-local">
          <div class="callout callout-info">
            <Icon name="link" :size="17" />
            <div class="callout-body">
              <p>{{ t("connect.localPolicy") }}</p>
              <div class="callout-actions">
                <button
                  id="local-ro-toggle"
                  type="button"
                  class="btn-sm"
                  @click="localRoOpen = !localRoOpen"
                >
                  {{ localRoOpen ? t("connect.localRoHide") : t("connect.localRoBtn") }}
                </button>
              </div>
            </div>
          </div>

          <div v-if="localRoOpen" class="create-box">
            <form class="link-form" @submit.prevent="createLocalRoLink">
              <label for="local-ro-label" class="section-label">{{
                t("connect.localRoTitle")
              }}</label>
              <div class="local-ro-controls">
                <input
                  id="local-ro-label"
                  v-model="localRoLabel"
                  type="text"
                  :placeholder="t('connect.localRoPlaceholder')"
                  maxlength="80"
                  required
                  :disabled="linkBusy"
                />
                <button
                  type="submit"
                  class="btn btn-primary"
                  :disabled="linkBusy || !localRoLabel.trim()"
                >
                  {{ t("connect.localRoCreate") }}
                </button>
              </div>
            </form>
            <div v-if="localFreshLink" class="local-fresh">
              <div class="fresh-top">
                <span class="fresh-title">
                  <Icon name="check" :size="16" />{{
                    t("connect.linkFreshTitle", { label: localFreshLink.label })
                  }}
                </span>
                <span class="muted fresh-once">{{ t("connect.linkOnce") }}</span>
              </div>
              <textarea :value="localFreshUrl" readonly rows="2" spellcheck="false" />
              <div class="fresh-btns">
                <button type="button" class="btn btn-primary btn-sm" @click="copyLocalLink">
                  {{ t(localLinkCopied ? "connect.copied" : "connect.linkCopy") }}
                </button>
                <button type="button" class="btn-sm" @click="localFreshLink = null">
                  {{ t("connect.linkHide") }}
                </button>
              </div>
            </div>
          </div>

          <p class="section-label">{{ t("connect.pickClient") }}</p>
          <div class="chip-row" role="group" :aria-label="t('connect.clientGroup')">
            <button
              v-for="c in CLIENTS"
              :key="c.id"
              type="button"
              class="chip"
              :class="{ on: activeClientId === c.id }"
              @click="activeClientId = c.id"
            >
              {{ c.name }}
            </button>
          </div>

          <div class="snippet-box">
            <div class="head">
              <b>{{ activeClient.name }}</b>
              <span class="muted">{{ t(activeClient.where) }}</span>
              <div class="snippet-actions">
                <button type="button" class="btn-sm" @click="shown = !shown">
                  {{ shown ? t("connect.hideToken") : t("connect.showToken") }}
                </button>
                <button type="button" class="btn btn-primary btn-sm" @click="copy(activeClient)">
                  {{ copied === activeClient.name ? t("connect.copied") : t("connect.copy") }}
                </button>
              </div>
            </div>
            <pre>{{ activeClient.text(shown ? token : "••••••••••••") }}</pre>
            <I18nT keypath="connect.aiUrl" tag="p" class="guide-note" scope="global">
              <template #url
                ><code>{{ mcp }}</code></template
              >
            </I18nT>
          </div>

          <ul class="warn">
            <li>{{ t("connect.warnProvider") }}</li>
            <li>{{ t("connect.warnTools") }}</li>
            <li>{{ t("connect.warnToken") }}</li>
          </ul>

          <details id="local-guide" class="local-guide">
            <summary>
              <span>{{ t("connect.guideTitle") }}</span>
              <span class="scope-pill rw">{{ t("connect.guideBadge") }}</span>
              <Icon class="chev" name="chevron-down" :size="16" />
            </summary>
            <div class="guide">
              <p class="muted">{{ t("connect.guideHow") }}</p>
              <pre :class="{ full: guideError }">{{ guide(token) }}</pre>
              <div class="bar">
                <button type="button" class="btn btn-primary btn-sm" @click="copyGuide">
                  {{ guideCopied ? t("connect.copied") : t("connect.guideCopy") }}
                </button>
              </div>
              <p v-if="guideError" role="alert" class="link-error">
                {{ t("connect.guideCopyError") }}
              </p>
            </div>
          </details>
        </div>

        <p v-if="linkError" role="alert" class="link-error">{{ linkError }}</p>

        <section class="links" aria-labelledby="link-list-title">
          <div class="conn-head">
            <h2 id="link-list-title">{{ t("connect.linksTitle") }}</h2>
            <span class="conn-quota">{{ t("connect.linksQuota", { n: aiLinks.length }) }}</span>
          </div>
          <p class="muted links-hint">{{ t("connect.linksHint") }}</p>
          <p v-if="linkNotice" id="link-notice" role="status" class="muted">{{ linkNotice }}</p>
          <ul v-if="aiLinks.length" class="link-list">
            <li v-for="link in aiLinks" :key="link.id">
              <div class="link-meta">
                <div class="conn-name-row">
                  <b>{{ link.label }}</b>
                  <code>{{ link.prefix }}…</code>
                  <span class="scope-pill" :class="link.can_write ? 'rw' : 'ro'">{{
                    t(link.can_write ? "connect.linkRw" : "connect.linkRo")
                  }}</span>
                </div>
                <small
                  >{{ t("connect.linkCreated", { at: linkDate(link.created_at) }) }} ·
                  {{
                    link.last_used_at
                      ? t("connect.linkUsed", { at: linkDate(link.last_used_at) })
                      : t("connect.linkUnused")
                  }}</small
                >
              </div>
              <button type="button" class="btn-sm btn-danger" :disabled="linkBusy" @click="revokeLink(link)">
                {{ t("connect.linkRevoke") }}
              </button>
            </li>
          </ul>
          <p v-else class="conn-empty">{{ t("connect.linksEmpty") }}</p>
        </section>
      </div>
    </details>
  </main>
</template>

<style scoped>
/* Extra bottom clearance on /connect for a floating status capsule (~40px + 16px margin = 56px)
   added to main's existing padding-bottom (desktop 60px, mobile 40px).
   Do not add var(--tabbar) or env(safe-area-inset-bottom) here: body already reserves var(--tabbar),
   which includes safe-area-inset-bottom at <=600px. */
main {
  padding-bottom: 116px;
}
@media (max-width: 600px) {
  main {
    padding-bottom: 96px;
  }
}
.sr-only {
  position: absolute;
  width: 1px;
  height: 1px;
  padding: 0;
  margin: -1px;
  overflow: hidden;
  clip: rect(0, 0, 0, 0);
  white-space: nowrap;
  border: 0;
}
.ai-body {
  margin-top: var(--space-3);
}
.relation-banner {
  background: var(--accent-soft);
  border-radius: var(--radius-sm);
  padding: 10px 12px;
  font-size: var(--fs-sm);
  color: var(--fg);
  line-height: 1.55;
  margin-bottom: var(--space-3);
}
.relation-text {
  margin: 0;
}
.relation-more {
  margin-top: 6px;
}
.relation-more summary {
  font-size: var(--fs-xs);
  color: var(--accent);
  font-weight: 600;
  cursor: pointer;
  min-height: 28px;
  display: inline-flex;
  align-items: center;
}
.diff-wrap {
  overflow-x: auto;
  margin-top: 8px;
}
.mini-diff {
  width: 100%;
  border-collapse: collapse;
  font-size: var(--fs-xs);
  background: var(--surface);
  border-radius: var(--radius-sm);
  overflow: hidden;
}
.mini-diff th,
.mini-diff td {
  text-align: left;
  padding: 6px 8px;
  border-bottom: 1px solid var(--line);
  vertical-align: top;
}
.mini-diff th {
  color: var(--muted);
  font-weight: 600;
  background: var(--bg);
}
.mini-diff tr:last-child td {
  border-bottom: 0;
}
.mode-tabs {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 6px;
  background: var(--bg);
  padding: 4px;
  border-radius: 10px;
  border: 1px solid var(--line);
  margin-bottom: 6px;
}
.mode-tab {
  display: flex;
  flex-direction: column;
  align-items: flex-start;
  text-align: left;
  gap: 2px;
  padding: 9px 12px;
  border: 1px solid transparent;
  border-radius: var(--radius-sm);
  background: transparent;
  color: var(--fg-2);
  min-width: 0;
}
.mode-tab.on {
  background: var(--surface);
  color: var(--fg);
  border-color: var(--line);
  box-shadow: var(--shadow);
}
.mode-tab-title {
  display: inline-flex;
  align-items: flex-start;
  gap: 6px;
  font-size: var(--fs-sm);
  font-weight: 600;
  line-height: 1.35;
}
.mode-tab-title > :first-child {
  margin-top: 2px;
}
.mode-tab.on .mode-tab-title {
  color: var(--accent);
}
.mode-tab-sub {
  font-size: 11px;
  color: var(--muted);
  line-height: 1.35;
}
.tabs-caption {
  font-size: var(--fs-xs);
  color: var(--muted);
  margin: 0 0 var(--space-3);
}
.callout {
  display: flex;
  gap: 10px;
  align-items: flex-start;
  border-radius: var(--radius-sm);
  padding: 10px 12px;
  font-size: var(--fs-sm);
  line-height: 1.5;
  margin-bottom: var(--space-3);
}
.callout > :first-child {
  flex: none;
  margin-top: 2px;
}
.callout-warn {
  background: var(--warn-soft);
  color: var(--warn);
}
.callout-info {
  background: var(--bg);
  border: 1px solid var(--line);
  color: var(--fg-2);
}
.callout-body {
  flex: 1;
  min-width: 0;
}
.callout-body p {
  margin: 0;
  font-size: var(--fs-sm);
}
.callout-actions {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  margin-top: 8px;
  font-size: var(--fs-xs);
  align-items: center;
}
.btn-sm {
  min-height: 30px;
  padding: 0 10px;
  font-size: var(--fs-xs);
}
.btn-danger {
  color: var(--err);
  border-color: var(--line);
}
.section-label {
  display: block;
  font-size: var(--fs-xs);
  font-weight: 600;
  color: var(--muted);
  margin: 0 0 8px;
}
.chip-row {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  margin-bottom: var(--space-3);
}
.create-box {
  background: var(--bg);
  border: 1px solid var(--line);
  border-radius: var(--radius-sm);
  padding: 12px;
  margin-bottom: var(--space-3);
}
.link-form {
  margin: 0;
  font-size: var(--fs-sm);
}
.link-controls,
.local-ro-controls {
  display: flex;
  gap: var(--space-2);
  align-items: stretch;
}
.link-controls input,
.local-ro-controls input {
  min-width: 0;
  flex: 1;
  width: 100%;
  min-height: 40px;
  padding: 0 11px;
  font-size: var(--fs-sm);
}
.link-controls button,
.local-ro-controls button,
.link-list button {
  flex: none;
}
.link-write {
  display: flex;
  gap: 8px;
  align-items: center;
  margin-top: 10px;
  font-size: var(--fs-xs);
  color: var(--fg-2);
  cursor: pointer;
}
.link-write input {
  width: 16px;
  height: 16px;
  accent-color: var(--accent);
  margin: 0;
  flex: none;
}
.fresh-box {
  border: 1.5px solid var(--accent);
  background: var(--surface);
  border-radius: var(--radius);
  padding: 14px;
  margin-bottom: var(--space-3);
}
.fresh-link {
  margin-bottom: var(--space-3);
}
.fresh-top {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  margin-bottom: 8px;
  flex-wrap: wrap;
}
.fresh-title {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: var(--fs-sm);
  font-weight: 600;
  color: var(--ok);
}
.fresh-once {
  font-size: var(--fs-xs);
}
.fresh-link textarea,
.local-fresh textarea {
  display: block;
  box-sizing: border-box;
  width: 100%;
  resize: vertical;
  margin: 0 0 10px;
  padding: 8px 10px;
  background: var(--bg);
  font-size: var(--fs-xs);
  overflow-wrap: anywhere;
}
.fresh-btns {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
}
.local-fresh {
  margin-top: 12px;
  padding-top: 12px;
  border-top: 1px solid var(--line);
}
.guide-card {
  background: var(--bg);
  border: 1px solid var(--line);
  border-radius: var(--radius-sm);
  padding: 12px;
  margin-bottom: var(--space-3);
}
.fresh-box .guide-card {
  margin-bottom: 0;
}
.guide-card-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  flex-wrap: wrap;
  margin-bottom: 8px;
}
.guide-card-title {
  font-size: var(--fs-sm);
  font-weight: 600;
  color: var(--fg);
}
.info-tag {
  display: inline-flex;
  align-items: center;
  font-size: 11px;
  font-weight: 600;
  padding: 1px 8px;
  border-radius: var(--radius-pill);
  background: var(--accent-soft);
  color: var(--accent);
}
.step-list {
  list-style: none;
  padding: 0;
  margin: 0;
  display: flex;
  flex-direction: column;
  gap: 8px;
}
.step-list li {
  display: flex;
  gap: 9px;
  align-items: flex-start;
  font-size: var(--fs-sm);
  line-height: 1.55;
  color: var(--fg);
}
.step-badge {
  flex: none;
  width: 20px;
  height: 20px;
  margin-top: 2px;
  border-radius: 50%;
  background: var(--accent-soft);
  color: var(--accent);
  font-size: 11px;
  font-weight: 700;
  display: inline-flex;
  align-items: center;
  justify-content: center;
}
.prompt-try {
  margin-top: 10px;
  padding-top: 10px;
  border-top: 1px dashed var(--line);
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px 8px;
  font-size: var(--fs-xs);
  color: var(--muted);
}
.prompt-chip {
  display: inline-flex;
  align-items: center;
  background: var(--surface);
  border: 1px solid var(--line);
  color: var(--fg);
  border-radius: var(--radius-pill);
  padding: 3px 10px;
  font-size: var(--fs-xs);
  min-height: 28px;
}
.guide-note {
  margin: 8px 0 0;
  font-size: var(--fs-xs);
  color: var(--muted);
  line-height: 1.5;
}
.snippet-box {
  background: var(--bg);
  border: 1px solid var(--line);
  border-radius: var(--radius-sm);
  padding: 12px;
  margin-bottom: var(--space-3);
}
.snippet-box pre {
  background: var(--surface);
  border: 1px solid var(--line);
}
.snippet-actions {
  display: flex;
  gap: 6px;
  flex: none;
}
.local-guide {
  border: 1px solid var(--line);
  border-radius: var(--radius-sm);
  padding: 10px 12px;
  background: var(--surface);
  margin-bottom: var(--space-3);
}
.local-guide > summary {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 6px 8px;
  min-height: 28px;
  font-size: var(--fs-sm);
  font-weight: 600;
  cursor: pointer;
  list-style: none;
}
.local-guide > summary::-webkit-details-marker {
  display: none;
}
.local-guide > summary .chev {
  margin-left: auto;
  color: var(--muted);
  transition: transform 0.15s;
}
.local-guide[open] > summary .chev {
  transform: rotate(180deg);
}
.guide {
  margin-top: var(--space-2);
}
.guide pre {
  max-height: 175px; /* the first lines; 复制 copies it all */
  overflow-y: auto;
}
.guide pre.full {
  max-height: none; /* 复制 failed: all of it, to select by hand */
}
.scope-pill {
  font-size: 11px;
  font-weight: 600;
  padding: 1px 7px;
  border-radius: var(--radius-pill);
  background: var(--bg);
  color: var(--fg-2);
  white-space: nowrap;
}
.scope-pill.ro {
  background: var(--accent-soft);
  color: var(--accent);
}
.scope-pill.rw {
  background: var(--warn-soft);
  color: var(--warn);
}
.links {
  margin-top: var(--space-4);
  padding-top: var(--space-4);
  border-top: 1px solid var(--line);
}
.conn-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  margin-bottom: var(--space-1);
}
.conn-head h2 {
  margin: 0;
  font-size: var(--fs-sm);
  line-height: 1.4;
}
.conn-quota {
  font-size: var(--fs-xs);
  color: var(--muted);
}
.links-hint {
  font-size: var(--fs-xs);
  margin: 0 0 var(--space-2);
}
.link-list {
  list-style: none;
  padding: 0;
  margin: 0;
}
.link-list li {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  padding: 10px 0;
  border-bottom: 1px solid var(--line);
}
.link-list li:last-child {
  border-bottom: 0;
}
.link-meta {
  flex: 1;
  min-width: 0;
  overflow-wrap: anywhere;
  font-size: var(--fs-sm);
}
.conn-name-row {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 6px;
}
.conn-name-row code {
  font-size: var(--fs-xs);
  color: var(--muted);
}
.link-meta small {
  display: block;
  margin-top: 2px;
  color: var(--muted);
  font-size: var(--fs-xs);
}
.conn-empty {
  text-align: center;
  padding: 18px 12px;
  font-size: var(--fs-xs);
  color: var(--muted);
  background: var(--bg);
  border-radius: var(--radius-sm);
  margin: var(--space-2) 0 0;
}
.link-error {
  color: var(--err);
  font-size: var(--fs-sm);
}
@media (max-width: 600px) {
  .mode-tab {
    padding: 8px 9px;
  }
  .mode-tab-title {
    font-size: 13px;
  }
  .link-controls,
  .local-ro-controls {
    flex-direction: column;
  }
}
h1 {
  margin: var(--space-4) 0;
}
.steps {
  list-style: none;
  padding: 0;
  margin: 0;
}
.step {
  display: flex;
  gap: var(--space-3);
}
.num {
  flex: none;
  width: 28px;
  height: 28px;
  border-radius: 50%;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  background: var(--accent);
  color: var(--surface);
  font-weight: 600;
  font-size: var(--fs-sm);
}
.done .num {
  background: var(--ok);
}
.body {
  flex: 1;
  min-width: 0;
}
h2 {
  margin: 0 0 var(--space-2);
  font-size: var(--fs-md);
  line-height: 28px;
}
.body p {
  margin: var(--space-2) 0 0;
  font-size: var(--fs-sm);
}
.ok {
  color: var(--ok);
}
.nw {
  white-space: nowrap;
}
.where {
  border: 0;
  padding: 0;
  margin: var(--space-3) 0 0;
  min-width: 0;
}
.where legend {
  padding: 0;
  font-size: var(--fs-sm);
  font-weight: 600;
}
.opt {
  display: flex;
  align-items: flex-start;
  gap: var(--space-2);
  min-height: 36px;
  padding: var(--space-1) 0;
  font-size: var(--fs-sm);
  cursor: pointer;
}
.opt input {
  flex: none;
  width: 18px;
  height: 18px;
  margin: 3px 0 0;
  accent-color: var(--accent);
}
.what {
  min-width: 0;
}
.what code {
  overflow-wrap: anywhere;
}
.hint {
  display: block;
  font-size: var(--fs-xs);
}
.custom {
  display: block;
  width: 100%;
  box-sizing: border-box;
  min-height: 36px;
  padding: 0 var(--space-3);
  margin-top: var(--space-1);
}
.where p {
  font-size: var(--fs-xs);
}
.inline {
  min-height: 28px;
  margin-left: var(--space-1);
}
.frame {
  /* the QR is always black-on-white (scanners need that contrast); a fixed white box keeps it readable in dark mode too */
  width: fit-content;
  max-width: 100%;
  margin-top: var(--space-3);
  background: #fff;
  padding: var(--space-2);
  border-radius: var(--radius);
  box-shadow: 0 0 0 1px var(--line);
}
.frame img {
  display: block;
  max-width: 100%;
  height: auto;
}
.ai {
  scroll-margin-top: 96px; /* /connect#ai: clear of the sticky header */
}
.ai > summary {
  display: flex;
  align-items: center;
  gap: var(--space-2);
  min-height: 36px;
  font-weight: 600;
  cursor: pointer;
  list-style: none;
}
.ai > summary::-webkit-details-marker {
  display: none;
}
.ai > summary .chev {
  margin-left: auto;
  color: var(--muted);
  transition: transform 0.15s;
}
.ai[open] > summary .chev {
  transform: rotate(180deg);
}
code {
  overflow-wrap: anywhere;
}
.warn {
  background: var(--warn-soft);
  border-radius: var(--radius-sm);
  padding: var(--space-2) var(--space-3) var(--space-2) 28px;
  margin: 0 0 var(--space-3);
  font-size: var(--fs-xs);
  line-height: 1.55;
  color: var(--warn);
}
.warn li + li {
  margin-top: 3px;
}
.bar {
  margin: var(--space-2) 0;
}
.head {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: var(--space-2);
  font-size: var(--fs-sm);
  margin-bottom: var(--space-2);
}
.head .muted {
  flex: 1;
  font-size: var(--fs-xs);
}
pre {
  background: var(--bg);
  border-radius: var(--radius-sm);
  padding: var(--space-2) var(--space-3);
  margin: var(--space-1) 0 0;
  font-size: var(--fs-xs);
  white-space: pre-wrap; /* the phone shows it all; 复制 copies it as it is */
  overflow-wrap: anywhere;
}
</style>
