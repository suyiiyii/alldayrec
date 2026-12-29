import { reactive, ref } from "vue";
import { t } from "../i18n.ts";
import { ApiError, post, type AutoMark, type Due, type Mark, type TodoGate } from "./api.ts";
import { clearTimelineSnapshot } from "./snapshot.ts";
import { toast } from "./toast.ts";

// 完成 / 不对 / 收起 on todos by id (server db.todo_id) and the undo. A mark set on this page wins over the one a todo came
// with, so every list (they show open todos only) and the conversation page change at once, and an undo brings a
// todo back where it was
export const marks = reactive<Record<string, Mark | null>>({});
type Markable = { id?: string; mark?: Mark | null };
export const markOf = (t: Markable) => (t.id && t.id in marks ? marks[t.id] : (t.mark ?? null));
export const open = <T extends Markable>(ts: T[]) => ts.filter((t) => !markOf(t));

// Stale items stay reachable on /todos but must not count as active reminders.
export const recentDue = (items: Due[]) => open(items).filter((x) => !x.stale);
export const bulkLimit = 500; // /api/todos/marks
export const listRevision = ref(0);
export const markConflict = ref(0);

export async function setMarks(ids: string[], mark: Mark | null, previous?: Mark | null) {
  const one = `/api/todos/${encodeURIComponent(ids[0])}/mark`;
  try {
    // A stale toast must not undo a different action from another page or device.
    if (mark === null) {
      if (!previous) throw new Error(t("todoMarks.changed"));
      await post("/api/todos/marks", { ids, mark, if_mark: previous });
    } else if (ids.length > 1) await post("/api/todos/marks", { ids, mark });
    else await post(one, { mark }, "PUT");
  } catch (e) {
    if (e instanceof ApiError && e.status === 409) {
      for (const id of ids) if (marks[id] === (previous ?? null)) delete marks[id];
      clearTimelineSnapshot();
      markConflict.value++;
      listRevision.value++;
      throw new Error(t("todoMarks.changed"));
    }
    throw e;
  }
  for (const id of ids) marks[id] = mark;
  clearTimelineSnapshot();
  listRevision.value++;
}

export const dismissEarlier = (items: Due[]) => {
  const ids = open(items).filter((x) => x.stale).slice(0, bulkLimit).map((x) => x.id);
  if (!ids.length) return Promise.resolve();
  return markWithUndo(ids, "dismiss", t("todos.dismissedCount", ids.length));
};

// the undo of a todo's automatic marks (server db.undo_auto): it is open again. The marks undone here, by the todo
// and the evidence (another todo on the same sentence stays; a later mark, on a newer sentence, shows again), for the
// lists until they load again
const markKey = (id: string, a: AutoMark) => [id, a.kind, a.conv, a.sentence ?? a.at, a.judged_at].join("|");
const undone = reactive(new Set<string>());
export const autoUndone = (id?: string, a?: AutoMark | null) => !!id && !!a && undone.has(markKey(id, a));
export async function undoAuto(id: string, a: AutoMark) {
  await post(`/api/todos/${encodeURIComponent(id)}/auto`, undefined, "DELETE");
  undone.add(markKey(id, a));
}

// marked, and a toast saying so with 撤销
export async function markWithUndo(ids: string[], mark: Mark, msg: string) {
  await setMarks(ids, mark);
  toast(msg, {
    undo: () =>
      void setMarks(ids, null, mark).then(
        () => toast(t("common.undone")),
        (e: Error) => toast(e.message),
      ),
  });
}

// Restored state for todos folded by todo_gate (PUT/DELETE /api/todos/{id}/restore).
// A local change wins until reload so restore and undo move items between folded and main lists at once.
export const restored = reactive<Record<string, boolean>>({});
type Gateable = { id?: string; gate?: TodoGate | null };
export const restoredOf = (item: Gateable) =>
  item.id && item.id in restored ? restored[item.id] : !!item.gate?.restored;
export const isFolded = (item: Gateable, gateOn: boolean) =>
  gateOn && item.gate?.decision === "fold" && !restoredOf(item);

export function gateReasonKey(g?: TodoGate | null): string {
  if (!g) return "conv.gate.folded";
  if (g.l0_rule === "l0_due_now") return "conv.gate.l0DueNow";
  if (g.l0_rule === "l0_same_conv_dup") return "conv.gate.l0SameConvDup";
  if (g.l0_rule === "l0_cross_conv_repeat") return "conv.gate.l0CrossConvRepeat";
  if (g.audience === "ai_command" || g.audience === "media_or_test") return "conv.gate.aiOrMedia";
  if (g.status === "closed_or_state") return "conv.gate.closed";
  if (g.relation === "third_party") return "conv.gate.thirdParty";
  if (g.horizon === "immediate") return "conv.gate.immediate";
  if (g.specificity === "vague") return "conv.gate.vague";
  return "conv.gate.folded";
}

// Suppress duplicate reason prose for L0 rules (the localized tag already describes the rule in any UI language).
export const showGateReason = (g: TodoGate | null | undefined, label: string) =>
  Boolean(g && !g.l0_rule && g.reason && g.reason !== label);

export async function setRestored(id: string, on: boolean) {
  await post(`/api/todos/${encodeURIComponent(id)}/restore`, undefined, on ? "PUT" : "DELETE");
  restored[id] = on;
}

export async function restoreWithUndo(id: string, msg: string) {
  await setRestored(id, true);
  toast(msg, {
    undo: () =>
      void setRestored(id, false).then(
        () => toast(t("common.undone")),
        (e: Error) => toast(e.message),
      ),
  });
}
