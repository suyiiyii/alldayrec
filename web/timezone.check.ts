import assert from "node:assert/strict";
import { dayWindow, hhmm, localDayBoundsUtc, localWithOffset, localYmd, viewerZone } from "./src/lib/time.ts";
import { accountZone } from "./src/lib/accountTime.ts";
import { deviceToday, today } from "./src/lib/calendar.ts";
import { snapshotKey } from "./src/lib/snapshot.ts";
import { timelineDays } from "./src/lib/timelineDays.ts";
import type { Conversation } from "./src/lib/api.ts";

// A second device can update the account while this device keeps browsing its own day.
for (const zone of ["Pacific/Kiritimati", "Pacific/Honolulu"]) {
  accountZone.value = zone;
  assert.equal(today(), new Date().toLocaleDateString("sv", { timeZone: zone }));
  assert.equal(deviceToday(), new Date().toLocaleDateString("sv"));
}
accountZone.value = undefined;

const key = () => snapshotKey("example", "sample", "timeline");
const keys = new Set<string>();
for (const [zone, offset, at, day, clock] of [
  ["Asia/Shanghai", "480", "2026-12-29T18:25:00Z", "2026-12-30", "02:25"],
  ["America/Los_Angeles", "-480", "2026-12-30T04:00:00Z", "2026-12-29", "20:00"],
  ["Asia/Kathmandu", "345", "2026-12-29T18:25:00Z", "2026-12-30", "00:10"],
]) {
  process.env.TZ = zone;
  keys.add(key());
  assert.equal(localYmd(at), day);
  assert.equal(hhmm(at), clock);
  assert.equal(Date.parse(localWithOffset(at)), Date.parse(at));
  if (zone !== "America/Los_Angeles") assert.equal(viewerZone().tz_offset_min, offset);
  const { from, to } = localDayBoundsUtc(day);
  const { inDay, intersects } = dayWindow(day);
  const previous = new Date(Date.parse(from) - 1).toISOString();
  const next = new Date(Date.parse(to) + 1).toISOString();
  assert.ok(inDay({ start: at }) && inDay({ start: from }));
  assert.ok(!inDay({ start: to }) && !inDay({ start: previous }));
  assert.ok(intersects(previous, at) && intersects(at, next));
  assert.ok(!intersects(previous, from) && !intersects(to, next));
  const c = { id: "test", start: at, end: to, speech_s: 180 } as Conversation;
  assert.deepEqual(timelineDays([c], true).map((g) => g.day), [day]);
  assert.equal(timelineDays([{ ...c, end: next }], true)[0]?.continuing[0]?.id, "test");
  console.log(zone, from, to, clock);
}
assert.equal(keys.size, 3);

process.env.TZ = "America/New_York";
for (const [date, hours] of [["2026-03-08", 23], ["2026-11-01", 25]] as const) {
  const { from, to } = localDayBoundsUtc(date);
  assert.equal((Date.parse(to) - Date.parse(from)) / 3600000, hours);
  console.log(date, hours, "hours");
}
for (const start of ["2026-11-01T05:30:00Z", "2026-11-01T06:30:00Z"]) {
  assert.equal(hhmm(start), "01:30");
  assert.ok(dayWindow("2026-11-01").inDay({ start }));
  assert.equal(Date.parse(localWithOffset(start)), Date.parse(start));
}
