import type { Conversation } from "./api.ts";

// Only collapse directly matched cards. Keep both original IDs and the raw page
// boundary: when the next page arrives it can contain another capture of the last card.
export function foldRecordings(cards: Conversation[]): Conversation[] {
  const represented = new Set<string>();
  return cards.filter((card) => {
    if (represented.has(card.id)) return false;
    for (const source of card.other_recordings ?? []) represented.add(source.id);
    return true;
  });
}

// A late upload, split or deletion invalidates the association in both directions.
export function invalidateRecording(cards: Conversation[], id: string) {
  for (const card of cards) {
    if (card.id === id) delete card.other_recordings;
    else if (card.other_recordings) card.other_recordings = card.other_recordings.filter((r) => r.id !== id);
  }
}
