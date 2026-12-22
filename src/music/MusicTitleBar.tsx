// The music view's unified title bar, spanning the window above both the
// sidebar and the player. On macOS its content is the SwiftUI
// `NexTitleBarView` (native toolbar controls, SF Symbols, glass pill
// groups) hosted through NSH's native component bridge; other platforms
// draw the same layout with NSH's own components.

import { platform, Text, View } from "nsh";
import { TitleBar, Toolbar, ToolbarGroup } from "nsh/base";
import { appearance } from "../state/appearance";
import { openSettings } from "../state/commands";
import { musicSidebarOpen, ownWindowControls, windowMaximized, workspaceView } from "../state/ui";
import { glassOn, IconButton, PillDivider, ToolbarPill, WindowControls } from "../ui";
import { NativeMusicTitleBar } from "./native";
import { setMusicSidebarOpen } from "./sidebar";
import { openMusicSearch } from "./search";
import { importMusicFiles, importMusicFolder, tracks } from "./store";

export function musicSubtitle(): string {
  const n = tracks().length;
  if (n === 0) return "Local Library";
  return `${n} ${n === 1 ? "song" : "songs"} in your library`;
}

function NativeTitleBar() {
  return (
    <TitleBar class="h-[52px] shrink-0">
      <NativeMusicTitleBar
        testID="music-titlebar"
        class="flex-1 h-full"
        sidebarOpen={musicSidebarOpen()}
        dark={appearance() === "dark"}
        windowBackground={true}
        onToggleSidebar={() => setMusicSidebarOpen(!musicSidebarOpen())}
        onTerminal={() => workspaceView.set("terminal")}
        onSettings={() => openSettings()}
      />
    </TitleBar>
  );
}

function FallbackTitleBar() {
  return (
    <TitleBar class="h-[52px] shrink-0">
      <View class="flex-1 h-full flex-row items-center gap-2 pl-2 pr-2.5">
        <IconButton
          variant="toolbar"
          icon="sidebar"
          testID="music-sidebar-toggle"
          label={musicSidebarOpen() ? "Hide Library" : "Show Library"}
          pressed={musicSidebarOpen()}
          onPress={() => setMusicSidebarOpen(!musicSidebarOpen())}
        />
        <View class="flex-1 min-w-0">
          <Text role="header" class="line-clamp-1 text-[13px] font-bold text-foreground">
            Music
          </Text>
          <Text testID="music-title-subtitle" class="line-clamp-1 text-[11px] text-fg-secondary">
            {musicSubtitle()}
          </Text>
        </View>

        <Toolbar axis="horizontal" accessibilityLabel="Music actions" class="flex-row items-center gap-2">
          <ToolbarPill>
            <ToolbarGroup accessibilityLabel="Import">
              <IconButton
                variant="toolbar"
                icon="plus"
                testID="music-import-files"
                label="Import Music Files"
                onPress={() => void importMusicFiles()}
              />
              <IconButton
                variant="toolbar"
                icon="folderOpen"
                testID="music-import-folder"
                label="Import Music Folder"
                onPress={() => void importMusicFolder()}
              />
            </ToolbarGroup>
            <PillDivider />
            <ToolbarGroup accessibilityLabel="View">
              <IconButton
                variant="toolbar"
                icon="terminal"
                testID="music-terminal-toggle"
                label="Terminal View"
                onPress={() => workspaceView.set("terminal")}
              />
              <IconButton
                variant="toolbar"
                icon="gear"
                testID="music-settings"
                label="Settings"
                onPress={() => openSettings()}
              />
              <IconButton
                variant="toolbar"
                icon="search"
                testID="music-search"
                label="Search Music"
                onPress={() => openMusicSearch()}
              />
            </ToolbarGroup>
          </ToolbarPill>
        </Toolbar>

        {ownWindowControls ? (
          <WindowControls class="self-start" maximized={windowMaximized()} height={52} />
        ) : null}
      </View>
    </TitleBar>
  );
}

export function MusicTitleBar() {
  if (platform.os === "macos") return <NativeTitleBar />;
  return <FallbackTitleBar />;
}
