// The non-macOS music search panel (macOS draws its own in SwiftUI): a
// command-palette-style overlay searching songs, albums and artists from the
// TSX library. Up/Down move, Return plays, Escape or a click outside closes.

import { cleanup, effect, keymap, signal, Text, untracked, View } from "nsh";
import { EmptyRow, Keycap, PanelFrame, PanelHeader, PanelSearch } from "../ui";
import { trackGradient } from "./art";
import { closeMusicSearch, musicSearchQuery, musicSearchResults, type MusicSearchItem } from "./search";
import { playTrack } from "./store";

const ROW = 32;
const HEADER = 24;
const MAX_LIST_HEIGHT = 420;

interface Entry {
  header?: string;
  item?: MusicSearchItem;
  index?: number;
}

function entriesOf(rows: MusicSearchItem[]): Entry[] {
  const entries: Entry[] = [];
  let last = "";
  rows.forEach((item, index) => {
    if (item.section !== last) {
      entries.push({ header: item.section });
      last = item.section;
    }
    entries.push({ item, index });
  });
  return entries;
}

function listHeight(entries: Entry[]): number {
  if (entries.length === 0) return 44;
  let height = 8;
  for (const entry of entries) height += entry.header ? HEADER : ROW;
  return Math.min(MAX_LIST_HEIGHT, height);
}

function ResultRow(props: { item: MusicSearchItem; selected: boolean; onPress: () => void }) {
  const initial = () => {
    const trimmed = props.item.title.trim();
    return (trimmed[0] ?? "M").toUpperCase();
  };
  const isArtist = () => props.item.section === "Artists";
  return (
    <View
      testID={`music-search-row-${props.item.key}`}
      role="menuitem"
      accessibilityLabel={props.item.title}
      class={`h-8 flex-row items-center rounded-[8px] px-2 gap-2 ${props.selected ? "bg-selection-row" : "hover:bg-panel-hover"}`}
      onPress={props.onPress}
    >
      <View
        class={`w-6 h-6 items-center justify-center overflow-hidden ${isArtist() ? "rounded-full" : "rounded-[5px]"}`}
        style={{ backgroundImage: trackGradient(props.item.key) }}
      >
        <Text class="text-[11px] font-semibold text-primary-foreground">{initial()}</Text>
      </View>
      <Text class={`flex-1 line-clamp-1 text-[13px] font-medium ${props.selected ? "text-selection-row-foreground" : "text-foreground"}`}>
        {props.item.title}
      </Text>
      <Text class={`line-clamp-1 text-[11px] max-w-[45%] ${props.selected ? "text-shortcut-selected" : "text-shortcut"}`}>
        {props.item.subtitle}
      </Text>
    </View>
  );
}

export function MusicSearchOverlay() {
  const selected = signal(0);
  const rows = () => musicSearchResults();
  const entries = () => entriesOf(rows());

  const move = (delta: number) => {
    const n = rows().length;
    if (n === 0) return;
    selected.set((selected() + delta + n) % n);
  };

  const runAt = (index: number) => {
    const item = rows()[index];
    if (!item) return;
    void playTrack(item.trackId);
    closeMusicSearch();
  };

  let running = false;
  const run = () => {
    if (running) return;
    running = true;
    queueMicrotask(() => (running = false));
    runAt(selected());
  };

  const off = keymap.bind(
    {
      up: () => move(-1),
      down: () => move(1),
      escape: closeMusicSearch,
      enter: run,
    },
    { when: "always", repeat: true, overFocused: true },
  );
  cleanup(off);

  effect(() => {
    const n = rows().length;
    if (selected() >= n) untracked(() => selected.set(Math.max(0, n - 1)));
  });

  const emptyText = () => (musicSearchQuery().trim() ? "No matches" : "No music in your library");

  return (
    <View testID="music-search-backdrop" class="absolute inset-0" onPress={closeMusicSearch}>
      <View class="absolute left-0 right-0 items-center" style={{ top: 75 }}>
        <PanelFrame width={360} testID="music-search-panel" enter="none">
          <View onPress={() => {}}>
            <PanelSearch
              testID="music-search-input"
              header
              placeholder="Search songs, albums, and artists…"
              value={musicSearchQuery()}
              onChange={(v) => {
                musicSearchQuery.set(v);
                selected.set(0);
              }}
              onSubmit={run}
            />
            <View class="mt-1.5" style={{ height: listHeight(entries()), overflow: "hidden" }}>
              {entries().length === 0 ? (
                <EmptyRow text={emptyText()} />
              ) : (
                <View class="flex-col">
                  {entries().map((entry) =>
                    entry.header != null ? (
                      <PanelHeader title={entry.header} />
                    ) : (
                      <ResultRow
                        item={entry.item!}
                        selected={selected() === entry.index}
                        onPress={() => runAt(entry.index!)}
                      />
                    ),
                  )}
                </View>
              )}
            </View>
            <View class="-mx-1.5 -mb-1.5 mt-1.5 h-[34px] border-t border-panel-separator flex-row items-center justify-end gap-2 px-3">
              <Text class="text-[11px] text-panel-glyph">Navigate</Text>
              <Keycap label="↑↓" />
              <Text class="text-[11px] text-panel-glyph">Open</Text>
              <Keycap label="Return" icon="returnKey" />
              <Text class="text-[11px] text-panel-glyph">Close</Text>
              <Keycap label="Esc" />
            </View>
          </View>
        </PanelFrame>
      </View>
    </View>
  );
}
