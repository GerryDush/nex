// The library sidebar. On macOS it is the SwiftUI `NexSidebarView` (the
// menu: Discover, Songs, Albums, Artists) hosted through NSH's native
// component bridge; other platforms draw the NSH track list below.

import { List, platform, signal, Text, View } from "nsh";
import { appearance } from "../state/appearance";
import { musicSidebarOpen } from "../state/ui";
import { colorTransition, Icon, IconButton, SearchField, selectedGlass } from "../ui";
import { trackGradient } from "./art";
import { NativeMusicSidebar } from "./native";
import { setMusicSidebarOpen } from "./sidebar";
import {
  currentTrackId,
  isPlaying,
  playTrack,
  removeTrack,
  trackQuery,
  tracks,
  visibleTracks,
  type Track,
} from "./store";

function NativeSidebar() {
  return (
    <NativeMusicSidebar
      testID="music-sidebar"
      class="h-full"
      style={{ width: 260 }}
      dark={appearance() === "dark"}
      onToggleSidebar={() => setMusicSidebarOpen(false)}
    />
  );
}

// --- NSH fallback (other platforms) ----------------------------------------

function subtitleOf(track: Track): string {
  if (track.artist && track.album) return `${track.artist} — ${track.album}`;
  return track.artist || track.album || "Local file";
}

function TrackRow(props: { track: () => Track; index: () => number }) {
  const hovered = signal(false);
  const item = () => props.track();
  const active = () => currentTrackId() === item().id;
  return (
    <View
      testID={`music-track-${props.index()}`}
      role="option"
      accessibilityLabel={item().title}
      accessibilityState={{ selected: active() }}
      class={`h-[54px] flex-row items-center gap-2.5 pl-1.5 pr-1 rounded-[8px] ${active() ? "" : "hover:bg-sidebar-accent"}`}
      style={{
        ...colorTransition(),
        ...(active() ? selectedGlass() : { borderWidth: 1, borderColor: "transparent" }),
      }}
      onMouseEnter={() => hovered.set(true)}
      onMouseLeave={() => hovered.set(false)}
      onPress={() => void playTrack(item().id)}
    >
      <View
        class="w-9 h-9 rounded-[7px] items-center justify-center overflow-hidden"
        style={{ backgroundImage: trackGradient(item().id) }}
      >
        <Icon name={active() && isPlaying() ? "volume" : "music"} size={14} tone="primary-foreground" />
      </View>
      <View class="flex-1 overflow-hidden">
        <Text class={`line-clamp-1 text-[13px] ${active() ? "font-medium text-foreground" : "text-foreground"}`}>
          {item().title}
        </Text>
        <Text class="line-clamp-1 text-[11px] text-fg-muted">{subtitleOf(item())}</Text>
      </View>
      {hovered() ? (
        <IconButton
          testID={`music-track-remove-${props.index()}`}
          variant="pane"
          icon="close"
          label={`Remove ${item().title}`}
          onPress={() => removeTrack(item().id)}
        />
      ) : active() ? (
        <View class="w-1.5 h-1.5 rounded-full bg-toggle-on mr-2" />
      ) : (
        <View class="w-6" />
      )}
    </View>
  );
}

function LibraryEmpty(props: { searching: boolean }) {
  return (
    <View class="items-center gap-2 px-4 py-10" testID="music-library-empty">
      <View class="w-11 h-11 rounded-full items-center justify-center bg-card border border-separator">
        <Icon name={props.searching ? "search" : "music"} size={18} tone="fg-muted" />
      </View>
      <Text class="text-[13px] font-medium text-foreground">{props.searching ? "No Matches" : "No Music Yet"}</Text>
      <Text class="text-[11px] text-fg-muted text-center max-w-[190px]">
        {props.searching ? "Try another search." : "Use the + or folder button in the toolbar to import music."}
      </Text>
    </View>
  );
}

function FallbackSidebar() {
  return (
    <View
      testID="music-sidebar"
      class="h-full flex-col border-r border-sidebar-border bg-sidebar"
      style={{ width: 260 }}
    >
      <View class="px-3 pt-3 pb-2">
        <SearchField
          testID="music-search"
          value={trackQuery()}
          onChange={(v) => trackQuery.set(v)}
          placeholder="Search Music"
          label="Search music"
          variant="sidebar"
        />
      </View>

      <View class="flex-row items-center px-4 pt-1 pb-2">
        <Text class="flex-1 text-[11px] font-semibold text-fg-secondary">Songs</Text>
        <Text testID="music-track-count" class="text-[11px] text-fg-muted">
          {tracks().length}
        </Text>
      </View>

      {visibleTracks().length === 0 ? (
        <LibraryEmpty searching={tracks().length > 0} />
      ) : (
        <List
          class="flex-1"
          testID="music-library-list"
          each={visibleTracks()}
          keyExtractor={(t) => t.id}
          estimatedItemSize={58}
        >
          {(t, i) => (
            <View class="px-1.5 pb-0.5">
              <TrackRow track={t} index={i} />
            </View>
          )}
        </List>
      )}
    </View>
  );
}

export function MusicSidebar() {
  if (platform.os === "macos") return <NativeSidebar />;
  return <FallbackSidebar />;
}
