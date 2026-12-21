// The right-hand music content. On macOS it is the SwiftUI
// `NexContentView` (Discover, Songs, Albums, Artists, the floating glass
// player bar and the expanded Now Playing view), driven by the Swift music
// store; other platforms keep the NSH player.

import { platform } from "nsh";
import { appearance } from "../state/appearance";
import { applyNowPlaying, applyToast } from "./macShell";
import { NativeMusicContent, nativeContentTheme } from "./native";
import { PlayerContent } from "./PlayerContent";

function NativeContent() {
  return (
    <NativeMusicContent
      testID="music-content"
      class="flex-1 w-full"
      dark={appearance() === "dark"}
      windowBackground={true}
      theme={nativeContentTheme()}
      onToast={applyToast}
      onNowPlaying={applyNowPlaying}
    />
  );
}

export function MusicContent() {
  if (platform.os === "macos") return <NativeContent />;
  return <PlayerContent />;
}
