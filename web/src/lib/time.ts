// Wire instants carry their offset. Plain dates and legacy wall times retain their own calendar fields.
export const zoned = (s: string) => /(?:Z|[+-]\d\d:?\d\d)$/.test(s);
const two = (n: number) => String(n).padStart(2, "0");
export const ymd = (d: Date) => `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())}`;
export const localYmd = (s: string) => zoned(s) ? ymd(new Date(s)) : s.slice(0, 10);
export const hhmmss = (s: string) => zoned(s) ? new Date(s).toTimeString().slice(0, 8) : s.slice(11, 19);
export const hhmm = (s: string) => hhmmss(s).slice(0, 5);
export const localStamp = (s: string) => s ? localYmd(s) + " " + hhmmss(s) : "";

// Keep an unambiguous instant for links from lists whose date label uses the ISO prefix.
export function localWithOffset(s: string) {
  if (!zoned(s)) return s;
  const offset = -new Date(s).getTimezoneOffset();
  return localStamp(s).replace(" ", "T") + (s.match(/\.\d+/)?.[0] ?? "") +
    (offset < 0 ? "-" : "+") + two(Math.floor(Math.abs(offset) / 60)) + ":" + two(Math.abs(offset) % 60);
}

export function viewerZone() {
  const tz = Intl.DateTimeFormat().resolvedOptions().timeZone;
  return { tz: tz || "", tz_offset_min: String(-new Date().getTimezoneOffset()) };
}
export function zoneKey() {
  const { tz, tz_offset_min } = viewerZone();
  return tz || tz_offset_min;
}

export function localDayBoundsUtc(day: string) {
  const [y, m, d] = day.split("-").map(Number);
  // Construct both midnights independently, including on a 23- or 25-hour day.
  return { from: new Date(y, m - 1, d).toISOString(), to: new Date(y, m - 1, d + 1).toISOString() };
}
// Older account-aware servers annotate offset-free source times with a separate wall clock.
export const legacyLabel = (source: string, label?: string) =>
  !zoned(source) && label ? label.replace(/(?:Z|[+-]\d\d:?\d\d)$/, "") : source;

export function dayWindow(day: string) {
  const { from, to } = localDayBoundsUtc(day);
  const lo = Date.parse(from), hi = Date.parse(to);
  return {
    inDay: (row: { start: string; start_local?: string }) => {
      const at = Date.parse(legacyLabel(row.start, row.start_local));
      return lo <= at && at < hi;
    },
    intersects: (a: string, b: string) => {
      const start = Date.parse(a), end = Date.parse(b);
      return start < end && start < hi && end > lo;
    },
  };
}
