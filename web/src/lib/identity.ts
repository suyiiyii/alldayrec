// name remains the immutable key used by transcript and profile URLs. Never resolve by display name.
export interface Identity {
  id: string;
  name: string;
  display_name: string;
  nickname: string;
  role: string;
  parent_id: string | null;
  feedback_id: number | null;
  root_id: string;
}

export function caption(person: Identity) {
  return [
    person.display_name,
    person.nickname,
    person.role,
    person.name === person.display_name ? "" : person.name,
  ].filter(Boolean).join(" · ");
}
