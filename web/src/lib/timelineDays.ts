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
    const first = (c.start_local ?? c.start).slice(0, 10);
    const group = bucket(first);
    group.convs.push(c);
    group.frags += +isFragment(c);
    const end = c.end_local ?? c.end;
    const last = end.slice(0, 10);
    if (browse && last > first && (!selected || last <= selected) && !/^00:00:00(?:\.0+)?(?:Z|[+-]\d{2}:?\d{2})?$/.test(end.slice(11))) {
      bucket(last).continuing.push(c);
    }
  }
  for (const d of byDay.values()) {
    if (!d.continuing.length) continue;
    const linked = new Set(d.convs.flatMap((c) => c.other_recordings?.map((r) => r.id) ?? []));
    d.continuing = foldRecordings(d.continuing.filter((c) => !linked.has(c.id)));
  }
  return [...byDay.values()].sort((a, b) => b.day.localeCompare(a.day));
}
