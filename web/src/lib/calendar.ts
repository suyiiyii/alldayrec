import { onMounted, onUnmounted, ref } from "vue";
import { accountZone } from "./accountTime.ts";
import { localYmd, ymd, zoneKey } from "./time.ts";
export { localDayBoundsUtc, localYmd } from "./time.ts";
import { intl, lang, t } from "../i18n.ts";
import { get, hhmm } from "./api.ts";

export interface DayInfo {
  conversations: number;
  speech_min: number;
  sentences: number;
}

// days with sentences (newest first) and what they hold; fetched once, refreshed on demand
export const calendar = ref<Record<string, DayInfo>>({});
let cachedZone = "";
let pending: Promise<void> | null = null;
export function loadCalendar(force = false) {
  const zone = zoneKey();
  if (cachedZone !== zone) calendar.value = {};
  if (!pending || force || cachedZone !== zone) {
    cachedZone = zone;
    const request = get<Record<string, DayInfo>>("/api/calendar").then((c) => {
      if (pending === request) calendar.value = c;
    });
    pending = request;
  }
  return pending;
}

// Keep the account calendar for callers that follow the shared settings.
// Device-bound views must agree with the midnights sent in their requests.
export const today = () => new Date().toLocaleDateString("sv", { timeZone: accountZone.value });
export const deviceToday = () => ymd(new Date());

export function shiftDay(day: string, n: number) {
  const t = new Date(localYmd(day) + "T12:00:00");
  t.setDate(t.getDate() + n);
  return ymd(t);
}

/** When someone was last heard, from an ISO time: 今天 HH:MM, 昨天 HH:MM, else MM-DD. */
export const heard = (iso: string) =>
  localYmd(iso) === deviceToday()
    ? t("common.todayAt", { t: hhmm(iso) })
    : localYmd(iso) === shiftDay(deviceToday(), -1)
      ? t("common.yesterdayAt", { t: hhmm(iso) })
      : localYmd(iso).slice(5);

/** The nearest day with sentences before (-1) or after (1) `day`. */
export function neighbour(day: string, dir: -1 | 1) {
  const days = Object.keys(calendar.value).sort();
  return dir < 0 ? days.filter((d) => d < day).at(-1) : days.find((d) => d > day);
}

export function dayLabel(day: string) {
  const t = new Date(localYmd(day) + "T12:00:00");
  return lang() === "zh"
    ? `${t.getMonth() + 1}月${t.getDate()}日 周${"日一二三四五六"[t.getDay()]}`
    : t.toLocaleDateString(intl(), { weekday: "short", month: "short", day: "numeric" });
}

/** A YYYY-MM month as the picker and 日历 head it: 2026 年 03 月, March 2026. */
export const monthLabel = (m: string) =>
  lang() === "zh"
    ? m.replace("-", " 年 ") + " 月"
    : new Date(m + "-01T12:00:00").toLocaleDateString(intl(), { year: "numeric", month: "long" });

// The device can change date or zone without a navigation (including while asleep).
export function useCalendarClock() {
  const read = () => ({ day: deviceToday(), zone: zoneKey() });
  const clock = ref(read());
  function refresh() {
    const next = read();
    if (next.zone !== clock.value.zone || next.day !== clock.value.day) clock.value = next;
  }
  let timer = 0;
  onMounted(() => {
    timer = window.setInterval(refresh, 1000);
    window.addEventListener("focus", refresh);
    document.addEventListener("visibilitychange", refresh);
  });
  onUnmounted(() => {
    clearInterval(timer);
    window.removeEventListener("focus", refresh);
    document.removeEventListener("visibilitychange", refresh);
  });
  return { clock, refresh };
}
