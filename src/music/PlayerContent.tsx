// The main area's player, laid out natively under the unified title bar:
// what is playing (cover placeholder, title, artist, album), the seek bar,
// the transport in a native `Toolbar` (repeat mode, previous, play/pause,
// next) and the volume. With nothing playing it offers the import actions.

import { signal, Text, View } from "nsh";
import { Toolbar, ToolbarGroup } from "nsh/base";
import { Button, Icon, IconButton, Pressable, shadow, Slider } from "../ui";
import { trackGradient, trackInitial } from "./art";
import {
  currentTrack,
  cycleRepeat,
  duration,
  formatTime,
  importMusicFiles,
  importMusicFolder,
  isBuffering,
  isPlaying,
  nextTrack,
  playerError,
  position,
  previousTrack,
  repeatMode,
  seek,
  setVolume,
  togglePlay,
  tracks,
  volume,
  type RepeatMode,
} from "./store";

function repeatLabel(mode: RepeatMode): string {
  if (mode === "one") return "Repeat One";
  if (mode === "all") return "Repeat All";
  return "Repeat Off";
}

function EmptyPlayer() {
  const emptyLibrary = () => tracks().length === 0;
  return (
    <View testID="music-empty" class="flex-1 items-center justify-center gap-4 px-8">
      <View class="w-[104px] h-[104px] rounded-[28px] items-center justify-center bg-card border border-separator" style={{ boxShadow: shadow.panel }}>
        <View class="w-[76px] h-[76px] rounded-full items-center justify-center bg-toggle-on" style={{ opacity: 0.92 }}>
          <Icon name="music" size={34} tone="primary-foreground" />
        </View>
      </View>
      <View class="items-center gap-1.5">
        <Text role="header" class="text-[22px] font-bold text-foreground">
          {emptyLibrary() ? "Your Music, Locally" : "Nothing Playing"}
        </Text>
        <Text class="max-w-[380px] text-center text-[13px] text-fg-secondary">
          {emptyLibrary()
            ? "Import audio files or an entire folder from your computer and they will appear in the library."
            : "Pick a track from the library on the left to start listening."}
        </Text>
      </View>
      {emptyLibrary() ? (
        <View class="flex-row items-center gap-2 pt-1">
          <Button
            testID="music-empty-import"
            label="Import Files"
            icon="plus"
            variant="primary"
            size="lg"
            onPress={() => void importMusicFiles()}
          />
          <Button
            testID="music-empty-folder"
            label="Import Folder"
            icon="folderOpen"
            variant="secondary"
            size="lg"
            onPress={() => void importMusicFolder()}
          />
        </View>
      ) : null}
    </View>
  );
}

export function PlayerContent() {
  const drag = signal<number | null>(null);
  const dockWidth = signal(520);

  const total = () => {
    const d = duration();
    return Number.isFinite(d) && d > 0 ? d : 0;
  };
  const displayedPosition = () => drag() ?? position();
  const seekMax = () => Math.max(1, total());
  const seekValue = () => Math.min(seekMax(), Math.max(0, displayedPosition()));
  const seekWidth = () => Math.max(120, Math.min(560, dockWidth()) - 112);

  return (
    <View testID="music-content" class="flex-1 overflow-hidden">
      {currentTrack() == null ? (
        <EmptyPlayer />
      ) : (
        <View class="flex-1">
          <View class="flex-1 items-center justify-center gap-4 px-8">
            <View class="p-1.5 rounded-[32px] bg-card border border-separator">
              <View
                class="w-[208px] h-[208px] rounded-[25px] items-center justify-center overflow-hidden"
                style={{ backgroundImage: trackGradient(currentTrack()!.id) }}
                testID="music-cover"
              >
                <Text class="text-[78px] font-bold text-primary-foreground">{trackInitial(currentTrack()!.title)}</Text>
              </View>
            </View>
            <View class="items-center gap-1.5 max-w-[520px]">
              <Text class="text-[11px] font-semibold text-fg-muted">NOW PLAYING</Text>
              <Text testID="music-now-title" role="header" class="line-clamp-2 text-center text-[22px] font-bold text-foreground">
                {currentTrack()!.title}
              </Text>
              <Text testID="music-now-artist" class="line-clamp-1 text-center text-[13px] text-fg-secondary">
                {currentTrack()!.artist || "Unknown Artist"}
                {currentTrack()!.album ? ` — ${currentTrack()!.album}` : ""}
              </Text>
              {isBuffering() ? (
                <View class="flex-row items-center gap-1.5" testID="music-buffering">
                  <Icon name="spinner" size={12} tone="fg-muted" />
                  <Text class="text-[11px] text-fg-muted">Buffering…</Text>
                </View>
              ) : null}
              {playerError() ? (
                <Text testID="music-error" class="line-clamp-2 text-center text-[12px] text-destructive">
                  {playerError()}
                </Text>
              ) : null}
            </View>
          </View>

          <View
            class="px-6 pb-6 items-center gap-4"
            onLayout={(e: any) => {
              const w = e?.bounds?.size?.width;
              if (typeof w === "number" && w > 0) dockWidth.set(w);
            }}
          >
            <View class="flex-row items-center gap-3">
              <Text testID="music-position" class="w-[42px] text-right text-[11px] text-fg-muted">
                {formatTime(displayedPosition())}
              </Text>
              <Slider
                testID="music-seek"
                label="Seek"
                value={seekValue()}
                min={0}
                max={seekMax()}
                step={0.1}
                width={seekWidth()}
                disabled={total() === 0}
                onChange={(v) => {
                  if (total() > 0) drag.set(v);
                }}
                onChangeEnd={(v) => {
                  drag.set(null);
                  seek(v);
                }}
              />
              <Text testID="music-duration" class="w-[42px] text-[11px] text-fg-muted">
                {formatTime(duration())}
              </Text>
            </View>

            <Toolbar axis="horizontal" accessibilityLabel="Playback controls" class="flex-row items-center justify-center">
              <ToolbarGroup accessibilityLabel="Transport" class="flex-row items-center justify-center gap-4">
                <IconButton
                  testID="music-repeat"
                  icon={repeatMode() === "one" ? "repeatOne" : "repeat"}
                  label={repeatLabel(repeatMode())}
                  variant="plain"
                  size={16}
                  active={repeatMode() !== "off"}
                  onPress={cycleRepeat}
                />
                <IconButton
                  testID="music-prev"
                  icon="skipBack"
                  label="Previous Track"
                  variant="plain"
                  size={20}
                  onPress={() => void previousTrack()}
                />
                <Pressable
                  testID="music-play"
                  label={isPlaying() ? "Pause" : "Play"}
                  selected={isPlaying()}
                  class="w-[54px] h-[54px] rounded-full bg-primary items-center justify-center hover:opacity-90"
                  onPress={() => void togglePlay()}
                >
                  <View style={{ boxShadow: shadow.panel, borderRadius: 9999 }}>
                    <Icon name={isPlaying() ? "pause" : "play"} size={22} tone="primary-foreground" />
                  </View>
                </Pressable>
                <IconButton
                  testID="music-next"
                  icon="skipForward"
                  label="Next Track"
                  variant="plain"
                  size={20}
                  onPress={() => void nextTrack()}
                />
                <View class="w-6" />
              </ToolbarGroup>
            </Toolbar>

            <View class="flex-row items-center justify-center gap-3">
              <Pressable
                testID="music-mute"
                label={volume() === 0 ? "Unmute" : "Mute"}
                class="items-center justify-center"
                onPress={() => setVolume(volume() === 0 ? 0.8 : 0)}
              >
                <Icon name={volume() === 0 ? "volumeOff" : "volume"} size={15} tone="fg-muted" />
              </Pressable>
              <Slider
                testID="music-volume"
                label="Volume"
                value={Math.round(volume() * 100)}
                min={0}
                max={100}
                step={1}
                width={132}
                onChange={(v) => setVolume(v / 100)}
              />
              <Text testID="music-volume-value" class="w-[34px] text-[11px] text-fg-muted">
                {Math.round(volume() * 100)}%
              </Text>
            </View>
          </View>
        </View>
      )}
    </View>
  );
}
