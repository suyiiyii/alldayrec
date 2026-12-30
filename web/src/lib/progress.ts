import { t } from "../i18n.ts";
import { caughtUp, type DeviceStatus, type Row } from "./api.ts";

export const showLiveLag = (d: DeviceStatus) => !!d.recording && !d.import_progress;

export const importLine = (d: DeviceStatus) => {
  const p = d.import_progress;
  return p
    ? t("progress.importAudio", {
        done: Number((p.done_s / 60).toFixed(1)),
        total: Number((p.total_s / 60).toFixed(1)),
      })
    : "";
};

// Drafts follow speech while finals catch up. Look at the gap to the first draft, not the age
// of the last final alone. Imports and standby recorders do not supply live captions.
export function catchingUp(d: DeviceStatus, from: string, rows: Row[]) {
  if (!from || d.import_progress || d.standby) return false;
  // A recording pause can put the next draft hours away with very little audio left.
  if (d.left_s != null && caughtUp(d)) return false;
  const start = Date.parse(from);
  let draft = Infinity;
  for (const r of rows) {
    if (r.state !== "draft" || r.source !== d.device) continue;
    const at = Date.parse(r.start);
    if (at >= start) draft = Math.min(draft, at);
  }
  const end = draft === Infinity ? Date.parse(d.received_to ?? "") : draft;
  return end - start >= 3 * 60_000;
}
