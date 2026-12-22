// The macOS SwiftUI components bridged through NSH's native component API
// (registered in ext/nex-native as `nex/music-titlebar`,
// `nex/music-sidebar`, `nex/music-content` and `nex/music-nowplaying`).
// On macOS Swift owns the music library, playback and lyrics; JS only passes
// the few shell props (appearance, window background, sidebar, theme) and
// handles the events Swift reports back (toasts, Now Playing visibility and
// the title bar's window actions). Other platforms use the NSH-drawn views in
// MusicTitleBar.tsx, MusicSidebar.tsx and PlayerContent.tsx.

import { computed, nativeComponent } from "nsh";
import { color } from "../ui";

export interface NativeMusicTheme {
  accent: string;
  accentForeground: string;
  foreground: string;
  secondary: string;
  muted: string;
  card: string;
  separator: string;
  destructive: string;
}

/** Theme colours the SwiftUI content draws with (window background shows through). */
export const nativeContentTheme = computed<NativeMusicTheme>(() => ({
  accent: color("toggle-on"),
  accentForeground: color("primary-foreground"),
  foreground: color("foreground"),
  secondary: color("fg-secondary"),
  muted: color("fg-muted"),
  card: color("card"),
  separator: color("separator"),
  destructive: color("destructive"),
}));

export type NativeMusicToast = {
  kind: "info" | "error" | "working" | "blocked" | "done" | "success";
  title: string;
  body?: string | null;
  ms?: number;
};

export type NativeMusicNowPlaying = {
  expanded: boolean;
  hasTrack: boolean;
};

export type NativeMusicTitleBarProps = {
  sidebarOpen: boolean;
  dark: boolean;
  windowBackground: boolean;
};

export type NativeMusicTitleBarEvents = {
  toggleSidebar: null;
  terminal: null;
  settings: null;
};

/** The macOS SwiftUI title bar. */
export const NativeMusicTitleBar = nativeComponent<NativeMusicTitleBarProps, NativeMusicTitleBarEvents>(
  "nex/music-titlebar",
  {
    props: ["sidebarOpen", "dark", "windowBackground"],
    events: ["toggleSidebar", "terminal", "settings"],
  },
);

export type NativeMusicSidebarProps = {
  dark: boolean;
};

export type NativeMusicSidebarEvents = {
  toggleSidebar: null;
};

/** The macOS SwiftUI menu sidebar: Discover, Songs, Albums, Artists. */
export const NativeMusicSidebar = nativeComponent<NativeMusicSidebarProps, NativeMusicSidebarEvents>(
  "nex/music-sidebar",
  {
    props: ["dark"],
    events: ["toggleSidebar"],
  },
);

export type NativeMusicContentProps = {
  sidebarOpen: boolean;
  dark: boolean;
  windowBackground: boolean;
  theme: NativeMusicTheme;
};

export type NativeMusicContentEvents = {
  toast: NativeMusicToast;
  nowPlaying: NativeMusicNowPlaying;
  searchOpen: boolean;
};

const contentProps = ["sidebarOpen", "dark", "windowBackground", "theme"] as const;
const contentEvents = ["toast", "nowPlaying", "searchOpen"] as const;

/** The macOS SwiftUI music content: Discover/Songs/Albums/Artists, the
 * floating glass player bar and the expanded Now Playing view. */
export const NativeMusicContent = nativeComponent<NativeMusicContentProps, NativeMusicContentEvents>(
  "nex/music-content",
  {
    props: [...contentProps],
    events: [...contentEvents],
  },
);

/** The macOS SwiftUI full-window Now Playing overlay. */
export const NativeMusicNowPlaying = nativeComponent<NativeMusicContentProps, NativeMusicContentEvents>(
  "nex/music-nowplaying",
  {
    props: [...contentProps],
    events: [...contentEvents],
  },
);

/** The macOS SwiftUI full-window music search overlay (mask, field and panel). */
export const NativeMusicSearch = nativeComponent<NativeMusicContentProps, NativeMusicContentEvents>(
  "nex/music-search",
  {
    props: [...contentProps],
    events: [...contentEvents],
  },
);
