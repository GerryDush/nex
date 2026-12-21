// The local music library and the player that plays it:
//
// - the library is a list of local audio files (path, tags), kept in
//   Storage under "nex.music.library.v1";
// - the player owns one NSH `AudioPlayer` at a time, recreated for each
//   track and disposed when another starts or the app removes it. Its
//   events update the signals the music interface reads.
//
// Everything here lives outside any component: closing the music view
// never stops the music.

import { AudioPlayer, computed, platform, signal, Storage } from "nsh";
import { Nex } from "nex-native";
import { showToast } from "../state/toasts";
import {
  hasPreciseAudioPlayer,
  needsPreciseAudio,
  NexPreciseAudioPlayer,
  type MusicAudioPlayer,
} from "./nativeAudio";

export interface Track {
  /** Stable id: the file's absolute path. */
  id: string;
  path: string;
  title: string;
  artist: string;
  album: string;
  /** Milliseconds since the Unix epoch. */
  addedAt: number;
  /** The cached cover image's file path, when the file has embedded art. */
  cover: string | null;
}

export type RepeatMode = "off" | "all" | "one";

interface NativeMeta {
  path: string;
  title: string;
  artist: string;
  album: string;
  cover?: string | null;
}

interface LibraryDoc {
  version?: number;
  tracks?: unknown;
}

interface PlayerDoc {
  volume?: unknown;
  repeat?: unknown;
  shuffle?: unknown;
}

const LIBRARY_KEY = "nex.music.library.v1";
const PLAYER_KEY = "nex.music.player.v1";

export const tracks = signal<Track[]>([]);
export const trackQuery = signal("");

/** The tracks the sidebar lists: those matching the search, in library order. */
export const visibleTracks = computed(() => {
  const q = trackQuery().trim().toLowerCase();
  const all = tracks();
  if (!q) return all;
  return all.filter((t) => `${t.title} ${t.artist} ${t.album} ${t.path}`.toLowerCase().includes(q));
});

export type MusicSection = "discover" | "songs" | "albums" | "artists";

/** The sidebar section the music view shows (macOS). */
export const musicSection = signal<MusicSection>("discover");

/** Whether the floating player bar is expanded into the now-playing view. */
export const nowPlayingOpen = signal(false);

/** Switches section and closes an open now-playing view. */
export function setMusicSection(section: MusicSection) {
  musicSection.set(section);
  nowPlayingOpen.set(false);
}

export function isMusicSection(value: unknown): value is MusicSection {
  return value === "discover" || value === "songs" || value === "albums" || value === "artists";
}

export const currentTrackId = signal<string | null>(null);
export const isPlaying = signal(false);
export const isBuffering = signal(false);
export const position = signal(0);
export const duration = signal(NaN);
export const volume = signal(0.8);
export const repeatMode = signal<RepeatMode>("off");
export const shuffleMode = signal(false);
export const lyrics = signal<string | null>(null);
export const playerError = signal<string | null>(null);

export const currentTrack = computed<Track | null>(() => {
  const id = currentTrackId();
  return id == null ? null : (tracks().find((t) => t.id === id) ?? null);
});

// --- Native storage -----------------------------------------------------------

function basename(path: string): string {
  const clean = path.replace(/\\/g, "/").replace(/\/+$/, "");
  const name = clean.slice(clean.lastIndexOf("/") + 1);
  const dot = name.lastIndexOf(".");
  return (dot > 0 ? name.slice(0, dot) : name) || "Unknown Track";
}

function messageOf(error: unknown): string {
  if (error && typeof error === "object" && "message" in error && typeof (error as { message: unknown }).message === "string") {
    return (error as { message: string }).message;
  }
  return String(error);
}

function cleanTrack(raw: unknown, now: number): Track | null {
  if (!raw || typeof raw !== "object") return null;
  const r = raw as Record<string, unknown>;
  const path = typeof r.path === "string" ? r.path : "";
  if (!path) return null;
  return {
    id: path,
    path,
    title: typeof r.title === "string" && r.title.trim() ? r.title.trim() : basename(path),
    artist: typeof r.artist === "string" ? r.artist : "",
    album: typeof r.album === "string" ? r.album : "",
    addedAt: typeof r.addedAt === "number" ? r.addedAt : now,
    cover: typeof r.cover === "string" && r.cover ? r.cover : null,
  };
}

function dedupe(list: Track[]): Track[] {
  const seen = new Set<string>();
  return list.filter((t) => (seen.has(t.id) ? false : (seen.add(t.id), true)));
}

function persistLibrary() {
  const doc: LibraryDoc = { version: 1, tracks: tracks() };
  Storage.setItem(LIBRARY_KEY, JSON.stringify(doc)).catch(() => {});
}

function persistPlayer() {
  const doc: PlayerDoc = { volume: volume(), repeat: repeatMode(), shuffle: shuffleMode() };
  Storage.setItem(PLAYER_KEY, JSON.stringify(doc)).catch(() => {});
}

async function loadLibrary(): Promise<void> {
  try {
    const text = await Storage.getItem(LIBRARY_KEY);
    if (!text) return;
    const doc = JSON.parse(text) as LibraryDoc;
    if (!Array.isArray(doc.tracks)) return;
    const loaded = doc.tracks.map((raw) => cleanTrack(raw, 0)).filter((t): t is Track => t !== null);
    tracks.set(dedupe(loaded));
  } catch {
    // A damaged library starts empty.
  }
}

async function loadPlayer(): Promise<void> {
  try {
    const text = await Storage.getItem(PLAYER_KEY);
    if (!text) return;
    const doc = JSON.parse(text) as PlayerDoc;
    if (typeof doc.volume === "number" && Number.isFinite(doc.volume)) {
      volume.set(Math.min(1, Math.max(0, doc.volume)));
    }
    if (doc.repeat === "off" || doc.repeat === "all" || doc.repeat === "one") {
      repeatMode.set(doc.repeat);
    }
    if (typeof doc.shuffle === "boolean") {
      shuffleMode.set(doc.shuffle);
    }
  } catch {
    // Keep the defaults.
  }
}

let started = false;

/** Loads the saved library and player preferences once, at app start. On
 * macOS the Swift music store owns the library and player, so this side
 * stays idle there. */
export function startMusic(): Promise<void> {
  if (started) return Promise.resolve();
  started = true;
  if (platform.os === "macos") return Promise.resolve();
  return Promise.all([loadLibrary(), loadPlayer()]).then(() => {
    void fillMissingCovers();
  });
}

/** Reads covers (and tags) for library tracks saved without one, so an
 * older library fills in its embedded art. */
async function fillMissingCovers(): Promise<void> {
  const missing = tracks()
    .filter((t) => !t.cover)
    .map((t) => t.path);
  if (missing.length === 0) return;
  let changed = false;
  for (let i = 0; i < missing.length; i += 50) {
    try {
      const metas = (await Nex.musicMetadata(missing.slice(i, i + 50))) as NativeMeta[];
      if (!Array.isArray(metas) || metas.length === 0) continue;
      const byPath = new Map(metas.map((m) => [m.path, m]));
      tracks.update((list) =>
        list.map((t) => {
          const meta = byPath.get(t.path);
          if (!meta || !meta.cover || t.cover) return t;
          changed = true;
          return { ...t, cover: meta.cover };
        }),
      );
    } catch {
      // No metadata source here (or the files are gone): leave covers empty.
    }
  }
  if (changed) persistLibrary();
}

// --- Import -------------------------------------------------------------------

async function addPaths(paths: string[]): Promise<number> {
  const existing = new Set(tracks().map((t) => t.path));
  const fresh = paths.filter((p) => !existing.has(p));
  if (fresh.length === 0) {
    showToast({ kind: "info", title: "Already in Library", body: "Those files are already imported." }, 3000);
    return 0;
  }
  let metas: NativeMeta[] = [];
  try {
    metas = (await Nex.musicMetadata(fresh)) as NativeMeta[];
  } catch {
    // Without tags the files still import by their names.
  }
  const now = Date.now();
  const added: Track[] = [];
  for (const meta of metas) {
    if (!meta || typeof meta.path !== "string" || !meta.path || existing.has(meta.path)) continue;
    existing.add(meta.path);
    added.push({
      id: meta.path,
      path: meta.path,
      title: typeof meta.title === "string" && meta.title.trim() ? meta.title.trim() : basename(meta.path),
      artist: typeof meta.artist === "string" ? meta.artist : "",
      album: typeof meta.album === "string" ? meta.album : "",
      addedAt: now,
      cover: typeof meta.cover === "string" && meta.cover ? meta.cover : null,
    });
  }
  if (added.length === 0) {
    showToast({ kind: "error", title: "Could Not Import", body: "No readable audio files were found." });
    return 0;
  }
  tracks.update((list) => [...list, ...added]);
  persistLibrary();
  showToast({ kind: "success", title: `Imported ${added.length} ${added.length === 1 ? "track" : "tracks"}` }, 3500);
  return added.length;
}

/** Opens the system's file picker for audio files and adds them. */
export async function importMusicFiles(): Promise<void> {
  try {
    const paths = await Nex.pickMusicFiles();
    if (paths == null) return;
    await addPaths(paths);
  } catch (error) {
    showToast({ kind: "error", title: "Import Failed", body: messageOf(error) });
  }
}

/** Opens the system's folder picker and adds every audio file inside it. */
export async function importMusicFolder(): Promise<void> {
  try {
    const paths = await Nex.pickMusicFolder();
    if (paths == null) return;
    if (paths.length === 0) {
      showToast({ kind: "info", title: "No Music Found", body: "That folder has no audio files." }, 3500);
      return;
    }
    await addPaths(paths);
  } catch (error) {
    showToast({ kind: "error", title: "Import Failed", body: messageOf(error) });
  }
}

// --- Playback -----------------------------------------------------------------

let player: MusicAudioPlayer | null = null;
let stops: (() => void)[] = [];
let loadToken = 0;
let lyricsToken = 0;

function clearSubscriptions() {
  for (const stop of stops) {
    try {
      stop();
    } catch {
      // Already stopped.
    }
  }
  stops = [];
}

function disposePlayer() {
  clearSubscriptions();
  const p = player;
  player = null;
  if (p) {
    try {
      p.dispose();
    } catch {
      // Already freed.
    }
  }
}

function failPlayback(message: string) {
  isPlaying.set(false);
  isBuffering.set(false);
  playerError.set(message);
  showToast({ kind: "error", title: "Playback Error", body: message });
}

/** Loads `id` into a fresh player and plays it. Clicking the track that is
 * already loaded toggles it instead. */
export async function playTrack(id: string): Promise<void> {
  const track = tracks().find((t) => t.id === id);
  if (!track) return;
  if (id === currentTrackId() && player) {
    await togglePlay();
    return;
  }
  disposePlayer();
  const token = ++loadToken;
  currentTrackId.set(id);
  position.set(0);
  duration.set(NaN);
  playerError.set(null);
  isPlaying.set(false);
  isBuffering.set(true);
  // Lyrics load in the background (an .lrc beside the file, or embedded).
  const ltoken = ++lyricsToken;
  lyrics.set(null);
  Nex.musicLyrics(track.path)
    .then((text) => {
      if (ltoken === lyricsToken && currentTrackId() === id) lyrics.set(text ?? null);
    })
    .catch(() => {});

  let p: MusicAudioPlayer;
  try {
    p =
      needsPreciseAudio(track.path) && hasPreciseAudioPlayer()
        ? new NexPreciseAudioPlayer(track.path, { volume: volume() })
        : (new AudioPlayer(track.path, { volume: volume() }) as unknown as MusicAudioPlayer);
  } catch (error) {
    failPlayback(messageOf(error));
    return;
  }
  player = p;
  stops.push(
    p.on("load", (load) => {
      if (player === p) duration.set(load.duration);
    }),
    p.on("progress", (progress) => {
      if (player !== p) return;
      position.set(progress.currentTime);
      if (Number.isFinite(progress.duration)) duration.set(progress.duration);
    }),
    p.on("buffer", (buffer) => {
      if (player === p) isBuffering.set(buffer.buffering);
    }),
    p.on("end", () => {
      if (player === p) void handleTrackEnded(p);
    }),
    p.on("error", (error) => {
      if (player !== p) return;
      failPlayback(error.message);
    }),
  );
  try {
    await p.play();
    if (player !== p || token !== loadToken) return;
    isPlaying.set(true);
    isBuffering.set(false);
  } catch (error) {
    if (player !== p) return;
    failPlayback(messageOf(error));
  }
}

async function handleTrackEnded(p: MusicAudioPlayer) {
  isPlaying.set(false);
  const mode = repeatMode();
  if (mode === "one") {
    try {
      p.seek(0);
      position.set(0);
      await p.play();
      if (player === p) isPlaying.set(true);
    } catch (error) {
      if (player === p) failPlayback(messageOf(error));
    }
    return;
  }
  const next = neighbor(1, mode === "all" || shuffleMode());
  if (next) {
    await playTrack(next.id);
    return;
  }
  // End of the library with repeat off: stay on the last track, stopped.
  const total = duration();
  if (Number.isFinite(total)) position.set(total);
}

/** The track `step` places from the current one, wrapping when asked (or
 * when there is no current track: the first or last track). */
function neighbor(step: 1 | -1, wrap: boolean): Track | null {
  const list = tracks();
  if (list.length === 0) return null;
  const id = currentTrackId();
  const index = id == null ? -1 : list.findIndex((t) => t.id === id);
  if (index >= 0 && shuffleMode() && list.length > 1) {
    let pick = index;
    for (let tries = 0; tries < 8 && pick === index; tries++) pick = Math.floor(Math.random() * list.length);
    if (pick === index) pick = (index + 1) % list.length;
    return list[pick];
  }
  if (index < 0) {
    if (step > 0) return list[0];
    return wrap ? list[list.length - 1] : null;
  }
  let next = index + step;
  if (next < 0) next = wrap ? list.length - 1 : 0;
  if (next >= list.length) next = wrap ? 0 : list.length - 1;
  const target = list[next];
  return target && target.id !== id ? target : null;
}

/** Plays or pauses the current track; with none loaded, plays the first
 * track in the library. */
export async function togglePlay(): Promise<void> {
  const id = currentTrackId();
  if (id == null) {
    const first = tracks()[0];
    if (first) await playTrack(first.id);
    return;
  }
  if (!player) {
    await playTrack(id);
    return;
  }
  if (isPlaying()) {
    player.pause();
    isPlaying.set(false);
    return;
  }
  const p = player;
  const total = duration();
  // A lyric click while paused/ended issues seek(target) right before
  // playPause; only restart from 0 when the playhead actually sits at the end.
  const positionedBeforeEnd = Number.isFinite(total) && total > 0 && position() < total - 0.05;
  if (!positionedBeforeEnd && (p.state === "ended" || (Number.isFinite(total) && total > 0 && position() >= total - 0.05))) {
    try {
      p.seek(0);
      position.set(0);
    } catch {
      // Keep going from where it is.
    }
  }
  try {
    isBuffering.set(true);
    await p.play();
    if (player === p) {
      isPlaying.set(true);
      isBuffering.set(false);
    }
  } catch (error) {
    if (player === p) failPlayback(messageOf(error));
  }
}

export async function nextTrack(): Promise<void> {
  const target = neighbor(1, true);
  if (target) await playTrack(target.id);
}

export async function previousTrack(): Promise<void> {
  if (position() > 3) {
    seek(0);
    return;
  }
  const target = neighbor(-1, true);
  if (target) await playTrack(target.id);
}

export function seek(seconds: number): void {
  if (!player || !Number.isFinite(seconds)) return;
  const total = duration();
  const max = Number.isFinite(total) ? total : Math.max(0, seconds);
  const target = Math.min(max, Math.max(0, seconds));
  try {
    // Position stays driven by the player's progress events so the lyrics
    // follow the actual playback after the seek.
    player.seek(target);
  } catch {
    // Out of range for the player: leave the position as it is.
  }
}

export function setVolume(value: number): void {
  const v = Math.min(1, Math.max(0, Number.isFinite(value) ? value : 0));
  volume.set(v);
  if (player) {
    try {
      player.volume = v;
    } catch {
      // Keep the signal; the next track gets it.
    }
  }
  persistPlayer();
}

export function cycleRepeat(): void {
  const next: RepeatMode = repeatMode() === "off" ? "all" : repeatMode() === "all" ? "one" : "off";
  repeatMode.set(next);
  persistPlayer();
}

export function cycleShuffle(): void {
  shuffleMode.set(!shuffleMode());
  persistPlayer();
}

export function removeTrack(id: string): void {
  const wasCurrent = currentTrackId() === id;
  tracks.update((list) => list.filter((t) => t.id !== id));
  persistLibrary();
  if (wasCurrent) {
    disposePlayer();
    currentTrackId.set(null);
    position.set(0);
    duration.set(NaN);
    isPlaying.set(false);
    isBuffering.set(false);
    playerError.set(null);
    nowPlayingOpen.set(false);
    lyrics.set(null);
  }
}

/** Stops playback and frees the player (tests and app shutdown). */
export function stopMusic(): void {
  loadToken++;
  disposePlayer();
  isPlaying.set(false);
  isBuffering.set(false);
}

/** "3:07", or "--:--" for an unknown duration. */
export function formatTime(seconds: number): string {
  if (!Number.isFinite(seconds) || seconds < 0) return "--:--";
  const total = Math.floor(seconds);
  const m = Math.floor(total / 60);
  const s = total % 60;
  return `${m}:${s < 10 ? "0" : ""}${s}`;
}
