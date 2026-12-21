// Cover-art placeholders for tracks without embedded art: a themed
// gradient picked from the track's id, so a track keeps its colour.

import { color, type ColorToken } from "../ui";

const PAIRS: [ColorToken, ColorToken][] = [
  ["toggle-on", "ring"],
  ["status-done", "status-working"],
  ["status-blocked", "status-error"],
  ["chart-1", "chart-2"],
  ["status-working", "toggle-on"],
  ["ring", "status-done"],
];

export function trackGradient(id: string): string {
  let hash = 0;
  for (let i = 0; i < id.length; i++) hash = (hash * 31 + id.charCodeAt(i)) >>> 0;
  const [a, b] = PAIRS[hash % PAIRS.length];
  return `linear-gradient(135deg, ${color(a)} 0%, ${color(b)} 100%)`;
}

/** The cover's letter: the title's first character, or "M" when empty. */
export function trackInitial(title: string): string {
  const t = title.trim();
  return t ? Array.from(t)[0].toUpperCase() : "M";
}
