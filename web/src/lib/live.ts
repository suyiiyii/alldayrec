import { computed, onMounted, onUnmounted, ref, watch, type Ref } from "vue";
import { get, type Conversation, type LiveState, type Row, type Status } from "./api";
import { loadCalendar, useCalendarClock } from "./calendar";
import { dayWindow, localDayBoundsUtc, zoned } from "./time";
import { useSocket, useWatch } from "./socket";

// One day's sentences as the server pushes them (final rows replacing drafts, the sentence being said as a partial),
// its closed conversations, the live analyses and the status. The live page and 时间线's live card both use it; a
// day other than today is loaded once and gets no pushes (reload: again, after a speaker was fixed). page: the live
// page (its watch asks for short pieces).
export function useLive(day: Ref<string>, page = false) {
  const { clock, refresh } = useCalendarClock();
  const shownDay = computed(() => day.value || clock.value.day);
  const live = computed(() => shownDay.value === clock.value.day);
  let bounds = dayWindow(shownDay.value);
  const rows = ref<Row[]>([]),
    partials = ref<Record<string, Row>>({}), // per device, the sentence being said now (DRAFT_ENGINE qwen-stream)
    convs = ref<Conversation[]>([]),
    status = ref<Status | null>(null),
    lives = ref<LiveState[]>([]),
    ready = ref(false);
  // a conversation going on somewhere: what 时间线 shows the live card for, and the live page captions for
  const going = computed(() => !!status.value?.devices?.some((d) => d.recording && d.conversation));

  // per device, up to where final rows cover the time: its drafts before that are no longer shown (they stay on the server)
  const finalTo: Record<string, string> = {};
  // a device's finalized time: the status's, or its last final message's (it comes before the next status, every 2 s)
  function doneTo(device: string) {
    const s = status.value?.devices?.find((d) => d.device === device)?.done_to ?? "",
      f = finalTo[device] ?? "";
    return !f || Date.parse(s) > Date.parse(f) ? s : f;
  }
  function finalize(m: { device?: string; from: string; to: string; rows: Row[] }) {
    const end = Date.parse(m.to), start = Date.parse(m.from);
    if (m.device && (!finalTo[m.device] || Date.parse(finalTo[m.device]) < end)) finalTo[m.device] = m.to;
    if (m.device && Date.parse(partials.value[m.device]?.start) < end) delete partials.value[m.device];
    rows.value = rows.value
      .filter((r) =>
        r.state === "draft"
          ? !(r.source === m.device && Date.parse(r.start) < end)
          : !(start <= Date.parse(r.start) && Date.parse(r.start) < end && (!m.device || r.source === m.device)),
      )
      .concat(m.rows);
  }
  function addDrafts(m: { device: string; rows: Row[] }) {
    const to = doneTo(m.device);
    delete partials.value[m.device]; // the sentence it showed has ended: now a draft row
    const ids = new Set(m.rows.map((r) => r.id));
    rows.value = rows.value.filter((r) => r.state !== "draft" || r.source !== m.device || !ids.has(r.id))
      .concat(m.rows.filter((r) => !to || Date.parse(r.start) >= Date.parse(to)));
  }
  function addConv(c: Conversation) {
    if (c.state === "open") return;
    const i = convs.value.findIndex((x) => x.id === c.id);
    if (i >= 0) convs.value[i] = c;
    else convs.value.push(c);
  }

  // Retain pushes received while the REST snapshot is in flight. Older requests
  // cannot repopulate the page after midnight, a zone change or a reconnect.
  let pending: any[] | null = null;
  async function load() {
    const date = shownDay.value;
    bounds = dayWindow(date);
    const params = { date, ...localDayBoundsUtc(date) };
    const queue: any[] = [];
    pending = queue;
    try {
      const [rs, cs, ls, st] = await Promise.all([
        get<Row[]>("/api/sentences", params),
        get<Conversation[]>("/api/conversations", params),
        get<LiveState[]>("/api/live"),
        get<Status>("/api/status"),
      ]);
      refresh();
      if (pending !== queue) return;
      rows.value = rs.filter(bounds.inDay);
      lives.value = ls;
      status.value = st;
      convs.value = [];
      cs.forEach(addConv);
      for (const message of queue) apply(message);
      ready.value = true;
    } finally {
      if (pending === queue) pending = null;
    }
  }
  watch([day, clock], () => {
    ready.value = false;
    rows.value = [];
    convs.value = [];
    partials.value = {};
    lives.value = [];
    for (const device in finalTo) delete finalTo[device];
    void loadCalendar(true);
    void load();
  }, { flush: "sync" });
  function resume() {
    if (document.hidden) return;
    const previous = clock.value;
    refresh();
    if (previous === clock.value) {
      partials.value = {};
      void load();
    }
  }
  onMounted(() => document.addEventListener("visibilitychange", resume));
  onUnmounted(() => document.removeEventListener("visibilitychange", resume));
  void load();

  function apply(m: any) {
    const { inDay, intersects } = bounds;
    if (m.type === "final") {
      if (!live.value) return;
      const next = m.rows.filter(inDay);
      // On legacy sockets the final window is a storage clock, independent of an account label.
      const legacy = !zoned(m.from) && (next.length || rows.value.some(r =>
        r.start_local && Date.parse(m.from) <= Date.parse(r.start) && Date.parse(r.start) < Date.parse(m.to)));
      if (intersects(m.from, m.to) || legacy) finalize({ ...m, rows: next });
    } else if (m.type === "draft") {
      const rs = m.rows.filter(inDay);
      if (live.value && rs.length) addDrafts({ ...m, rows: rs });
    } else if (m.type === "partial") {
      if (live.value && m.row && inDay(m.row)) partials.value[m.device] = m.row;
      else delete partials.value[m.device];
    } else if (m.type === "conversation") {
      if (inDay(m)) addConv(m);
    } else if (m.type === "summary") {
      const c = convs.value.find((x) => x.id === m.conversation);
      if (c) c.summary = { ...m };
    } else if (m.type === "live") {
      lives.value = lives.value.filter((l) => l.device !== m.device).concat(m.live ? [m.live] : []);
    } else if (m.type === "status") status.value = m;
  }
  const { connected, disconnected, send } = useSocket((m) => {
    refresh();
    if (m.type !== "event") pending?.push(m);
    apply(m);
  }, resume);
  useWatch(send, connected, () => live.value, page);

  return { live, shownDay, clock, rows, partials, convs, status, lives, ready, going, connected, disconnected, doneTo, reload: load };
}
