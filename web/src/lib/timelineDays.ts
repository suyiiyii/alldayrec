import { legacyLabel, localYmd, ymd } from "./time.ts";
import { isFragment, type Conversation } from "./api.ts";
import { foldRecordings } from "./recordings.ts";

export interface TimelineDay {
  day: string;
  convs: Conversation[];
  frags: number;
  continuing: Conversation[];
}

// Keep counts, recaps and pagination anchored to the start. A link from the
// following day navigates to the same conversation (or episode) without copying it.
export function timelineDays(items: Conversation[], browse: boolean, selected = ""): TimelineDay[] {
  const byDay = new Map<string, TimelineDay>();
  const bucket = (day: string) => {
    if (!byDay.has(day)) byDay.set(day, { day, convs: [], frags: 0, continuing: [] });
    return byDay.get(day)!;
  };
  for (const c of items) {
    const first = localYmd(legacyLabel(c.start, c.start_local));
    const group = bucket(first);
    group.convs.push(c);
    group.frags += +isFragment(c);
    // A conversation ending exactly at midnight belongs only to the preceding day.
    if (browse && c.end) {
      const last = ymd(new Date(Date.parse(legacyLabel(c.end, c.end_local)) - 1));
      if (last > first && (!selected || last <= selected)) bucket(last).continuing.push(c);
    }
  }
  for (const d of byDay.values()) {
    if (!d.continuing.length) continue;
    const linked = new Set(d.convs.flatMap((c) => c.other_recordings?.map((r) => r.id) ?? []));
    d.continuing = foldRecordings(d.continuing.filter((c) => !linked.has(c.id)));
  }
  return [...byDay.values()].sort((a, b) => b.day.localeCompare(a.day));
}
