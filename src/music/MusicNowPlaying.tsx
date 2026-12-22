// The full-window Now Playing overlay on macOS: covers the sidebar and the
// content while open, driven by the same Swift store as the content.

import { appearance } from "../state/appearance";
import { musicSidebarOpen } from "../state/ui";
import { applyNowPlaying, applySearchOpen, applyToast } from "./macShell";
import { NativeMusicNowPlaying, nativeContentTheme } from "./native";

export function MusicNowPlayingOverlay() {
  return (
    <NativeMusicNowPlaying
      testID="music-nowplaying"
      class="flex-1 w-full"
      sidebarOpen={musicSidebarOpen()}
      dark={appearance() === "dark"}
      windowBackground={true}
      theme={nativeContentTheme()}
      onToast={applyToast}
      onNowPlaying={applyNowPlaying}
      onSearchOpen={applySearchOpen}
    />
  );
}
