// The main window's music view: the library sidebar runs the window's full
// height on the left (its native material reaches the top, with its own
// toggle beside the traffic lights); on the right the title bar sits over
// the music content, which draws on the window's own background. Toasts
// sit on top.

import { computed, platform, View } from "nsh";
import { Toasts } from "../overlays/Notices";
import { color, glassBackdrop, glassGround, glassOn } from "../ui";
import { appearance } from "../state/appearance";
import { musicSidebarOpen, windowFocused } from "../state/ui";
import { applyNowPlaying, applySearchOpen, applyToast, macNowPlayingVisible, macSearchMounted } from "./macShell";
import { MusicContent } from "./MusicContent";
import { MusicNowPlayingOverlay } from "./MusicNowPlaying";
import { MusicSearchOverlay } from "./MusicSearch";
import { MusicSidebar } from "./MusicSidebar";
import { MusicTitleBar } from "./MusicTitleBar";
import { NativeMusicSearch, nativeContentTheme } from "./native";
import { musicSearchOpen } from "./search";

export function MusicWorkspace(props: { onShowPane: (pane: number) => void }) {
  // On macOS the SwiftUI title bar and content draw the native window
  // background (no theme ground behind them); the other platforms draw
  // the theme's ground.
  const themeGround = platform.os !== "macos";
  // Swift tracks the open Now Playing view and whether a track is loaded; the
  // overlay stays mounted while switching tracks (the native view reads the
  // current track from the shared store), so its Metal renderers are not
  // rebuilt on every switch.
  const showNowPlaying = computed(() => platform.os === "macos" && macNowPlayingVisible());
  return (
    <View
      testID="music-workspace"
      class={`flex-1 flex-row ${themeGround && !glassOn() ? "bg-chrome" : ""}`}
      style={themeGround && glassOn() ? glassGround(color("chrome"), windowFocused()) : undefined}
      macos={{ backdrop: themeGround && glassOn() ? glassBackdrop() : undefined }}
    >
      {/* Always mounted: the width slides between 220 and 0 so hiding the
          sidebar animates instead of popping. */}
      <View testID="music-sidebar-slot" class="h-full overflow-hidden" style={{ width: musicSidebarOpen() ? 220 : 0 }}>
        <MusicSidebar />
      </View>
      {platform.os === "macos" ? (
        // The content fills the column under the title bar, which overlays
        // it: scrolling content passes beneath the translucent bar.
        <View class="flex-1">
          <MusicContent />
          <View class="absolute top-0 left-0 right-0 h-[52px]">
            <MusicTitleBar />
          </View>
        </View>
      ) : (
        <View class="flex-1 flex-col overflow-hidden">
          <MusicTitleBar />
          <MusicContent />
        </View>
      )}
      {showNowPlaying() ? (
        <View testID="music-nowplaying-overlay" class="absolute top-0 left-0 right-0 bottom-0">
          <MusicNowPlayingOverlay />
        </View>
      ) : null}
      {platform.os === "macos" && macSearchMounted() ? (
        <NativeMusicSearch
          testID="music-search-overlay"
          class="absolute top-0 left-0 right-0 bottom-0"
          sidebarOpen={musicSidebarOpen()}
          dark={appearance() === "dark"}
          windowBackground={true}
          theme={nativeContentTheme()}
          onToast={applyToast}
          onNowPlaying={applyNowPlaying}
          onSearchOpen={applySearchOpen}
        />
      ) : null}
      {platform.os !== "macos" && musicSearchOpen() ? <MusicSearchOverlay /> : null}
      <Toasts onShowPane={props.onShowPane} />
    </View>
  );
}
