// Only the selected copy goes to a review recipient. No transcript, device or
// recording identifier is needed, including for a live draft that disappears.
export const feedbackPath = "/api/recognition-feedback";
export type FeedbackPolicy = { mode: "local" } | {
  mode: "text";
  purpose: "recognition_review_v1";
  retention_days: number;
  grant: string;
};

export function checkPolicy(value: FeedbackPolicy): FeedbackPolicy {
  if (value?.mode === "local") return value;
  if (value?.mode === "text" && value.purpose === "recognition_review_v1" &&
      Number.isSafeInteger(value.retention_days) && value.retention_days > 0 &&
      typeof value.grant === "string" && value.grant.length > 0) return value;
  throw new Error("Unknown feedback policy");
}

export function previewCopy(note: string, sentence: string | undefined, include: boolean) {
  const text = note.trim();
  if (!text || text.length > 2000) return null;
  if (!include) return { note: text };
  return sentence?.trim() && sentence.length <= 4000 ? { note: text, sentence } : null;
}

export function approvedCopy(policy: FeedbackPolicy, copy: ReturnType<typeof previewCopy>, consent: boolean) {
  if (policy.mode !== "text" || !copy || consent !== true) return null;
  return { grant: policy.grant, consent: true, note: copy.note, ...(copy.sentence && { sentence: copy.sentence }) };
}
