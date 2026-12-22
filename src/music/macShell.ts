// Shell state the macOS Swift music components drive: whether the full-window
// Now Playing overlay is open, and the toasts the Swift store shows.

import { signal } from "nsh";
import { showToast } from "../state/toasts";
import type { NativeMusicNowPlaying, NativeMusicToast } from "./native";

/** Whether Swift's music store has Now Playing open on a track. */
export const macNowPlayingVisible = signal(false);

/** Whether the full-window Swift search overlay should stay mounted. */
export const macSearchMounted = signal(false);
let searchUnmountTimer: ReturnType<typeof setTimeout> | null = null;

export function applySearchOpen(open: boolean | null | undefined): void {
  if (searchUnmountTimer != null) {
    clearTimeout(searchUnmountTimer);
    searchUnmountTimer = null;
  }
  if (open === true) {
    macSearchMounted.set(true);
    return;
  }
  // Keep the native view mounted while its blur-out animation finishes.
  searchUnmountTimer = setTimeout(() => {
    searchUnmountTimer = null;
    macSearchMounted.set(false);
  }, 220);
}

export function applyNowPlaying(data: NativeMusicNowPlaying | null | undefined): void {
  macNowPlayingVisible.set(!!data && data.expanded === true && data.hasTrack === true);
}

export function applyToast(data: NativeMusicToast | null | undefined): void {
  if (!data || typeof data.title !== "string") return;
  const body = typeof data.body === "string" && data.body ? data.body : undefined;
  const ms = typeof data.ms === "number" ? data.ms : 5000;
  showToast(
    {
      kind: data.kind,
      title: data.title,
      ...(body ? { body } : {}),
    },
    ms,
  );
}
