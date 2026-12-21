// A precise native audio player for local files whose AVFoundation timing is
// estimated (FLAC): nsh's `AudioPlayer` builds its AVPlayer from a bare URL,
// so seeking a FLAC lands seconds away from the requested time while the
// reported position stays at the target — the lyrics then drift out of sync
// after any seek or click on the progress bar. The app's Swift player
// (`NexMusicPlayer.swift`) opens the asset with
// `AVURLAssetPreferPreciseDurationAndTimingKey`, which keeps seeks accurate.
// The player lives in `nex-native` (`Nex.musicAudio*`); elsewhere, or for
// other formats, nsh's AudioPlayer is kept.

import { Nex } from "nex-native";

export interface MusicAudioPlayer {
  on(event: "load", listener: (load: { duration: number }) => void): () => void;
  on(event: "progress", listener: (progress: { currentTime: number; duration: number }) => void): () => void;
  on(event: "buffer", listener: (buffer: { buffering: boolean }) => void): () => void;
  on(event: "end", listener: () => void): () => void;
  on(event: "error", listener: (error: { message: string }) => void): () => void;
  play(): Promise<void>;
  pause(): void;
  seek(seconds: number): void;
  volume: number;
  readonly state: "idle" | "loading" | "playing" | "paused" | "ended";
  dispose(): void;
}

type NativeAudioEvent =
  | { type: "load"; duration: number }
  | { type: "progress"; currentTime: number; duration: number }
  | { type: "buffer"; buffering: boolean }
  | { type: "end" }
  | { type: "error"; message: string };

interface NativeAudioApi {
  musicAudioAvailable?(): boolean;
  musicAudioOnEvent?(listener: (event: unknown) => void): Promise<() => void> | (() => void);
  musicAudioOpen?(path: string, volume: number): void;
  musicAudioPlay?(): void;
  musicAudioPause?(): void;
  musicAudioSeek?(seconds: number): void;
  musicAudioSetVolume?(volume: number): void;
  musicAudioClose?(): void;
}

const native = Nex as unknown as NativeAudioApi;

let routed: NexPreciseAudioPlayer | null = null;
let stopEvents: (() => void) | null = null;

function ensureEvents(): void {
  if (stopEvents || typeof native.musicAudioOnEvent !== "function") return;
  const result = native.musicAudioOnEvent((event) => {
    routed?.receive(event);
  });
  void Promise.resolve(result)
    .then((stop) => {
      if (typeof stop === "function") stopEvents = stop;
    })
    .catch(() => {});
}

/** Whether the app's precise native player is available (macOS). */
export function hasPreciseAudioPlayer(): boolean {
  return (
    native.musicAudioAvailable?.() === true &&
    typeof native.musicAudioOpen === "function" &&
    typeof native.musicAudioPlay === "function" &&
    typeof native.musicAudioSeek === "function" &&
    typeof native.musicAudioOnEvent === "function"
  );
}

/** Whether `path`'s format needs AVFoundation's precise duration and timing. */
export function needsPreciseAudio(path: string): boolean {
  return /\.flac$/i.test(path);
}

/** The app's native AVPlayer exposed with nsh's `AudioPlayer` interface. */
export class NexPreciseAudioPlayer implements MusicAudioPlayer {
  private readonly handlers = new Map<string, Set<(value: unknown) => void>>();
  private volumeValue: number;
  private stateValue: MusicAudioPlayer["state"] = "idle";
  private positionValue = 0;
  private durationValue = Number.NaN;
  private disposed = false;

  constructor(src: string, options?: { volume?: number } | null) {
    const volume = options?.volume ?? 0.8;
    this.volumeValue = Number.isFinite(volume) ? Math.min(1, Math.max(0, volume)) : 0.8;
    routed = this;
    ensureEvents();
    native.musicAudioOpen?.(src, this.volumeValue);
  }

  get state(): MusicAudioPlayer["state"] {
    return this.stateValue;
  }

  get currentTime(): number {
    return this.positionValue;
  }

  get duration(): number {
    return this.durationValue;
  }

  get volume(): number {
    return this.volumeValue;
  }

  set volume(value: number) {
    if (!Number.isFinite(value) || value < 0 || value > 1) {
      throw new RangeError("volume must be between 0 and 1");
    }
    this.volumeValue = value;
    native.musicAudioSetVolume?.(value);
  }

  on(event: string, listener: (value: never) => void): () => void {
    let set = this.handlers.get(event);
    if (!set) {
      set = new Set();
      this.handlers.set(event, set);
    }
    const entry = listener as (value: unknown) => void;
    set.add(entry);
    return () => {
      set?.delete(entry);
    };
  }

  /** Called by the module-level event listener for this player. */
  receive(raw: unknown): void {
    if (this.disposed || routed !== this || !raw || typeof raw !== "object") return;
    const event = raw as NativeAudioEvent;
    switch (event.type) {
      case "load":
        if (typeof event.duration === "number") {
          this.durationValue = event.duration;
          this.emit("load", { duration: event.duration });
        }
        break;
      case "progress":
        if (typeof event.currentTime === "number") {
          this.positionValue = event.currentTime;
          if (typeof event.duration === "number" && Number.isFinite(event.duration)) {
            this.durationValue = event.duration;
          }
          this.emit("progress", { currentTime: event.currentTime, duration: event.duration });
        }
        break;
      case "buffer":
        this.emit("buffer", { buffering: !!event.buffering });
        break;
      case "end":
        this.stateValue = "ended";
        this.emit("end", undefined);
        break;
      case "error":
        this.emit("error", { message: event.message || "Playback failed" });
        break;
    }
  }

  private emit(event: string, value: unknown): void {
    const set = this.handlers.get(event);
    if (!set) return;
    for (const listener of [...set]) {
      try {
        listener(value);
      } catch (error) {
        queueMicrotask(() => {
          throw error;
        });
      }
    }
  }

  async play(): Promise<void> {
    if (this.disposed) throw new Error("the player was disposed");
    this.stateValue = "playing";
    native.musicAudioPlay?.();
  }

  preload(): void {
    // Nothing to do: opening the local file is immediate.
  }

  pause(): void {
    if (this.disposed) return;
    this.stateValue = "paused";
    native.musicAudioPause?.();
  }

  seek(seconds: number): void {
    if (this.disposed) return;
    if (!Number.isFinite(seconds) || seconds < 0) {
      throw new RangeError("seek takes 0 seconds or more");
    }
    if (this.stateValue === "ended") this.stateValue = "paused";
    native.musicAudioSeek?.(seconds);
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.handlers.clear();
    if (routed === this) {
      routed = null;
      native.musicAudioClose?.();
    }
  }

  [Symbol.dispose](): void {
    this.dispose();
  }
}
