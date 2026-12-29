import type { EpisodeDetail } from "./api.ts";

export interface EpisodeTrack {
  device: string;
  from: number;
  to: number;
  member?: string;
}

// A player window is always for one recorder. Only use a session-wide track when every
// member agrees. A conflicting or missing source stays accessible on its original page.
export function episodeTracks(ep: EpisodeDetail) {
  const parts = new Map<string, EpisodeTrack>();
  const members = new Map(ep.members.map((m) => [m.id, m.device]));
  const devices = new Set([ep.device, ...members.values(), ...ep.rows.map((r) => r.source),
    ...ep.segments.flatMap((s) => [s.device, ...s.rows.map((r) => r.source)])].filter(Boolean));
  for (const seg of ep.segments) {
    const sources = new Set([members.get(seg.conv_id), seg.device, ...seg.rows.map((r) => r.source)].filter(Boolean));
    if (sources.size > 1 || seg.rows.some((r) => r.conv_id && r.conv_id !== seg.conv_id)) continue;
    const device = [...sources][0] ?? (devices.size === 1 && ep.device);
    const from = Date.parse(seg.start), to = Date.parse(seg.end);
    if (device && to > from) parts.set(seg.conv_id, { member: seg.conv_id, from, to, device });
  }
  const whole: EpisodeTrack | null = ep.device && devices.size === 1 && parts.size === ep.segments.length
    ? { device: ep.device, from: Date.parse(ep.start), to: Date.parse(ep.end) }
    : null;
  return { whole, parts };
}

export function episodeTrackAt(tracks: ReturnType<typeof episodeTracks>, at: number, member?: string) {
  if (tracks.whole) return tracks.whole;
  if (member) return tracks.parts.get(member);
  const hits = [...tracks.parts.values()].filter((part) => at >= part.from && at < part.to);
  return hits.length === 1 ? hits[0] : undefined;
}
