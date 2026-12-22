// The music player: on macOS the sidebar (menu), title bar and content
// (Discover/Songs/Albums/Artists, floating player bar, Now Playing) are
// SwiftUI native components; Swift owns the library, playback and lyrics and
// JS only passes the shell props and handles the events Swift reports back
// (toasts, Now Playing visibility, title bar actions). Other platforms keep
// the NSH-drawn views and the TSX store and player.
//
//   NEX_HOME=<temp dir> NEX_NO_DAEMON=1 nsh test tests/music.test.tsx

import { expect, open, test } from "nsh/test";

const SETTINGS_KEY = "nex.settings.v1";
const LIBRARY_KEY = "nex.music.library.v1";
const PLAYER_KEY = "nex.music.player.v1";

const settings = JSON.stringify({ onboarded: true, colorScheme: "dark" });

function song(path: string, title: string, artist = "", album = "") {
  return { id: path, path, title, artist, album, addedAt: 1 };
}

function nativeProps(app: any, testID: string): Record<string, any> | null {
  const found = app.nativeProps(`id:${testID}`);
  return found ? (found.props as Record<string, any>) : null;
}

test("starts in the music view with SwiftUI chrome, menu sidebar and content", async () => {
  const app = await open("../App.tsx", {
    width: 1000,
    height: 700,
    platform: "macos",
    storage: { [SETTINGS_KEY]: settings },
  });
  await app.waitFor("id:music-workspace", { timeout: 20000 });
  expect(app.shows("id:music-sidebar")).toBe(true);
  expect(app.shows("id:music-content")).toBe(true);
  expect(app.nativeProps("id:music-titlebar")?.name).toBe("nex/music-titlebar");
  expect(app.nativeProps("id:music-sidebar")?.name).toBe("nex/music-sidebar");
  expect(app.nativeProps("id:music-content")?.name).toBe("nex/music-content");

  // JS passes only the shell props: the Swift store owns library, transport
  // and lyrics state.
  await app.waitUntil(() => nativeProps(app, "music-content")?.theme != null, { timeout: 5000 });
  const bar = nativeProps(app, "music-titlebar")!;
  expect(bar.sidebarOpen).toBe(true);
  expect(bar.dark).toBe(true);
  expect(bar.windowBackground).toBe(true);
  expect(bar.title).toBe(undefined);
  expect(bar.subtitle).toBe(undefined);

  const sidebarProps = nativeProps(app, "music-sidebar")!;
  expect(sidebarProps.dark).toBe(true);
  expect(sidebarProps.section).toBe(undefined);

  const contentProps = nativeProps(app, "music-content")!;
  expect(contentProps.dark).toBe(true);
  expect(contentProps.windowBackground).toBe(true);
  expect(String(contentProps.theme.accent)).toMatch(/^#/);
  expect(contentProps.tracks).toBe(undefined);
  expect(contentProps.currentId).toBe(undefined);
  expect(contentProps.playing).toBe(undefined);
  expect(app.storage()[LIBRARY_KEY]).toBe(undefined);

  // The sidebar runs the window's full height; the title bar sits over the content.
  const sidebarLayout = app.layout("id:music-sidebar")!;
  expect(sidebarLayout.y).toBe(0);
  expect(sidebarLayout.height).toBeGreaterThan(600);
  const barLayout = app.layout("id:music-titlebar")!;
  expect(barLayout.y).toBe(0);
  expect(barLayout.x).toBeGreaterThan(200);
  const contentLayout = app.layout("id:music-content")!;
  // Content runs under the overlaid title bar (full column height).
  expect(contentLayout.y).toBe(0);
  expect(contentLayout.height).toBeGreaterThan(600);

  // The sidebar's own toggle hides it: the slot animates to zero width and
  // the title bar spans the window carrying the toggle.
  expect(app.layout("id:music-sidebar-slot")!.width).toBe(260);
  await app.nativeEvent("id:music-sidebar", "toggleSidebar");
  await app.waitUntil(() => nativeProps(app, "music-titlebar")?.sidebarOpen === false, { timeout: 5000 });
  await app.waitUntil(() => (app.layout("id:music-sidebar-slot")?.width ?? 0) < 1, { timeout: 5000 });
  expect(app.layout("id:music-titlebar")!.x).toBeLessThan(150);
  await app.nativeEvent("id:music-titlebar", "toggleSidebar");
  await app.waitUntil(() => nativeProps(app, "music-titlebar")?.sidebarOpen === true, { timeout: 5000 });
  await app.waitUntil(() => app.layout("id:music-sidebar-slot")?.width === 260, { timeout: 5000 });

  // Swift reports Now Playing visibility: the overlay covers the whole window.
  await app.nativeEvent("id:music-content", "nowPlaying", { expanded: true, hasTrack: true });
  await app.waitFor("id:music-nowplaying", { timeout: 5000 });
  expect(app.nativeProps("id:music-nowplaying")?.name).toBe("nex/music-nowplaying");
  const overlayProps = nativeProps(app, "music-nowplaying")!;
  expect(String(overlayProps.theme.accent)).toMatch(/^#/);
  expect(overlayProps.tracks).toBe(undefined);
  const overlayLayout = app.layout("id:music-nowplaying")!;
  expect(overlayLayout.x).toBe(0);
  expect(overlayLayout.y).toBe(0);
  expect(overlayLayout.width).toBeGreaterThan(900);
  expect(overlayLayout.height).toBeGreaterThan(600);
  await app.nativeEvent("id:music-content", "nowPlaying", { expanded: false, hasTrack: true });
  await app.waitUntil(() => app.nativeProps("id:music-nowplaying") == null, { timeout: 5000 });

  // With no track loaded, an expanded flag alone keeps the overlay closed.
  await app.nativeEvent("id:music-content", "nowPlaying", { expanded: true, hasTrack: false });
  await new Promise((resolve) => setTimeout(resolve, 50));
  expect(app.nativeProps("id:music-nowplaying") == null).toBe(true);

  // Toasts from the Swift store appear as the shell's notices.
  await app.nativeEvent("id:music-content", "toast", {
    kind: "error",
    title: "Playback Error",
    body: "Could not play this track",
    ms: 0,
  });
  await app.waitUntil(() => app.texts().includes("Playback Error"), { timeout: 5000 });

  // The terminal view action switches away from the music view.
  await app.nativeEvent("id:music-titlebar", "terminal");
  await app.waitFor("id:session-sidebar", { timeout: 15000 });
  expect(app.shows("id:music-workspace")).toBe(false);
  app.dispose();
});

test("macOS leaves the saved library to Swift and keeps the TSX store idle", async () => {
  const tracks = [song("/music/one.mp3", "First Song", "Artist A", "Album One")];
  const library = JSON.stringify({ version: 1, tracks });
  const player = JSON.stringify({ volume: 0.5, repeat: "all" });
  const app = await open("../App.tsx", {
    width: 1000,
    height: 700,
    platform: "macos",
    storage: {
      [SETTINGS_KEY]: settings,
      [LIBRARY_KEY]: library,
      [PLAYER_KEY]: player,
    },
  });
  await app.waitFor("id:music-workspace", { timeout: 20000 });
  await app.waitUntil(() => nativeProps(app, "music-content")?.theme != null, { timeout: 5000 });
  expect(nativeProps(app, "music-content")?.tracks).toBe(undefined);
  expect(app.audio().length).toBe(0);
  expect(app.storage()[LIBRARY_KEY]).toBe(library);
  expect(app.storage()[PLAYER_KEY]).toBe(player);
  app.dispose();
});

test("other platforms keep the NSH-drawn sidebar and player", async () => {
  const tracks = [song("/music/one.mp3", "First Song", "Artist A"), song("/music/two.mp3", "Second Song", "Artist B")];
  const app = await open("../App.tsx", {
    width: 1000,
    height: 700,
    platform: "windows",
    storage: {
      [SETTINGS_KEY]: settings,
      [LIBRARY_KEY]: JSON.stringify({ version: 1, tracks }),
    },
  });
  await app.waitFor("id:music-track-0", { timeout: 20000 });
  expect(app.texts()).toContain("First Song");

  // The title bar's search button opens the music search panel; searching
  // for a song and pressing Return plays it.
  await app.press("id:music-search");
  await app.waitFor("id:music-search-panel", { timeout: 5000 });
  await app.type("id:music-search-input", "first");
  await app.waitUntil(() => app.texts().includes("First Song"), { timeout: 5000 });
  await app.submit("id:music-search-input");
  await app.waitUntil(() => app.audio().some((c) => c.command === "open" && c.src === "/music/one.mp3"), { timeout: 5000 });
  await app.waitUntil(() => app.shows("id:music-search-panel") === false, { timeout: 5000 });
  await app.waitFor("id:music-now-title", { timeout: 10000 });

  // Play/pause toggles the player.
  await app.press("id:music-play");
  await app.waitUntil(() => app.audio().some((c) => c.command === "pause"), { timeout: 5000 });
  await app.press("id:music-play");
  await app.waitUntil(() => app.audio().filter((c) => c.command === "resume").length >= 2, { timeout: 5000 });

  // A track that ends advances to the next one.
  await app.endAudio();
  await app.waitUntil(() => app.audio().some((c) => c.command === "open" && c.src === "/music/two.mp3"), { timeout: 5000 });
  await app.waitUntil(() => app.texts().includes("Second Song"), { timeout: 5000 });

  app.dispose();
});

test("macOS playback events drive the shell overlay through the content component", async () => {
  const app = await open("../App.tsx", {
    width: 900,
    height: 640,
    platform: "macos",
    storage: { [SETTINGS_KEY]: settings },
  });
  await app.waitFor("id:music-workspace", { timeout: 20000 });
  await app.waitUntil(() => nativeProps(app, "music-content")?.theme != null, { timeout: 5000 });
  // The content component reports whether a track is loaded as well as whether
  // Swift has Now Playing open.
  await app.nativeEvent("id:music-content", "nowPlaying", { expanded: true, hasTrack: true });
  await app.waitFor("id:music-nowplaying", { timeout: 5000 });
  await app.nativeEvent("id:music-nowplaying", "nowPlaying", { expanded: false, hasTrack: false });
  await app.waitUntil(() => app.nativeProps("id:music-nowplaying") == null, { timeout: 5000 });
  app.dispose();
});
