// A preference or event is a fact with a category. "fact" on its own would fetch all three.
export const kinds = ["fact", "preference", "event", "project", "todo", "decision"] as const;
export type MemoryKind = (typeof kinds)[number];
export interface Evidence {
  conversation: string;
  at?: string | null;
  sentence_id?: string | null;
  quote?: string | null;
}
export interface MemoryItem {
  id: string;
  kind: "fact" | "project" | "todo" | "decision";
  text: string;
  active: boolean;
  manual: boolean;
  revised?: boolean; // wording changed, independent of edits to sources or links
  outcome?: "unknown" | "user_marked_done" | "auto_done" | "auto_dropped";
  effective_at?: string | null;
  details: {
    category?: "fact" | "event" | "preference";
    subject?: string;
    object?: string;
    scope?: "single_session" | "multiple_sessions";
    link_basis?: "mention" | "scoped";
    change?: "paused" | "rescheduled" | "cancelled" | "replaced";
    basis?: "explicit" | "reported" | "inferred";
    rationale?: string;
    reason?: string;
    alternatives?: string[];
    owner?: string;
    due?: string;
  };
  state?: string | null;
  mark?: string | null;
  sources: Evidence[];
  members?: string[];
  supersedes?: string | null;
  superseded_by?: string[];
}

export const category = (item: MemoryItem): MemoryKind =>
  item.kind === "fact" && (item.details.category === "event" || item.details.category === "preference")
    ? item.details.category
    : item.kind;

export interface MemoryQuery {
  kind: MemoryKind;
  offset: number;
  project?: { id: string; text: string; returnOffset: number };
  linked?: { id: string; back: MemoryQuery };
}

export const pageSize = 12;
export function memoryParams(query: MemoryQuery): Record<string, string> {
  if (query.linked) return { id: query.linked.id };
  const params: Record<string, string> = { offset: String(query.offset), limit: String(pageSize + 1) };
  if (query.project) params.project = query.project.id;
  else params.kind = query.kind === "fact" ? "plain_fact" : query.kind;
  return params;
}

export function memoryPage(items: MemoryItem[], query: MemoryQuery) {
  if (query.linked) return { items: items.filter((item) => item.id === query.linked?.id), more: false };
  // Count raw rows for paging. The project itself also appears in its member query.
  const page = items.slice(0, pageSize).filter((item) =>
    query.project ? item.id !== query.project.id : category(item) === query.kind,
  );
  return { items: page, more: items.length > pageSize };
}

export function statusKey(item: MemoryItem): string {
  const state = item.state ?? item.mark;
  if (state === "wrong") return "memory.wrong";
  if (state === "dismiss") return "memory.dismissed";
  if (state === "auto_stale") return "memory.autoStale";
  // Old servers expose only state. A supplied outcome takes precedence over those legacy signals.
  switch (item.outcome ?? state) {
    case "user_marked_done":
    case "done": return "memory.done";
    case "auto_done": return "memory.autoDone";
    case "auto_dropped": return "memory.autoDropped";
    default: return "memory.unknown";
  }
}

export function basisKeys(item: MemoryItem): string[] {
  const { basis, scope, link_basis, change } = item.details;
  const keys: string[] = [];
  if (item.revised) keys.push("memory.revised");
  else if (item.manual) keys.push("memory.manual");
  if (basis === "reported" || basis === "inferred" || (basis === "explicit" && !item.revised)) {
    keys.push("memory." + basis);
    if (basis === "inferred" && (scope === "single_session" || scope === "multiple_sessions")) {
      keys.push("memory." + scope);
    }
  }
  if (link_basis === "mention" || link_basis === "scoped") keys.push("memory." + link_basis);
  if (!item.revised && (change === "paused" || change === "rescheduled" || change === "cancelled" || change === "replaced")) {
    keys.push("memory." + change);
  }
  if (!item.active) keys.push("memory.retired");
  if (item.superseded_by?.length) keys.push("memory.superseded");
  return keys;
}

export function evidenceTime(ref: Evidence) {
  // The conversation view accepts local sentence timestamps, never the quote or memory text.
  return ref.at && /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?$/.test(ref.at) ? ref.at : "";
}

// Only an HTTP status requested and received for one account may enable memory.
// A WebSocket stays authenticated to its original account even if another tab signs in.
export function memoryAccess(account: () => string, publish: (scope: string | null) => void) {
  let generation = 0;
  let grant: string | null = null;
  function clear() {
    generation++;
    grant = null;
    publish(null);
  }
  function check() {
    if (grant !== null && grant !== account()) clear();
  }
  async function refresh<T extends { memory_capture?: boolean }>(readStatus: () => Promise<T>) {
    check();
    const request = ++generation;
    let owner = account();
    try {
      let reply = await readStatus();
      if (request !== generation) return;
      // First load can set lr_scope. Confirm it with a new request. A standalone
      // single-tenant server with no cookie at either end can use the empty scope.
      if (!owner && account() && reply.memory_capture === true) {
        owner = account();
        reply = await readStatus();
        if (request !== generation) return;
      }
      if (owner !== account()) {
        clear();
        return;
      }
      grant = reply.memory_capture === true ? owner : null;
      publish(grant);
      return reply;
    } catch {
      if (request === generation) clear();
    }
  }
  return { refresh, check, clear };
}
