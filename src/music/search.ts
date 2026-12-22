// Music search for the non-macOS fallback: songs, albums and artists from the
// TSX library, shown in a command-palette-style panel opened from the title
// bar. (macOS keeps the same search in Swift, inside NexMusicSearch.swift.)

import { computed, signal } from "nsh";
import { tracks, type Track } from "./store";

export const musicSearchOpen = signal(false);
export const musicSearchQuery = signal("");

export function openMusicSearch() {
  musicSearchQuery.set("");
  musicSearchOpen.set(true);
}

export function closeMusicSearch() {
  if (musicSearchOpen()) musicSearchOpen.set(false);
  if (musicSearchQuery()) musicSearchQuery.set("");
}

export interface MusicSearchItem {
  key: string;
  section: "Songs" | "Albums" | "Artists";
  title: string;
  subtitle: string;
  trackId: string;
}

function trackSubtitle(track: Track): string {
  if (track.artist && track.album) return `${track.artist} — ${track.album}`;
  return track.artist || track.album || "Local file";
}

function groupBy(list: Track[], keyOf: (track: Track) => string, fallback: string): [string, Track[]][] {
  const groups = new Map<string, Track[]>();
  for (const track of list) {
    const raw = keyOf(track).trim();
    const key = raw || fallback;
    const group = groups.get(key);
    if (group) group.push(track);
    else groups.set(key, [track]);
  }
  return [...groups.entries()].sort((a, b) => a[0].toLowerCase().localeCompare(b[0].toLowerCase()));
}

export const musicSearchResults = computed<MusicSearchItem[]>(() => {
  const all = tracks();
  const q = musicSearchQuery().trim().toLowerCase();
  const match = (text: string) => !q || text.toLowerCase().includes(q);
  const items: MusicSearchItem[] = [];

  const songs = all.filter((t) => match(`${t.title} ${t.artist} ${t.album}`));
  for (const track of songs.slice(0, 8)) {
    items.push({
      key: `track:${track.id}`,
      section: "Songs",
      title: track.title,
      subtitle: trackSubtitle(track),
      trackId: track.id,
    });
  }

  const albums = groupBy(all, (t) => t.album, "Unknown Album").filter(([title, list]) =>
    match(`${title} ${list.find((t) => t.artist)?.artist ?? "Unknown Artist"}`),
  );
  for (const [title, list] of albums.slice(0, 4)) {
    const artist = list.find((t) => t.artist)?.artist ?? "Unknown Artist";
    const count = list.length;
    items.push({
      key: `album:${title}`,
      section: "Albums",
      title,
      subtitle: `${artist} · ${count} ${count === 1 ? "song" : "songs"}`,
      trackId: list[0].id,
    });
  }

  const artists = groupBy(all, (t) => t.artist, "Unknown Artist").filter(([name]) => match(name));
  for (const [name, list] of artists.slice(0, 3)) {
    const count = list.length;
    items.push({
      key: `artist:${name}`,
      section: "Artists",
      title: name,
      subtitle: `${count} ${count === 1 ? "song" : "songs"}`,
      trackId: list[0].id,
    });
  }
  return items;
});
