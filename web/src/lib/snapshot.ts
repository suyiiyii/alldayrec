import { zoneKey } from "./time.ts";
// Account-scoped lightweight SWR list snapshots in localStorage.
// Isolated by server origin + opaque server-set `lr_scope` cookie (or "demo" in demo build).
// Only stores slim list-rendering fields: never audio, clips, transcripts, or large detail blocks.
import type { Conversation, Due, Speaker } from "./api.ts";

export const SNAPSHOT_PREFIX = "alldayrec:snap:v1:";
export const SCOPE_COOKIE = "lr_scope";
export const MAX_ENTRY_BYTES = 64 * 1024;
export const MAX_TOTAL_BYTES = 128 * 1024;
export const MAX_TIMELINE_ITEMS = 30;
export const MAX_SPEAKERS = 120;
const MAX_TITLE_CHARS = 120;
const MAX_GIST_CHARS = 240;
const MAX_TODO_CHARS = 160;
const SCHEMA_VERSION = 2;

export interface StorageLike {
  readonly length: number;
  key(index: number): string | null;
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

export interface SnapshotEnv {
  origin?: string;
  cookie?: string;
  mode?: string;
  storage?: StorageLike | null;
  now?: () => number;
}

export interface TimelineSnapshot {
  items: Conversation[];
  tags: [string, number][];
  due: Due[];
}

export interface SpeakersSnapshot {
  cards: Speaker[];
  names: string[];
  others: number;
}

interface Envelope<T> {
  v: number;
  savedAt: number;
  data: T;
}

function getStorage(env?: SnapshotEnv): StorageLike | null {
  if (env && "storage" in env) return env.storage ?? null;
  try {
    return typeof localStorage !== "undefined" ? localStorage : null;
  } catch {
    return null;
  }
}

export function readCookie(cookieHeader: string, name: string): string {
  for (const part of cookieHeader.split(";")) {
    const eq = part.indexOf("=");
    if (eq <= 0) continue;
    if (part.slice(0, eq).trim() === name) {
      return part.slice(eq + 1).trim();
    }
  }
  return "";
}

export function resolveScope(env?: SnapshotEnv): { origin: string; account: string } | null {
  const origin = (
    env?.origin ?? (typeof location !== "undefined" ? location.origin : "")
  )
    .trim()
    .replace(/\/+$/, "");
  if (!origin || origin === "null") return null;
  const mode = env?.mode ?? (typeof import.meta !== "undefined" ? import.meta.env?.MODE : undefined);
  if (mode === "demo") return { origin, account: "demo" };
  const cookie = env?.cookie ?? (typeof document !== "undefined" ? document.cookie : "");
  const account = readCookie(cookie, SCOPE_COOKIE);
  if (!account || !/^[A-Za-z0-9_-]{4,64}$/.test(account)) return null;
  return { origin, account };
}

function scopePrefix(origin: string, account: string): string {
  return `${SNAPSHOT_PREFIX}${encodeURIComponent(origin)}:${account}:`;
}

export function snapshotKey(origin: string, account: string, page: "timeline" | "speakers"): string {
  return `${scopePrefix(origin, account)}utc2:${zoneKey()}:${page}`;
}

function byteLength(text: string): number {
  if (typeof TextEncoder !== "undefined") return new TextEncoder().encode(text).length;
  return text.length * 2;
}

function snapshotKeys(storage: StorageLike): string[] {
  const keys: string[] = [];
  try {
    for (let i = 0; i < storage.length; i++) {
      const k = storage.key(i);
      if (k && k.startsWith(SNAPSHOT_PREFIX)) keys.push(k);
    }
  } catch {
    return [];
  }
  return keys;
}

/** Remove all cached snapshots across every server/account (used on logout, 401, or account switch). */
export function clearAllSnapshots(env?: SnapshotEnv): void {
  const storage = getStorage(env);
  if (!storage) return;
  for (const k of snapshotKeys(storage)) {
    try {
      storage.removeItem(k);
    } catch {}
  }
}

/** Purge snapshots belonging to any other server/account scope so stale accounts can never linger. */
export function pruneForeignSnapshots(origin: string, account: string, storage: StorageLike): void {
  const keep = scopePrefix(origin, account);
  for (const k of snapshotKeys(storage)) {
    if (!k.startsWith(keep)) {
      try {
        storage.removeItem(k);
      } catch {}
    }
  }
}

export function slimConversation(c: Conversation): Conversation {
  return {
    id: c.id,
    ...(c.kind ? { kind: c.kind } : {}),
    ...(c.other_recordings?.length ? {
      device: c.device,
      other_recordings: c.other_recordings.map(({ id, device }) => ({ id, device })),
    } : {}),
    ...(c.episode_id ? { episode_id: c.episode_id } : {}),
    ...(c.member_count !== undefined ? { member_count: c.member_count } : {}),
    ...(c.interruption_count !== undefined ? { interruption_count: c.interruption_count } : {}),
    ...(c.member_ids?.length ? { member_ids: c.member_ids.slice(0, 12) } : {}),
    start: c.start,
    end: c.end,
    ...(c.start_local && { start_local: c.start_local }),
    ...(c.end_local && { end_local: c.end_local }),
    participants: (c.participants ?? []).slice(0, 12),
    sentences: c.sentences,
    ...(c.speech_s !== undefined ? { speech_s: c.speech_s } : {}),
    ...(c.sounds ? { sounds: c.sounds } : {}),
    summary: c.summary
      ? {
          conversation: c.summary.conversation,
          status: c.summary.status,
          ...(c.summary.title ? { title: c.summary.title.slice(0, MAX_TITLE_CHARS) } : {}),
          ...(c.summary.summary ? { summary: c.summary.summary.slice(0, MAX_GIST_CHARS) } : {}),
          ...(c.summary.important_short ? { important_short: true } : {}),
          ...(c.summary.media_share !== undefined ? { media_share: c.summary.media_share } : {}),
        }
      : null,
  };
}

export function slimDue(d: Due): Due {
  return {
    id: d.id,
    conv: d.conv,
    ...(d.episode_id ? { episode_id: d.episode_id } : {}),
    ...(d.source_conv ? { source_conv: d.source_conv } : {}),
    text: d.text.slice(0, MAX_TODO_CHARS),
    ...(d.revised ? { revised: true } : d.short ? { short: d.short.slice(0, MAX_TITLE_CHARS) } : {}),
    due: d.due ?? null,
    due_date: d.due_date,
    due_certainty: d.due_certainty ?? null,
    age_days: d.age_days,
    stale: d.stale,
    title: d.title ? d.title.slice(0, MAX_TITLE_CHARS) : null,
    ...(d.with ? { with: d.with.slice(0, 6) } : {}),
    mark: d.mark ?? null,
  };
}

export function slimSpeaker(s: Speaker): Speaker {
  const first = s.samples?.[0];
  return {
    id: s.id,
    name: s.name,
    count: s.count,
    speech_s: s.speech_s,
    last: s.last,
    samples: first?.title
      ? [
          {
            conv: first.conv,
            label: first.label,
            start: first.start,
            title: first.title.slice(0, MAX_TITLE_CHARS),
            points: [],
          },
        ]
      : [],
    co: [],
    called: [],
    suggested: [],
  };
}

function enforceTotalBudget(storage: StorageLike, preserveKey: string, incomingBytes: number): void {
  const entries: { key: string; bytes: number; savedAt: number }[] = [];
  let total = incomingBytes;
  for (const k of snapshotKeys(storage)) {
    if (k === preserveKey) continue;
    try {
      const raw = storage.getItem(k);
      if (!raw) continue;
      const bytes = byteLength(raw);
      let savedAt = 0;
      try {
        savedAt = Number((JSON.parse(raw) as Partial<Envelope<unknown>>).savedAt) || 0;
      } catch {}
      entries.push({ key: k, bytes, savedAt });
      total += bytes;
    } catch {}
  }
  entries.sort((a, b) => a.savedAt - b.savedAt);
  for (const e of entries) {
    if (total <= MAX_TOTAL_BYTES) break;
    try {
      storage.removeItem(e.key);
      total -= e.bytes;
    } catch {}
  }
}

function readEnvelope<T>(page: "timeline" | "speakers", env?: SnapshotEnv): T | null {
  const storage = getStorage(env);
  const scope = resolveScope(env);
  if (!storage || !scope) return null;
  pruneForeignSnapshots(scope.origin, scope.account, storage);
  const key = snapshotKey(scope.origin, scope.account, page);
  try {
    const raw = storage.getItem(key);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<Envelope<T>>;
    if (parsed?.v !== SCHEMA_VERSION || !parsed.data || typeof parsed.data !== "object") {
      storage.removeItem(key);
      return null;
    }
    return parsed.data;
  } catch {
    try {
      storage.removeItem(key);
    } catch {}
    return null;
  }
}

function writeRaw(page: "timeline" | "speakers", json: string, env?: SnapshotEnv): boolean {
  const storage = getStorage(env);
  const scope = resolveScope(env);
  if (!storage || !scope) return false;
  pruneForeignSnapshots(scope.origin, scope.account, storage);
  const key = snapshotKey(scope.origin, scope.account, page);
  const bytes = byteLength(json);
  if (bytes > MAX_ENTRY_BYTES) {
    try {
      storage.removeItem(key);
    } catch {}
    return false;
  }
  enforceTotalBudget(storage, key, bytes);
  try {
    storage.setItem(key, json);
    return true;
  } catch {
    return false;
  }
}

function removePage(page: "timeline" | "speakers", env?: SnapshotEnv): void {
  const storage = getStorage(env);
  const scope = resolveScope(env);
  if (!storage || !scope) return;
  try {
    storage.removeItem(snapshotKey(scope.origin, scope.account, page));
  } catch {}
}

export function readTimelineSnapshot(env?: SnapshotEnv): TimelineSnapshot | null {
  const data = readEnvelope<Partial<TimelineSnapshot>>("timeline", env);
  if (!data || !Array.isArray(data.items) || !Array.isArray(data.tags) || !Array.isArray(data.due)) {
    return null;
  }
  return { items: data.items, tags: data.tags, due: data.due };
}

export function writeTimelineSnapshot(
  snap: TimelineSnapshot,
  env?: SnapshotEnv,
  maxBytes = MAX_ENTRY_BYTES,
): boolean {
  const items = snap.items.slice(0, MAX_TIMELINE_ITEMS).map(slimConversation);
  const tags: [string, number][] = snap.tags.slice(0, 40).map(([k, n]) => [String(k).slice(0, 40), Number(n) || 0]);
  const due = snap.due.slice(0, 20).map(slimDue);
  const now = env?.now ?? Date.now;
  let count = items.length;
  let dueCount = due.length;
  for (;;) {
    const payload: Envelope<TimelineSnapshot> = {
      v: SCHEMA_VERSION,
      savedAt: now(),
      data: { items: items.slice(0, count), tags, due: due.slice(0, dueCount) },
    };
    const json = JSON.stringify(payload);
    if (byteLength(json) <= maxBytes) {
      if (count === 0) {
        removePage("timeline", env);
        return false;
      }
      return writeRaw("timeline", json, env);
    }
    if (count > 1) count = Math.max(1, Math.floor(count * 0.75));
    else if (dueCount > 0) dueCount = 0;
    else {
      removePage("timeline", env);
      return false;
    }
  }
}

export function clearTimelineSnapshot(env?: SnapshotEnv): void {
  removePage("timeline", env);
}

export function readSpeakersSnapshot(env?: SnapshotEnv): SpeakersSnapshot | null {
  const data = readEnvelope<Partial<SpeakersSnapshot>>("speakers", env);
  if (!data || !Array.isArray(data.cards) || !Array.isArray(data.names) || typeof data.others !== "number") {
    return null;
  }
  return { cards: data.cards, names: data.names, others: data.others };
}

export function writeSpeakersSnapshot(
  snap: SpeakersSnapshot,
  env?: SnapshotEnv,
  maxBytes = MAX_ENTRY_BYTES,
): boolean {
  const cards = snap.cards.slice(0, MAX_SPEAKERS).map(slimSpeaker);
  const names = snap.names.slice(0, MAX_SPEAKERS).map((n) => String(n).slice(0, 80));
  const others = Number(snap.others) || 0;
  const now = env?.now ?? Date.now;
  let cardCount = cards.length;
  let nameCount = names.length;
  for (;;) {
    const payload: Envelope<SpeakersSnapshot> = {
      v: SCHEMA_VERSION,
      savedAt: now(),
      data: { cards: cards.slice(0, cardCount), names: names.slice(0, nameCount), others },
    };
    const json = JSON.stringify(payload);
    if (byteLength(json) <= maxBytes) {
      if (cardCount === 0 && nameCount === 0) {
        removePage("speakers", env);
        return false;
      }
      return writeRaw("speakers", json, env);
    }
    if (cardCount > 1) cardCount = Math.max(1, Math.floor(cardCount * 0.75));
    else if (nameCount > 1) nameCount = Math.max(1, Math.floor(nameCount * 0.75));
    else {
      removePage("speakers", env);
      return false;
    }
  }
}

export function clearSpeakersSnapshot(env?: SnapshotEnv): void {
  removePage("speakers", env);
}

// Expose a global hook so the native app shell can trigger an immediate snapshot wipe on logout / account switch.
if (typeof globalThis !== "undefined") {
  (globalThis as { __alldayrecClearSnapshots?: () => void }).__alldayrecClearSnapshots = () =>
    clearAllSnapshots();
}
