// The music content in SwiftUI: Discover, Songs, Albums and Artists, the
// floating liquid-glass player bar and the expanded Now Playing view.
// Text and controls sit on the window background (the hosting view is
// transparent underneath), matching the rest of the window. The views
// observe the shared Swift store (NexMusicStore.swift); JS only supplies
// the theme colours and reports toasts/Now Playing visibility back.

import AppKit
import Combine
import SwiftUI

// MARK: - Model

struct NexAlbum: Identifiable {
    let id: String
    let title: String
    let artist: String
    let cover: String?
    let tracks: [NexTrack]
}

struct NexArtist: Identifiable {
    let id: String
    let name: String
    let cover: String?
    let tracks: [NexTrack]
}

func nexBuildAlbums(_ source: [NexTrack]) -> [NexAlbum] {
    var order: [String] = []
    var groups: [String: [NexTrack]] = [:]
    for track in source {
        let raw = track.album.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = raw.isEmpty ? "Unknown Album" : raw
        if groups[key] == nil {
            order.append(key)
            groups[key] = []
        }
        groups[key]?.append(track)
    }
    let list: [NexAlbum] = order.map { key in
        let tracks = groups[key] ?? []
        let artist = tracks.first(where: { !$0.artist.isEmpty })?.artist ?? "Unknown Artist"
        let cover = tracks.first(where: { $0.cover != nil })?.cover
        return NexAlbum(id: key, title: key, artist: artist, cover: cover, tracks: tracks)
    }
    return list.sorted { $0.title.lowercased() < $1.title.lowercased() }
}

func nexBuildArtists(_ source: [NexTrack]) -> [NexArtist] {
    var order: [String] = []
    var groups: [String: [NexTrack]] = [:]
    for track in source {
        let raw = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = raw.isEmpty ? "Unknown Artist" : raw
        if groups[key] == nil {
            order.append(key)
            groups[key] = []
        }
        groups[key]?.append(track)
    }
    let list: [NexArtist] = order.map { key in
        let tracks = groups[key] ?? []
        let cover = tracks.first(where: { $0.cover != nil })?.cover
        return NexArtist(id: key, name: key, cover: cover, tracks: tracks)
    }
    return list.sorted { $0.name.lowercased() < $1.name.lowercased() }
}

final class NexContentModel: ObservableObject {
    /// The library, transport and lyrics live in the shared Swift store; this
    /// model adds the view's local interface state (hover, scrubbing) and
    /// theme colours.
    let store = NexMusicStore.shared

    @Published var lyricLines: [NexLyricLine] = []
    @Published var lyricCenters: [Int: CGFloat] = [:]
    @Published var sidebarOpen = true
    @Published var dark = true
    @Published var windowBackground = true

    @Published var accentHex = "#2f81f7"
    @Published var accentForegroundHex = "#ffffff"
    @Published var foregroundHex = "#e6edf3"
    @Published var secondaryHex = "#8b949e"
    @Published var mutedHex = "#6e7681"
    @Published var cardHex = "#12161a"
    @Published var separatorHex = "#26292d"
    @Published var destructiveHex = "#ff5658"

    // Local interface state.
    @Published var hoveredRowId: String? = nil
    @Published var draggingSeek = false
    @Published var seekDraft: Double = 0
    @Published var draggingVolume = false
    @Published var volumeDraft: Double = 0.8

    /// Kept alive with the view so the weak shell registry drops its callback
    /// when the native view is deallocated.
    private var shell: NexShellTarget?
    private var cancellables = Set<AnyCancellable>()

    init(ctx: UnsafeMutableRawPointer? = nil, emit: NexEmitCallback? = nil) {
        if let emit {
            shell = NexShell.shared.register(ctx: ctx, emit: emit)
        }
        volumeDraft = store.volume
        lyricLines = nexLyricLines(store.lyrics ?? "")
        store.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        store.$searchOpen
            .sink { [weak self] open in
                if open { self?.hoveredRowId = nil }
            }
            .store(in: &cancellables)
        store.$lyrics
            .sink { [weak self] text in
                guard let self else { return }
                self.lyricLines = nexLyricLines(text ?? "")
                self.lyricCenters = [:]
            }
            .store(in: &cancellables)
        if let shell {
            // Report the current Now Playing visibility once the native view is
            // mounted (not while the hosting view is still being created).
            DispatchQueue.main.async { [weak self] in
                guard let self, self.shell === shell else { return }
                self.store.emitNowPlayingState()
                NexShell.shared.emit("searchOpen", self.store.searchOpen)
            }
        }
    }

    // MARK: Store state

    var section: String { store.section }
    var tracks: [NexTrack] { store.tracks }
    var searchOpen: Bool { store.searchOpen }
    var searchQuery: String {
        get { store.searchQuery }
        set { store.searchQuery = newValue }
    }
    var currentId: String? { store.currentId }
    var playing: Bool { store.playing }
    var buffering: Bool { store.buffering }
    var position: Double { store.position }
    var duration: Double { store.duration }
    var volume: Double {
        get { store.volume }
        set { store.setVolume(newValue) }
    }
    var repeatMode: String { store.repeatMode }
    var shuffle: Bool { store.shuffle }
    var lyrics: String { store.lyrics ?? "" }
    var expanded: Bool { store.expanded }
    var selectedAlbum: String? {
        get { store.selectedAlbum }
        set { store.selectedAlbum = newValue }
    }
    var selectedArtist: String? {
        get { store.selectedArtist }
        set { store.selectedArtist = newValue }
    }

    func beginSeek(_ target: Double) { store.beginSeek(target) }
    func seek(_ seconds: Double) { store.seek(seconds) }
    func play(_ id: String) { store.playTrack(id) }
    func remove(_ id: String) { store.removeTrack(id) }
    func importFiles() { store.importMusicFiles() }
    func importFolder() { store.importMusicFolder() }
    func closeSearch() { store.closeSearch() }

    func update(json: String) {
        guard let obj = nexParseObject(json) else { return }
        if let v = obj["sidebarOpen"] as? Bool, v != sidebarOpen { sidebarOpen = v }
        if let v = obj["dark"] as? Bool, v != dark { dark = v }
        if let v = obj["windowBackground"] as? Bool, v != windowBackground { windowBackground = v }
        guard let theme = obj["theme"] as? [String: Any] else { return }
        if let v = theme["accent"] as? String, v != accentHex { accentHex = v }
        if let v = theme["accentForeground"] as? String, v != accentForegroundHex { accentForegroundHex = v }
        if let v = theme["foreground"] as? String, v != foregroundHex { foregroundHex = v }
        if let v = theme["secondary"] as? String, v != secondaryHex { secondaryHex = v }
        if let v = theme["muted"] as? String, v != mutedHex { mutedHex = v }
        if let v = theme["card"] as? String, v != cardHex { cardHex = v }
        if let v = theme["separator"] as? String, v != separatorHex { separatorHex = v }
        if let v = theme["destructive"] as? String, v != destructiveHex { destructiveHex = v }
    }

    var albums: [NexAlbum] { nexBuildAlbums(tracks) }

    var artists: [NexArtist] { nexBuildArtists(tracks) }

    var currentTrack: NexTrack? {
        guard let id = currentId else { return nil }
        return tracks.first { $0.id == id }
    }

    var displayPosition: Double {
        let raw = draggingSeek ? seekDraft : position
        let upper = max(0, duration)
        if upper <= 0 { return max(0, raw) }
        return min(max(0, raw), upper)
    }

    var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, position / duration))
    }
}

/// A section's scroll view: it fills the content column under the title
/// bar, insets its content by the bar's height on top and lets content scroll
/// beneath the bar.
struct NexSectionScroll<Content: View>: View {
    let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        ScrollView {
            content()
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: 52)
        }
    }
}

// MARK: - Shared content pieces

enum NexCoverCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        return cache
    }()

    static func image(_ path: String?) -> NSImage? {
        guard let path, !path.isEmpty else { return nil }
        let key = path as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

struct NexCoverArt: View {
    let title: String
    let size: CGFloat
    let corner: CGFloat
    let accentHex: String
    let accentForegroundHex: String
    let cover: String?

    private var initial: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "M" }
        return String(first).uppercased()
    }

    var body: some View {
        ZStack {
            if let image = NexCoverCache.image(cover) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: accentHex), Color(hex: accentHex).opacity(0.55)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Text(initial)
                    .font(.system(size: size * 0.36, weight: .bold))
                    .foregroundStyle(Color(hex: accentForegroundHex))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }
}

struct NexEmptyLibrary: View {
    @ObservedObject var model: NexContentModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().fill(Color(hex: model.accentHex).opacity(0.92))
                Image(systemName: "music.note")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(Color(hex: model.accentForegroundHex))
            }
            .frame(width: 84, height: 84)
            Text("Your Music, Locally")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(Color.primary)
            Text("Import audio files or an entire folder from your computer to build your library.")
                .font(.system(size: 13))
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            HStack(spacing: 10) {
                Button(action: { model.importFiles() }) {
                    Label("Import Files", systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(hex: model.accentForegroundHex))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color(hex: model.accentHex)))
                }
                .buttonStyle(.plain)
                Button(action: { model.importFolder() }) {
                    Label("Import Folder", systemImage: "folder")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.primary.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct NexTrackRow: View {
    @ObservedObject var model: NexContentModel
    let track: NexTrack
    let showAlbum: Bool
    let onPlay: () -> Void
    let onRemove: () -> Void

    private var isCurrent: Bool { model.currentId == track.id }
    private var isHovered: Bool { model.hoveredRowId == track.id }

    private var subtitle: String {
        if showAlbum && !track.album.isEmpty {
            let artist = track.artist.isEmpty ? "Unknown Artist" : track.artist
            return "\(artist) — \(track.album)"
        }
        return track.subtitle
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    NexCoverArt(
                        title: track.title,
                        size: 40,
                        corner: 8,
                        accentHex: model.accentHex,
                        accentForegroundHex: model.accentForegroundHex,
                        cover: track.cover
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title)
                            .font(.system(size: 13, weight: isCurrent ? .semibold : .regular))
                            .foregroundStyle(isCurrent ? Color(hex: model.accentHex) : Color.primary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isCurrent && model.playing {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(hex: model.accentHex))
            }
            if isHovered {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.secondary.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help("Remove \(track.title)")
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(isCurrent ? 0.12 : (isHovered ? 0.06 : 0)))
        )
        .onHover { inside in
            // The search overlay covers the list: hovering it must not light up
            // the rows behind it.
            if model.searchOpen {
                if model.hoveredRowId == track.id { model.hoveredRowId = nil }
                return
            }
            if inside {
                model.hoveredRowId = track.id
            } else if model.hoveredRowId == track.id {
                model.hoveredRowId = nil
            }
        }
    }
}

/// A back row used by album and artist details.
struct NexBackButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .medium))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Back to \(title)")
    }
}

// MARK: - Discover

struct NexTrackCard: View {
    @ObservedObject var model: NexContentModel
    let track: NexTrack
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                NexCoverArt(
                    title: track.title,
                    size: 132,
                    corner: 14,
                    accentHex: model.accentHex,
                    accentForegroundHex: model.accentForegroundHex,
                    cover: track.cover
                )
                Text(track.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .frame(width: 132, alignment: .leading)
                Text(track.artist.isEmpty ? "Unknown Artist" : track.artist)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .frame(width: 132, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .help("Play \(track.title)")
    }
}

struct NexDiscoverView: View {
    @ObservedObject var model: NexContentModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    private var recent: [NexTrack] {
        Array(model.tracks.reversed().prefix(12))
    }

    var body: some View {
        if model.tracks.isEmpty {
            NexEmptyLibrary(model: model, ctx: ctx, emit: emit)
        } else {
            NexSectionScroll {
                VStack(alignment: .leading, spacing: 24) {
                    recentSection
                    albumsSection
                }
                .padding(.horizontal, 12)
                .padding(.top, 18)
                .padding(.bottom, 110)
            }
        }
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recently Added")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.primary)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(recent) { track in
                        NexTrackCard(model: model, track: track) {
                            model.play(track.id)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var albumsSection: some View {
        let albums = model.albums
        return VStack(alignment: .leading, spacing: 12) {
            if !albums.isEmpty {
                Text("Albums")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.primary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 16)], alignment: .leading, spacing: 18) {
                    ForEach(albums) { album in
                        NexAlbumCard(model: model, album: album) {
                            if let first = album.tracks.first {
                                model.play(first.id)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct NexAlbumCard: View {
    @ObservedObject var model: NexContentModel
    let album: NexAlbum
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                NexCoverArt(
                    title: album.title,
                    size: 132,
                    corner: 14,
                    accentHex: model.accentHex,
                    accentForegroundHex: model.accentForegroundHex,
                    cover: album.cover
                )
                Text(album.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .frame(width: 132, alignment: .leading)
                Text("\(album.artist) · \(album.tracks.count) \(album.tracks.count == 1 ? "song" : "songs")")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .frame(width: 132, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .help("Play \(album.title)")
    }
}

// MARK: - Songs

struct NexSongsView: View {
    @ObservedObject var model: NexContentModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        if model.tracks.isEmpty {
            NexEmptyLibrary(model: model, ctx: ctx, emit: emit)
        } else {
            NexSectionScroll {
                VStack(spacing: 0) {
                    LazyVStack(spacing: 2) {
                        ForEach(model.tracks) { track in
                            row(track)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 18)
                }
                .padding(.bottom, 110)
            }
        }
    }

    private func row(_ track: NexTrack) -> some View {
        NexTrackRow(
            model: model,
            track: track,
            showAlbum: true,
            onPlay: { model.play(track.id) },
            onRemove: { model.remove(track.id) }
        )
    }
}

// MARK: - Albums

struct NexAlbumsView: View {
    @ObservedObject var model: NexContentModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        if model.tracks.isEmpty {
            NexEmptyLibrary(model: model, ctx: ctx, emit: emit)
        } else if let id = model.selectedAlbum, let album = model.albums.first(where: { $0.id == id }) {
            NexAlbumDetail(model: model, album: album, ctx: ctx, emit: emit)
        } else {
            albumGrid
        }
    }

    private var albumGrid: some View {
        let albums = model.albums
        return NexSectionScroll {
            VStack(spacing: 0) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 18)], alignment: .leading, spacing: 22) {
                    ForEach(albums) { album in
                        NexAlbumGridCard(model: model, album: album) {
                            model.selectedAlbum = album.id
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 18)
            }
            .padding(.bottom, 110)
        }
    }
}

struct NexAlbumGridCard: View {
    @ObservedObject var model: NexContentModel
    let album: NexAlbum
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                NexCoverArt(
                    title: album.title,
                    size: 148,
                    corner: 16,
                    accentHex: model.accentHex,
                    accentForegroundHex: model.accentForegroundHex,
                    cover: album.cover
                )
                Text(album.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .frame(width: 148, alignment: .leading)
                Text("\(album.artist) · \(album.tracks.count) \(album.tracks.count == 1 ? "song" : "songs")")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .frame(width: 148, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .help("Open \(album.title)")
    }
}

struct NexAlbumDetail: View {
    @ObservedObject var model: NexContentModel
    let album: NexAlbum
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        NexSectionScroll {
            VStack(alignment: .leading, spacing: 0) {
                NexBackButton(title: "Albums") { model.selectedAlbum = nil }
                    .padding(.leading, 2)
                    .padding(.top, 10)

            HStack(alignment: .bottom, spacing: 18) {
                NexCoverArt(
                    title: album.title,
                    size: 140,
                    corner: 16,
                    accentHex: model.accentHex,
                    accentForegroundHex: model.accentForegroundHex,
                    cover: album.cover
                )
                .shadow(color: .black.opacity(0.25), radius: 12, x: 0, y: 6)
                VStack(alignment: .leading, spacing: 5) {
                    Text(album.title)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                    Text(album.artist)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                    Text("\(album.tracks.count) \(album.tracks.count == 1 ? "song" : "songs")")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.secondary.opacity(0.8))
                    if let first = album.tracks.first {
                        Button(action: { model.play(first.id) }) {
                            Label("Play", systemImage: "play.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(hex: model.accentForegroundHex))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Color(hex: model.accentHex)))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 16)

                LazyVStack(spacing: 2) {
                    ForEach(album.tracks) { track in
                        NexTrackRow(
                            model: model,
                            track: track,
                            showAlbum: false,
                            onPlay: { model.play(track.id) },
                            onRemove: { model.remove(track.id) }
                        )
                    }
                }
                .padding(.horizontal, 4)
            }
            .padding(.bottom, 110)
        }
    }
}

// MARK: - Artists

struct NexArtistsView: View {
    @ObservedObject var model: NexContentModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        if model.tracks.isEmpty {
            NexEmptyLibrary(model: model, ctx: ctx, emit: emit)
        } else if let name = model.selectedArtist, let artist = model.artists.first(where: { $0.id == name }) {
            NexArtistDetail(model: model, artist: artist, ctx: ctx, emit: emit)
        } else {
            artistList
        }
    }

    private var artistList: some View {
        let artists = model.artists
        return NexSectionScroll {
            VStack(spacing: 0) {
                LazyVStack(spacing: 4) {
                    ForEach(artists) { artist in
                        Button(action: { model.selectedArtist = artist.id }) {
                            HStack(spacing: 12) {
                                NexCoverArt(
                                    title: artist.name,
                                    size: 38,
                                    corner: 19,
                                    accentHex: model.accentHex,
                                    accentForegroundHex: model.accentForegroundHex,
                                    cover: artist.cover
                                )
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(artist.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                    Text("\(artist.tracks.count) \(artist.tracks.count == 1 ? "song" : "songs")")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Color.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.secondary.opacity(0.8))
                            }
                            .padding(.vertical, 7)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Open \(artist.name)")
                    }
                }
                .padding(.horizontal, 4)
                .padding(.top, 18)
            }
            .padding(.bottom, 110)
        }
    }
}

struct NexArtistDetail: View {
    @ObservedObject var model: NexContentModel
    let artist: NexArtist
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        NexSectionScroll {
            VStack(alignment: .leading, spacing: 0) {
                NexBackButton(title: "Artists") { model.selectedArtist = nil }
                    .padding(.leading, 2)
                    .padding(.top, 10)

            HStack(alignment: .center, spacing: 16) {
                NexCoverArt(
                    title: artist.name,
                    size: 96,
                    corner: 48,
                    accentHex: model.accentHex,
                    accentForegroundHex: model.accentForegroundHex,
                    cover: artist.cover
                )
                VStack(alignment: .leading, spacing: 5) {
                    Text(artist.name)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                    Text("\(artist.tracks.count) \(artist.tracks.count == 1 ? "song" : "songs")")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary.opacity(0.8))
                    if let first = artist.tracks.first {
                        Button(action: { model.play(first.id) }) {
                            Label("Play", systemImage: "play.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(hex: model.accentForegroundHex))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Color(hex: model.accentHex)))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 16)

                LazyVStack(spacing: 2) {
                    ForEach(artist.tracks) { track in
                        NexTrackRow(
                            model: model,
                            track: track,
                            showAlbum: true,
                            onPlay: { model.play(track.id) },
                            onRemove: { model.remove(track.id) }
                        )
                    }
                }
                .padding(.horizontal, 4)
            }
            .padding(.bottom, 110)
        }
    }
}

// MARK: - Section switch

struct NexSectionContent: View {
    @ObservedObject var model: NexContentModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    @ViewBuilder
    var body: some View {
        switch model.section {
        case "songs":
            NexSongsView(model: model, ctx: ctx, emit: emit)
        case "albums":
            NexAlbumsView(model: model, ctx: ctx, emit: emit)
        case "artists":
            NexArtistsView(model: model, ctx: ctx, emit: emit)
        default:
            NexDiscoverView(model: model, ctx: ctx, emit: emit)
        }
    }
}

// MARK: - Floating player bar

struct NexPlayerBar: View {
    @ObservedObject var model: NexContentModel
    let track: NexTrack?
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    private var fraction: CGFloat {
        guard track != nil else { return 0 }
        return CGFloat(min(1, max(0, model.progressFraction)))
    }

    private var title: String { track?.title ?? "Not Playing" }
    private var subtitle: String { track?.subtitle ?? "Choose a song from your library" }
    private var hasTrack: Bool { track != nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: {
                    if hasTrack { model.store.toggleExpanded() }
                }) {
                    HStack(spacing: 10) {
                        NexCoverArt(
                            title: title,
                            size: 40,
                            corner: 9,
                            accentHex: hasTrack ? model.accentHex : model.mutedHex,
                            accentForegroundHex: model.accentForegroundHex,
                            cover: track?.cover
                        )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                            Text(subtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        }
                        if model.buffering && hasTrack {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.7)
                        }
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(hasTrack ? "Show Now Playing" : "Not Playing")

                HStack(spacing: 4) {
                    NexToolbarButton(symbol: "backward.fill", help: "Previous Track") {
                        if hasTrack { model.store.previousTrack() }
                    }
                    .opacity(hasTrack ? 1 : 0.4)
                    .disabled(!hasTrack)
                    NexToolbarButton(symbol: model.playing ? "pause.fill" : "play.fill", help: model.playing ? "Pause" : "Play") {
                        if hasTrack { model.store.togglePlay() }
                    }
                    .opacity(hasTrack ? 1 : 0.4)
                    .disabled(!hasTrack)
                    NexToolbarButton(symbol: "forward.fill", help: "Next Track") {
                        if hasTrack { model.store.nextTrack() }
                    }
                    .opacity(hasTrack ? 1 : 0.4)
                    .disabled(!hasTrack)
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, 12)
            .padding(.top, 9)
            .padding(.bottom, 7)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule()
                        .fill(Color(hex: model.accentHex))
                        .frame(width: geo.size.width * fraction)
                }
            }
            .frame(height: 3)
            .padding(.horizontal, 16)
            .padding(.bottom, 9)
        }
        .modifier(NexFloatingGlass(corner: 26))
    }
}

// MARK: - Now Playing (full window)

struct NexLyricWord: Identifiable, Equatable {
    let id: Int
    let start: Double
    let end: Double
    let text: String
}

struct NexLyricBackground: Equatable {
    let start: Double?
    let end: Double?
    let text: String
    let words: [NexLyricWord]
    let translation: String?
    let romanization: String?
}

struct NexLyricLine: Identifiable, Equatable {
    let id: Int
    let start: Double?
    let end: Double?
    let text: String
    let words: [NexLyricWord]
    let translation: String?
    /// TTML duet line assigned to the right side (AMLL `isDuet`).
    var isDuet: Bool = false
    var romanization: String? = nil
    var background: NexLyricBackground? = nil
}

private func nexIsCJK(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first else { return false }
    switch scalar.value {
    case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF:
        return true
    default:
        return false
    }
}

private func nexIsCJKPunctuation(_ ch: Character) -> Bool {
    guard let scalar = ch.unicodeScalars.first else { return false }
    switch scalar.value {
    case 0x3000...0x303F, 0xFF00...0xFFEF:
        return !ch.isASCII
    default:
        return false
    }
}

private func nexParseTimestamp(_ raw: Substring) -> Double? {
    let text = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
    guard !text.isEmpty, text.unicodeScalars.allSatisfy({ "0123456789.:".unicodeScalars.contains($0) }) else { return nil }
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count >= 2,
          let first = Double(parts[0].trimmingCharacters(in: .whitespaces)),
          let second = Double(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
    if parts.count >= 3, let third = Double(parts[2].trimmingCharacters(in: .whitespaces)) {
        return first * 3600 + second * 60 + third
    }
    return first * 60 + second
}

private struct NexRawSegment {
    let time: Double?
    let text: String
}

private func nexParseInlineSegments(_ text: String) -> (hasTags: Bool, segs: [NexRawSegment]) {
    guard text.contains("<") else { return (false, []) }
    var segs: [NexRawSegment] = []
    var buffer = ""
    var current: Double? = nil
    var hasTags = false
    var i = text.startIndex
    while i < text.endIndex {
        let ch = text[i]
        if ch == "<", let close = text[i...].firstIndex(of: ">") {
            let inner = text[text.index(after: i)..<close]
            if let t = nexParseTimestamp(inner) {
                hasTags = true
                if !buffer.isEmpty {
                    segs.append(NexRawSegment(time: current, text: buffer))
                    buffer = ""
                }
                current = t
                i = text.index(after: close)
                continue
            }
        }
        buffer.append(ch)
        i = text.index(after: i)
    }
    if !buffer.isEmpty {
        segs.append(NexRawSegment(time: current, text: buffer))
    }
    return (hasTags, segs)
}

private func nexTokenize(_ text: String) -> [String] {
    var tokens: [String] = []
    var latin = ""
    func flushLatin() {
        if !latin.isEmpty {
            tokens.append(latin)
            latin = ""
        }
    }
    for ch in text {
        if ch.isWhitespace {
            flushLatin()
            continue
        }
        if nexIsCJK(ch) {
            flushLatin()
            tokens.append(String(ch))
        } else if nexIsCJKPunctuation(ch) {
            flushLatin()
            if let last = tokens.last {
                tokens[tokens.count - 1] = last + String(ch)
            } else {
                tokens.append(String(ch))
            }
        } else {
            latin.append(ch)
        }
    }
    flushLatin()
    return tokens
}

private func nexTokenWeight(_ token: String) -> Double {
    var weight = 0.0
    for ch in token {
        if ch.isWhitespace || ch.isPunctuation || nexIsCJKPunctuation(ch) { continue }
        weight += 1.0
    }
    return max(0.35, weight)
}

private func nexWordDisplay(_ text: String, next: String?) -> String {
    guard let last = text.last else { return text }
    if nexIsCJK(last) || nexIsCJKPunctuation(last) { return text }
    guard let next, let first = next.first else { return text }
    let closing = ",.!?;:%)]}>，。！？、；：）】》”’"
    if closing.contains(first) { return text }
    return text + " "
}

private struct NexRawEntry {
    let start: Double
    let text: String
    let segs: [NexRawSegment]?
}

private struct NexRawGroup {
    let start: Double
    var main: NexRawEntry
    var translation: String?
}


// MARK: - TTML (Apple Music / AMLL word-timed lyrics)

private func nexParseTTMLTime(_ raw: String?) -> Double? {
    guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    var scale = 1.0
    let lower = text.lowercased()
    if lower.hasSuffix("ms") {
        text.removeLast(2)
        scale = 0.001
    } else if lower.hasSuffix("s") {
        text.removeLast()
    } else if lower.hasSuffix("m") {
        text.removeLast()
        scale = 60.0
    } else if lower.hasSuffix("h") {
        text.removeLast()
        scale = 3600.0
    }
    text = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
    if text.contains(":") {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.allSatisfy({ $0 != nil }) else { return nil }
        let values = parts.map { $0! }
        if values.count == 3 { return (values[0] * 3600 + values[1] * 60 + values[2]) * scale }
        if values.count == 2 { return (values[0] * 60 + values[1]) * scale }
        return nil
    }
    guard let value = Double(text) else { return nil }
    return value * scale
}

private func nexTTMLJoinText(_ words: [String]) -> String {
    var out = ""
    for (i, raw) in words.enumerated() {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { continue }
        if !out.isEmpty {
            let prev = out.last!
            let next = text.first!
            let cjkPrev = nexIsCJK(prev)
            let closing = ",.!?;:%)]}>，。！？、；：）】》”’".contains(next)
            if !closing && !nexIsCJKPunctuation(prev) && !cjkPrev {
                out += " "
            }
        }
        out += text
    }
    return out
}

private final class NexTTMLNode {
    let name: String
    let attrs: [String: String]
    var children: [Child] = []

    enum Child {
        case text(String)
        case node(NexTTMLNode)
    }

    init(name: String, attrs: [String: String]) {
        self.name = name
        self.attrs = attrs
    }

    var textContent: String {
        var out = ""
        for child in children {
            switch child {
            case .text(let s): out += s
            case .node(let n): out += n.textContent
            }
        }
        return out
    }

    func attr(_ name: String) -> String? {
        let target = name.lowercased()
        for (key, value) in attrs {
            let k = key.lowercased()
            if k == target || k.hasSuffix(":" + target) { return value }
        }
        return nil
    }

    func firstChild(_ local: String) -> NexTTMLNode? {
        for child in children {
            if case .node(let n) = child, n.name == local { return n }
        }
        return nil
    }

    func descendants(_ local: String) -> [NexTTMLNode] {
        var out: [NexTTMLNode] = []
        func visit(_ node: NexTTMLNode) {
            for child in node.children {
                if case .node(let n) = child {
                    if n.name == local { out.append(n) }
                    visit(n)
                }
            }
        }
        visit(self)
        return out
    }
}

private final class NexTTMLTreeParser: NSObject, XMLParserDelegate {
    var root: NexTTMLNode?
    private var stack: [NexTTMLNode] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
        let node = NexTTMLNode(name: local, attrs: attributeDict)
        if let parent = stack.last {
            parent.children.append(.node(node))
        } else {
            root = node
        }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.children.append(.text(string))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }
}

private struct NexTTMLSubEntry {
    let lang: String
    let text: String
}

private final class NexTTMLParser {
    struct Word {
        var start: Double?
        var end: Double?
        var text: String
        var endsWithSpace: Bool = false
    }

    struct Background {
        var begin: Double?
        var end: Double?
        var text: String
        var words: [Word]
        var translation: [NexTTMLSubEntry]
        var romanization: [NexTTMLSubEntry]
    }

    struct RawLine {
        var begin: Double?
        var end: Double?
        var text: String
        var words: [Word]
        var translation: [NexTTMLSubEntry]
        var romanization: [NexTTMLSubEntry]
        var agentId: String?
        var key: String?
        var background: Background?
    }

    struct CommonContent {
        var text = ""
        var words: [Word] = []
        var translation: [NexTTMLSubEntry] = []
        var romanization: [NexTTMLSubEntry] = []
        var bgTranslation: [NexTTMLSubEntry] = []
        var bgRomanization: [NexTTMLSubEntry] = []
        var background: Background?
    }

    var lines: [RawLine] = []
    var agents: [String: String] = [:]
    var sidecarTrans: [String: [NexTTMLSubEntry]] = [:]
    var sidecarBgTrans: [String: [NexTTMLSubEntry]] = [:]
    var sidecarRoman: [String: [NexTTMLSubEntry]] = [:]
    var sidecarBgRoman: [String: [NexTTMLSubEntry]] = [:]

    private static func normalize(_ text: String, trim: Bool = true) -> String {
        let collapsed = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return trim ? collapsed.trimmingCharacters(in: .whitespacesAndNewlines) : collapsed
    }

    private static func stripWrappingParens(_ text: String) -> String {
        var out = text
        out = out.replacingOccurrences(of: "^[（(]+", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "[)）]+$", with: "", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripLeadingParens(_ text: String) -> String {
        text.replacingOccurrences(of: "^[（(]+\\s*", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripTrailingParens(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s*[)）]+$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func parse(root: NexTTMLNode) {
        if let head = root.firstChild("head") {
            parseHead(head)
        }
        if let body = root.firstChild("body") {
            for child in body.children {
                guard case .node(let node) = child else { continue }
                if node.name == "p" {
                    if let line = parseLine(node) { lines.append(line) }
                } else if node.name == "div" {
                    for p in node.descendants("p") {
                        if let line = parseLine(p) { lines.append(line) }
                    }
                }
            }
        }
    }

    private func parseHead(_ head: NexTTMLNode) {
        for agent in head.descendants("agent") {
            guard let id = agent.attr("id"), !id.isEmpty else { continue }
            agents[id] = (agent.attr("type") ?? "").lowercased()
        }
        for meta in head.descendants("itunesmetadata") {
            for container in meta.descendants("translations") {
                parseTranslationContainer(container)
            }
            for container in meta.descendants("transliterations") {
                parseTransliterationContainer(container)
            }
        }
    }

    private func parseTranslationContainer(_ container: NexTTMLNode) {
        for item in container.descendants("translation") {
            let lang = item.attr("lang") ?? ""
            for textNode in item.descendants("text") {
                guard let forId = textNode.attr("for"), !forId.isEmpty else { continue }
                let content = parseCommonContent(textNode)
                let mainText = Self.normalize(content.text)
                if !mainText.isEmpty {
                    sidecarTrans[forId, default: []].append(NexTTMLSubEntry(lang: lang, text: mainText))
                }
                if let bg = content.background {
                    let bgText = Self.normalize(bg.text)
                    if !bgText.isEmpty {
                        sidecarBgTrans[forId, default: []].append(NexTTMLSubEntry(lang: lang, text: bgText))
                    }
                }
            }
        }
    }

    private func parseTransliterationContainer(_ container: NexTTMLNode) {
        for item in container.descendants("transliteration") {
            let lang = item.attr("lang") ?? ""
            for textNode in item.descendants("text") {
                guard let forId = textNode.attr("for"), !forId.isEmpty else { continue }
                let content = parseCommonContent(textNode)
                let mainText = Self.normalize(content.text)
                if !mainText.isEmpty {
                    sidecarRoman[forId, default: []].append(NexTTMLSubEntry(lang: lang, text: mainText))
                }
                if let bg = content.background {
                    let bgText = Self.normalize(bg.text)
                    if !bgText.isEmpty {
                        sidecarBgRoman[forId, default: []].append(NexTTMLSubEntry(lang: lang, text: bgText))
                    }
                }
            }
        }
    }

    private func parseLine(_ p: NexTTMLNode) -> RawLine? {
        var content = parseCommonContent(p)
        if var bg = content.background {
            bg.translation += content.bgTranslation
            bg.romanization += content.bgRomanization
            content.background = bg
        }
        let keyAttr = p.attr("key")
        let key = (keyAttr?.isEmpty == false) ? keyAttr : nil
        let beginAttr = nexParseTTMLTime(p.attr("begin"))
        var endAttr = nexParseTTMLTime(p.attr("end"))
        if endAttr == nil, let dur = nexParseTTMLTime(p.attr("dur")), let b = beginAttr {
            endAttr = b + dur
        }
        let contentText = Self.normalize(content.text)
        let text = contentText.isEmpty ? nexTTMLJoinText(content.words.map { $0.text }) : contentText
        if text.isEmpty { return nil }

        var originalStart = beginAttr ?? 0
        var originalEnd = endAttr ?? 0
        var minChildStart = Double.greatestFiniteMagnitude
        var maxChildEnd = 0.0
        for w in content.words {
            if let s = w.start, s > 0 { minChildStart = min(minChildStart, s) }
            if let e = w.end { maxChildEnd = max(maxChildEnd, e) }
        }
        if let bg = content.background {
            if let b = bg.begin, b > 0 { minChildStart = min(minChildStart, b) }
            if let e = bg.end { maxChildEnd = max(maxChildEnd, e) }
            for w in bg.words {
                if let s = w.start, s > 0 { minChildStart = min(minChildStart, s) }
                if let e = w.end { maxChildEnd = max(maxChildEnd, e) }
            }
        }
        if originalStart == 0 || (minChildStart > 0 && minChildStart < originalStart && minChildStart.isFinite) {
            originalStart = minChildStart.isFinite ? minChildStart : 0
        }
        if originalEnd == 0 || maxChildEnd > originalEnd {
            originalEnd = maxChildEnd
        }
        return RawLine(
            begin: originalStart > 0 ? originalStart : nil,
            end: originalEnd > 0 ? originalEnd : nil,
            text: text,
            words: content.words,
            translation: content.translation,
            romanization: content.romanization,
            agentId: p.attr("agent"),
            key: key,
            background: content.background
        )
    }

    private func parseCommonContent(_ node: NexTTMLNode) -> CommonContent {
        var content = CommonContent()
        walk(node, into: &content)
        return content
    }

    private func walk(_ node: NexTTMLNode, into content: inout CommonContent) {
        for child in node.children {
            switch child {
            case .text(let raw):
                if raw.contains("\n") && raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                let normalized = Self.normalize(raw, trim: false)
                content.text += normalized
                if !normalized.isEmpty && normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !content.words.isEmpty {
                        content.words[content.words.count - 1].endsWithSpace = true
                    }
                }
            case .node(let el):
                if el.name == "br" {
                    content.text += " "
                    continue
                }
                let role = (el.attr("role") ?? "").lowercased()
                let ruby = (el.attr("ruby") ?? "").lowercased()
                if ruby == "container" {
                    processRuby(el, into: &content)
                } else if role == "x-bg" || role == "bg" {
                    content.background = parseBackground(el)
                } else if role.contains("translation") {
                    let lang = el.attr("lang") ?? ""
                    let sub = parseCommonContent(el)
                    let mainText = Self.normalize(sub.text)
                    if !mainText.isEmpty {
                        content.translation.append(NexTTMLSubEntry(lang: lang, text: mainText))
                    }
                    if let bg = sub.background {
                        let bgText = Self.normalize(bg.text)
                        if !bgText.isEmpty {
                            content.bgTranslation.append(NexTTMLSubEntry(lang: lang, text: bgText))
                        }
                    }
                } else if role.contains("roman") {
                    let lang = el.attr("lang") ?? ""
                    let sub = parseCommonContent(el)
                    let mainText = Self.normalize(sub.text)
                    if !mainText.isEmpty {
                        content.romanization.append(NexTTMLSubEntry(lang: lang, text: mainText))
                    }
                    if let bg = sub.background {
                        let bgText = Self.normalize(bg.text)
                        if !bgText.isEmpty {
                            content.bgRomanization.append(NexTTMLSubEntry(lang: lang, text: bgText))
                        }
                    }
                } else {
                    processWord(el, into: &content)
                }
            }
        }
    }

    private func processWord(_ el: NexTTMLNode, into content: inout CommonContent) {
        let raw = el.textContent
        let normalized = Self.normalize(raw, trim: false)
        content.text += normalized
        let start = nexParseTTMLTime(el.attr("begin"))
        let end = nexParseTTMLTime(el.attr("end"))
        if start != nil || end != nil {
            let clean = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                let startsWithSpace = normalized.first?.isWhitespace == true
                let endsWithSpace = normalized.last?.isWhitespace == true
                if startsWithSpace, !content.words.isEmpty {
                    content.words[content.words.count - 1].endsWithSpace = true
                }
                content.words.append(Word(start: start, end: end, text: clean, endsWithSpace: endsWithSpace))
            }
        }
    }

    private func processRuby(_ el: NexTTMLNode, into content: inout CommonContent) {
        var baseText = ""
        var minStart: Double?
        var maxEnd: Double?
        for child in el.descendants("span") {
            let ruby = (child.attr("ruby") ?? "").lowercased()
            if ruby == "base" {
                baseText = Self.normalize(child.textContent, trim: false)
            } else if ruby == "text" {
                if let b = nexParseTTMLTime(child.attr("begin")) {
                    minStart = min(minStart ?? b, b)
                }
                if let e = nexParseTTMLTime(child.attr("end")) {
                    maxEnd = max(maxEnd ?? e, e)
                }
            }
        }
        guard !baseText.isEmpty else { return }
        content.text += baseText
        let clean = baseText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty {
            let startsWithSpace = baseText.first?.isWhitespace == true
            let endsWithSpace = baseText.last?.isWhitespace == true
            if startsWithSpace, !content.words.isEmpty {
                content.words[content.words.count - 1].endsWithSpace = true
            }
            content.words.append(Word(start: minStart, end: maxEnd, text: clean, endsWithSpace: endsWithSpace))
        }
    }

    private func parseBackground(_ el: NexTTMLNode) -> Background {
        let sub = parseCommonContent(el)
        let text = Self.stripWrappingParens(Self.normalize(sub.text))
        var words = sub.words
        if !words.isEmpty {
            words[0].text = Self.stripLeadingParens(words[0].text)
            words[words.count - 1].text = Self.stripTrailingParens(words[words.count - 1].text)
            words = words.filter { !$0.text.isEmpty }
        }
        var translations = sub.translation
        translations += sub.bgTranslation
        var romanizations = sub.romanization
        romanizations += sub.bgRomanization
        return Background(
            begin: nexParseTTMLTime(el.attr("begin")),
            end: nexParseTTMLTime(el.attr("end")),
            text: text,
            words: words,
            translation: translations,
            romanization: romanizations
        )
    }
}

private func nexTTMLPickSub(_ entries: [NexTTMLSubEntry], preferChinese: Bool, preferLatin: Bool = false) -> String? {
    let cleaned = entries
        .map { NexTTMLSubEntry(lang: $0.lang, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        .filter { !$0.text.isEmpty }
    guard !cleaned.isEmpty else { return nil }
    if preferChinese, let zh = cleaned.first(where: { $0.lang.lowercased().hasPrefix("zh") }) {
        return zh.text
    }
    if preferLatin, let latn = cleaned.first(where: { $0.lang.lowercased().contains("latn") }) {
        return latn.text
    }
    return cleaned.first?.text
}

private func nexTTMLBuildWords(
    _ rawWords: [NexTTMLParser.Word],
    anchorStart: Double,
    anchorEnd: Double?,
    nextStart: Double?,
    fallbackText: String?
) -> [NexLyricWord] {
    let words = rawWords.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    if words.isEmpty {
        guard let fallbackText, !fallbackText.isEmpty else { return [] }
        let end = max(anchorStart + 0.04, anchorEnd ?? anchorStart + 0.5)
        return [NexLyricWord(id: 0, start: anchorStart, end: end, text: fallbackText)]
    }
    let hasExplicitTimes = words.contains { $0.start != nil || $0.end != nil }
    if !hasExplicitTimes {
        guard let fallbackText, !fallbackText.isEmpty else { return [] }
        let end = max(anchorStart + 0.04, anchorEnd ?? anchorStart + 0.5)
        return [NexLyricWord(id: 0, start: anchorStart, end: end, text: fallbackText)]
    }
    var result: [NexLyricWord] = []
    var starts: [Double] = []
    for (w, entry) in words.enumerated() {
        if let s = entry.start { starts.append(s) }
        else if w > 0 { starts.append(starts[w - 1] + 0.1) }
        else { starts.append(anchorStart) }
    }
    for (w, entry) in words.enumerated() {
        let wStart = starts[w]
        let wText = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var wEnd: Double? = entry.end
        if wEnd == nil, w + 1 < words.count { wEnd = starts[w + 1] }
        if wEnd == nil || (wEnd ?? 0) <= wStart + 0.01 {
            let avg = words.count > 1 ? (starts[words.count - 1] - starts[0]) / Double(max(1, words.count - 1)) : 0.8
            let cap = nextStart.map { $0 - wStart } ?? 2.4
            wEnd = wStart + max(0.25, min(max(0.5, avg), min(max(0.5, cap), 2.4)))
        }
        let trailingSpace = w + 1 < words.count && entry.endsWithSpace
        result.append(NexLyricWord(id: w, start: wStart, end: max(wStart + 0.04, wEnd ?? wStart + 0.5), text: wText + (trailingSpace ? " " : "")))
    }
    return result
}

/// Parses Apple Music / AMLL style TTML: `<p begin end>` lines with
/// `<span begin end>` word timings, inline/sidecar translations, inline/sidecar
/// romanizations, duet agents, ruby base text and `x-bg` background vocals.
private func nexTTMLLines(_ raw: String) -> [NexLyricLine]? {
    guard let data = raw.data(using: .utf8) else { return nil }
    let xmlParser = XMLParser(data: data)
    let treeParser = NexTTMLTreeParser()
    xmlParser.delegate = treeParser
    xmlParser.shouldProcessNamespaces = false
    guard xmlParser.parse(), let root = treeParser.root else { return nil }
    let parser = NexTTMLParser()
    parser.parse(root: root)

    struct ItemBg {
        var begin: Double?
        var end: Double?
        var text: String
        var words: [NexTTMLParser.Word]
        var translation: String?
        var romanization: String?
    }

    struct Item {
        var begin: Double
        var end: Double?
        var text: String
        var words: [NexTTMLParser.Word]
        var translation: String?
        var romanization: String?
        var isDuet: Bool
        var background: ItemBg?
    }
    var items: [Item] = []
    // AMLL's duet-side assignment: the first non-group agent starts on the
    // left unless it is declared as "other"; changing to another agent
    // alternates sides, while a "group" line stays left and does not affect
    // the alternation state.
    var lastPersonAgentId: String?
    var lastPersonIsDuet = false
    for line in parser.lines {
        let agentId = (line.agentId?.isEmpty == false) ? line.agentId! : "v1"
        let agentType = parser.agents[agentId] ?? ""
        var currentIsDuet = false
        if agentType == "group" {
            currentIsDuet = false
        } else if lastPersonAgentId == nil {
            currentIsDuet = agentType == "other"
            lastPersonAgentId = agentId
            lastPersonIsDuet = currentIsDuet
        } else if lastPersonAgentId == agentId {
            currentIsDuet = lastPersonIsDuet
        } else {
            currentIsDuet = !lastPersonIsDuet
            lastPersonAgentId = agentId
            lastPersonIsDuet = currentIsDuet
        }
        let begin = line.begin ?? line.words.compactMap({ $0.start }).min() ?? 0
        var text = line.text
        if text.isEmpty {
            text = nexTTMLJoinText(line.words.map { $0.text })
        }
        if text.isEmpty { continue }

        var translationEntries = line.translation
        var romanEntries = line.romanization
        if let key = line.key {
            translationEntries += parser.sidecarTrans[key] ?? []
            romanEntries += parser.sidecarRoman[key] ?? []
        }
        let translation = nexTTMLPickSub(translationEntries, preferChinese: true)
        let romanization = nexTTMLPickSub(romanEntries, preferChinese: false, preferLatin: true)

        var itemBg: ItemBg?
        if let bg = line.background {
            var bgTranslationEntries = bg.translation
            var bgRomanEntries = bg.romanization
            if let key = line.key {
                bgTranslationEntries += parser.sidecarBgTrans[key] ?? []
                bgRomanEntries += parser.sidecarBgRoman[key] ?? []
            }
            let bgTranslation = nexTTMLPickSub(bgTranslationEntries, preferChinese: true)
            let bgRomanization = nexTTMLPickSub(bgRomanEntries, preferChinese: false, preferLatin: true)
            let bgText = bg.text.isEmpty ? nexTTMLJoinText(bg.words.map { $0.text }) : bg.text
            if !bgText.isEmpty || !bg.words.isEmpty {
                itemBg = ItemBg(
                    begin: bg.begin,
                    end: bg.end,
                    text: bgText,
                    words: bg.words,
                    translation: bgTranslation,
                    romanization: bgRomanization
                )
            }
        }
        items.append(Item(
            begin: begin,
            end: line.end,
            text: text,
            words: line.words,
            translation: translation,
            romanization: romanization,
            isDuet: currentIsDuet,
            background: itemBg
        ))
    }
    if items.isEmpty { return nil }
    items.sort { $0.begin < $1.begin }

    var result: [NexLyricLine] = []
    for i in items.indices {
        let item = items[i]
        let start = item.begin
        let nextStart = i + 1 < items.count ? items[i + 1].begin : nil
        let lineEnd = item.end ?? nextStart ?? (start + 8.0)
        let words = nexTTMLBuildWords(
            item.words,
            anchorStart: start,
            anchorEnd: item.end,
            nextStart: nextStart,
            fallbackText: nil
        )
        var background: NexLyricBackground?
        if let bg = item.background {
            let bgStart = bg.begin ?? bg.words.compactMap({ $0.start }).min() ?? start
            let bgEnd = bg.end ?? bg.words.compactMap({ $0.end }).max() ?? item.end ?? lineEnd
            let bgWords = nexTTMLBuildWords(
                bg.words,
                anchorStart: bgStart,
                anchorEnd: bgEnd,
                nextStart: nextStart,
                fallbackText: bg.text
            )
            let bgText = bg.text.isEmpty ? bgWords.map { $0.text }.joined(separator: " ") : bg.text
            if !bgText.isEmpty || !bgWords.isEmpty {
                background = NexLyricBackground(
                    start: bgStart,
                    end: bgEnd,
                    text: bgText,
                    words: bgWords,
                    translation: bg.translation,
                    romanization: bg.romanization
                )
            }
        }
        let display = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !display.isEmpty else { continue }
        result.append(NexLyricLine(
            id: result.count,
            start: start,
            end: lineEnd,
            text: display,
            words: words,
            translation: item.translation,
            isDuet: item.isDuet,
            romanization: item.romanization,
            background: background
        ))
    }
    return result.isEmpty ? nil : result
}

/// Parses LRC (standard, word-timed `<mm:ss.xx>` enhanced LRC, same-timestamp
/// translation lines, and plain text fallback). Plain lines have no word
/// timings, so their `words` stay empty and the renderer highlights them
/// line by line instead of word by word.
func nexLyricLines(_ raw: String) -> [NexLyricLine] {
    let probe = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if probe.hasPrefix("<"), probe.contains("<tt") || probe.contains("<body") || probe.contains("<p ") || probe.contains("<p>") {
        if let ttml = nexTTMLLines(raw), !ttml.isEmpty {
            return ttml
        }
    }
    let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    var entries: [NexRawEntry] = []
    var plain: [String] = []
    var hasTimed = false

    for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
        var line = String(rawLine).trimmingCharacters(in: .whitespaces)
        if line.isEmpty { continue }
        var times: [Double] = []
        var metadata = false
        while line.hasPrefix("[") {
            guard let close = line.firstIndex(of: "]") else { break }
            let tag = line[line.index(after: line.startIndex)..<close]
            if let t = nexParseTimestamp(tag) {
                times.append(t)
                line = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            } else {
                metadata = true
                break
            }
        }
        if metadata { continue }
        if times.isEmpty {
            let text = line.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { plain.append(text) }
            continue
        }
        let parsed = nexParseInlineSegments(line)
        let text = parsed.hasTags ? "" : line.trimmingCharacters(in: .whitespaces)
        if !parsed.hasTags && text.isEmpty { continue }
        hasTimed = true
        for t in times {
            entries.append(NexRawEntry(start: t, text: text, segs: parsed.hasTags ? parsed.segs : nil))
        }
    }

    if !hasTimed {
        return plain.enumerated().map { offset, text in
            NexLyricLine(id: offset, start: nil, end: nil, text: text, words: [], translation: nil)
        }
    }

    let sorted = entries.enumerated().sorted { a, b in
        if abs(a.element.start - b.element.start) > 0.0001 { return a.element.start < b.element.start }
        return a.offset < b.offset
    }.map { $0.element }

    var groups: [NexRawGroup] = []
    for entry in sorted {
        if let last = groups.last, abs(last.start - entry.start) < 0.04 {
            let translation = entry.text.trimmingCharacters(in: .whitespaces)
            if !translation.isEmpty {
                if groups[groups.count - 1].translation == nil {
                    groups[groups.count - 1].translation = translation
                } else if groups[groups.count - 1].translation != translation {
                    groups[groups.count - 1].translation? += "\n" + translation
                }
            }
        } else {
            groups.append(NexRawGroup(start: entry.start, main: entry, translation: nil))
        }
    }

    var result: [NexLyricLine] = []
    for i in groups.indices {
        let group = groups[i]
        let start = group.start
        let nextStart = i + 1 < groups.count ? groups[i + 1].start : nil
        let lineEnd = nextStart ?? (start + 8.0)
        var words: [NexLyricWord] = []

        if let segs = group.main.segs {
            var pieces: [(start: Double, text: String)] = []
            for seg in segs {
                let clean = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.isEmpty { continue }
                let tag = seg.time ?? pieces.last?.start ?? start
                let wStart = max(tag, pieces.last?.start ?? tag)
                pieces.append((wStart, clean))
            }
            if !pieces.isEmpty {
                for j in pieces.indices {
                    let wStart = pieces[j].start
                    let wEnd: Double
                    if j + 1 < pieces.count {
                        wEnd = max(wStart + 0.05, pieces[j + 1].start)
                    } else {
                        let average = pieces.count > 1 ? (wStart - pieces[0].start) / Double(pieces.count - 1) : 0.8
                        let gap = nextStart.map { $0 - wStart } ?? 2.5
                        wEnd = wStart + max(0.35, min(max(0.55, average), min(max(0.5, gap), 2.4)))
                    }
                    let nextText = j + 1 < pieces.count ? pieces[j + 1].text : nil
                    words.append(NexLyricWord(id: j, start: wStart, end: wEnd, text: nexWordDisplay(pieces[j].text, next: nextText)))
                }
            }
        } else {
            // Plain LRC has no word timings: leave `words` empty so the
            // renderer highlights the whole line at once.
        }

        let text = group.main.text.trimmingCharacters(in: .whitespaces)
        let displayText = text.isEmpty ? words.map { $0.text }.joined().trimmingCharacters(in: .whitespaces) : text
        if displayText.isEmpty { continue }
        result.append(NexLyricLine(
            id: result.count,
            start: start,
            end: lineEnd,
            text: displayText,
            words: words,
            translation: group.translation
        ))
    }
    return result
}

func nexCurrentLyricIndex(_ lines: [NexLyricLine], position: Double) -> Int {
    var result = -1
    for (index, line) in lines.enumerated() {
        guard let start = line.start else { return -1 }
        if start <= position + 0.08 {
            result = index
        } else {
            break
        }
    }
    return result
}

/// The full-window background: an animated Metal shader over the cover art.
struct NexNowPlayingBackdrop: View {
    let track: NexTrack?
    let accentHex: String
    let dark: Bool
    let playing: Bool
    let position: Double
    let dragging: Bool

    var body: some View {
        NexMetalBackdropView(trackPath: track?.id ?? "", cover: track?.cover, accentHex: accentHex, dark: dark, playing: playing, position: position, dragging: dragging)
            .ignoresSafeArea()
    }
}

private struct NexSliderSizeKey: PreferenceKey {
    static let defaultValue = CGSize.zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

private extension CGFloat {
    func nexClamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

enum NexSliderLabelLocation {
    case bottom
    case side
}

/// Apple Music's "elastic" slider (ported from Sim-Radio's ElasticSlider): a
/// capsule track without a knob. While dragged it grows taller and brighter,
/// and stretches past its ends when the drag goes beyond the range.
struct NexElasticSlider<LeadingLabel: View, TrailingLabel: View>: View {
    @Binding private var value: Double
    private let range: ClosedRange<Double>
    private let labelLocation: NexSliderLabelLocation
    private let activeHeight: CGFloat
    private let hoverHeight: CGFloat
    private let inactiveHeight: CGFloat
    private let growth: CGFloat
    private let stretchNarrowing: CGFloat
    private let maxStretch: CGFloat
    private let leadingLabel: LeadingLabel
    private let trailingLabel: TrailingLabel
    private let onEditingChanged: (Bool) -> Void

    @State private var stretchingValue: CGFloat = 0
    @State private var viewSize: CGSize = .zero
    @State private var isActive = false
    @State private var hovering = false

    init(
        value: Binding<Double>,
        range: ClosedRange<Double>,
        labelLocation: NexSliderLabelLocation = .side,
        activeHeight: CGFloat = 14,
        hoverHeight: CGFloat = 14,
        inactiveHeight: CGFloat = 7,
        growth: CGFloat = 9,
        stretchNarrowing: CGFloat = 4,
        maxStretch: CGFloat = 0,
        onEditingChanged: @escaping (Bool) -> Void = { _ in },
        @ViewBuilder leadingLabel: () -> LeadingLabel,
        @ViewBuilder trailingLabel: () -> TrailingLabel
    ) {
        _value = value
        self.range = range
        self.labelLocation = labelLocation
        self.activeHeight = activeHeight
        self.hoverHeight = hoverHeight
        self.inactiveHeight = inactiveHeight
        self.growth = growth
        self.stretchNarrowing = stretchNarrowing
        self.maxStretch = maxStretch
        self.onEditingChanged = onEditingChanged
        self.leadingLabel = leadingLabel()
        self.trailingLabel = trailingLabel()
    }

    private var activeColor: Color { Color.white.opacity(0.95) }
    private var inactiveColor: Color { Color.white.opacity(0.62) }
    private var trackColor: Color { Color.white.opacity(0.24) }

    var body: some View {
        Group {
            if labelLocation == .bottom {
                bottomLabeledTrack
            } else {
                sideLabeledTrack
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.25), value: isExpanded)
    }

    /// The slider expands while hovered or dragged.
    private var isExpanded: Bool { isActive || hovering }

    /// Hover only grows the track partway; dragging reaches the full height.
    private var currentTrackHeight: CGFloat {
        if isActive {
            return activeHeight - abs(normalizedStretchingValue) * stretchNarrowing
        }
        return hovering ? hoverHeight : inactiveHeight
    }

    @ViewBuilder
    private func styled<Content: View>(_ content: Content) -> some View {
        content.foregroundStyle(isExpanded ? activeColor : inactiveColor)
    }

    private var bottomLabeledTrack: some View {
        VStack(spacing: 0) {
            track
            HStack(spacing: 0) {
                let padding = (isExpanded ? 0 : growth) + maxStretch
                styled(leadingLabel)
                    .padding(.leading, padding - leadingStretch)
                Spacer()
                styled(trailingLabel)
                    .padding(.trailing, padding - trailingStretch)
            }
        }
    }

    private var sideLabeledTrack: some View {
        // The icons sit flush with the row's content edges (aligned with the
        // other controls); the negative spacing cancels the track's internal
        // growth/maxStretch insets so the resting gap between an icon and the
        // capsule is 12pt, shrinking to 3pt while hovered/dragged.
        HStack(spacing: 12 - growth - maxStretch) {
            styled(leadingLabel)
                .offset(x: -leadingStretch)
            track
            styled(trailingLabel)
                .offset(x: trailingStretch)
        }
    }

    private var track: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                Capsule()
                    .fill(trackColor)
                let fillWidth = max(0, normalized(CGFloat(value))
                    * trackWidth(for: size.width, active: isExpanded)
                    - leadingStretch + trailingStretch)
                Capsule()
                    .fill(isExpanded ? activeColor : inactiveColor)
                    .mask(
                        Rectangle()
                            .frame(width: fillWidth)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    )
            }
            .preference(key: NexSliderSizeKey.self, value: size)
            .frame(height: currentTrackHeight)
            .padding(.horizontal, isExpanded ? 0 : growth)
            .padding(.leading, maxStretch - leadingStretch)
            .padding(.trailing, maxStretch - trailingStretch)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .onPreferenceChange(NexSliderSizeKey.self) { value in
                viewSize = value
            }
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isActive {
                            isActive = true
                            onEditingChanged(true)
                        }
                        // Map the pointer's absolute x onto the (expanded) track
                        // so a plain click jumps to that position.
                        let inset = maxStretch - leadingStretch
                        let width = max(1, trackWidth(for: size.width, active: true))
                        let progress = CGFloat(range.lowerBound)
                            + ((gesture.location.x - inset) / width) * rangeDistance
                        self.value = Double(progress.nexClamped(to: CGFloat(range.lowerBound)...CGFloat(range.upperBound)))
                        if progress < CGFloat(range.lowerBound) {
                            stretchingValue = normalized(progress - CGFloat(range.lowerBound))
                        } else if progress > CGFloat(range.upperBound) {
                            stretchingValue = normalized(progress - CGFloat(range.upperBound))
                        } else {
                            stretchingValue = 0
                        }
                    }
                    .onEnded { _ in
                        stretchingValue = 0
                        isActive = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: activeHeight)
    }

    private var rangeDistance: CGFloat {
        CGFloat(range.upperBound - range.lowerBound)
    }

    private var normalizedStretchingValue: CGFloat {
        guard maxStretch != 0 else { return 0 }
        let trackW = activeTrackWidth
        guard trackW != 0, viewSize.width > maxStretch * 2 else { return 0 }
        let maxValue = maxStretch / trackW / 0.2
        return stretchingValue.nexClamped(to: -maxValue...maxValue) / maxValue
    }

    private var leadingStretch: CGFloat {
        let value = normalizedStretchingValue
        let stretch = abs(value) * maxStretch
        return value < 0 ? stretch : -stretch * 0.5
    }

    private var trailingStretch: CGFloat {
        let value = normalizedStretchingValue
        let stretch = abs(value) * maxStretch
        return stretchingValue > 0 ? stretch : -stretch * 0.5
    }

    private func normalized(_ value: CGFloat) -> CGFloat {
        guard rangeDistance > 0 else { return 0 }
        return (value - CGFloat(range.lowerBound)) / rangeDistance
    }

    private var activeTrackWidth: CGFloat {
        trackWidth(for: viewSize.width, active: true)
    }

    private func trackWidth(for viewWidth: CGFloat, active: Bool) -> CGFloat {
        max(0, viewWidth - maxStretch * 2 - (active ? 0 : growth * 2))
    }
}

/// Scales a transport button down while pressed and flashes a circular tint
/// behind it, lingering briefly after release (as in Apple Music).
struct NexPlayerButtonStyle: ButtonStyle {
    let size: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        StyleBody(configuration: configuration, size: size)
    }

    struct StyleBody: View {
        let configuration: Configuration
        let size: CGFloat
        @State private var showCircle = false

        var body: some View {
            configuration.label
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(Color.white.opacity(showCircle ? 0.16 : 0))
                )
                .scaleEffect(configuration.isPressed ? 0.85 : 1)
                .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
                .onChange(of: configuration.isPressed) { _, pressed in
                    if pressed {
                        showCircle = true
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            withAnimation(.easeOut(duration: 0.2)) {
                                showCircle = false
                            }
                        }
                    }
                }
        }
    }
}

/// An invisible layout slot that reports its frame in the compact Now
/// Playing coordinate space, so the single shared artwork view can morph
/// between the avatar slot and the big cover slot.
private struct NexCoverSlot: View {
    let mode: Bool

    var body: some View {
        Color.clear
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: NexCoverSlotKey.self,
                        value: [mode: proxy.frame(in: .named("compactNowPlaying"))]
                    )
                }
            )
    }
}

private struct NexCoverSlotKey: PreferenceKey {
    static let defaultValue: [Bool: CGRect] = [:]

    static func reduce(value: inout [Bool: CGRect], nextValue: () -> [Bool: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct NexCompactControlsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct NexNowPlayingView: View {
    @ObservedObject var model: NexContentModel
    let track: NexTrack
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?
    @State private var backwardTrigger = 0
    @State private var forwardTrigger = 0
    @State private var minVolumeTrigger = false
    @State private var maxVolumeTrigger = false
    @State private var playPressed = false
    @State private var playCircle = false
    @State private var showTranslations = true
    @State private var showLyrics = true
    /// Compact layout: tapping the small artwork ("avatar") switches to the
    /// big cover view; tapping the cover switches back to the lyrics.
    @State private var showCompactCover = false
    /// Measured artwork slot frames for each compact mode (false: avatar
    /// slot, true: big cover slot), used to animate the shared artwork.
    @State private var coverSlots: [Bool: CGRect] = [:]
    /// Compact layout: the bottom controls slide out downward while the
    /// lyrics are scrolled down, and slide back up when scrolling up.
    @State private var compactControlsHidden = false
    @State private var compactControlsHeight: CGFloat = 240

    private var seekBinding: Binding<Double> {
        Binding(
            get: { model.displayPosition },
            set: { value in
                model.seekDraft = value
                if !model.draggingSeek {
                    model.beginSeek(value)
                    model.seek(value)
                }
            }
        )
    }

    private var volumeBinding: Binding<Double> {
        Binding(
            get: { model.volume },
            set: { value in
                model.volumeDraft = value
                model.store.setVolume(value)
            }
        )
    }

    private var remainingText: String {
        guard model.duration > 0 else { return "--:--" }
        return "-" + nexFormatTime(max(0, model.duration - model.displayPosition))
    }

    private var repeatHelp: String {
        if model.repeatMode == "one" { return "Repeat One" }
        if model.repeatMode == "all" { return "Repeat All" }
        return "Repeat Off"
    }

    var body: some View {
        GeometryReader { geo in
            // Layout follows LyricsBlossom: a left column ~55% of the
            // window height starting at ~4% from the edge. The cover fills
            // the column; it only shrinks when the window height is too
            // short for the controls below it, and the column itself is
            // capped so the lyrics pane is never narrower than the cover.
            // When the pane would get too narrow for that, the view
            // switches to the single-column compact layout.
            let hPad = min(80, max(24, geo.size.width * 0.04))
            let lyricTarget = geo.size.width * 0.488
            let lyricsInset = 42 * max(1, (geo.size.width - lyricTarget) / 600)
            // The column width cap reserves the lyrics view's own side
            // insets so the lyric text area (pane minus insets) stays at
            // least as wide as the cover, not just the raw pane.
            let columnWidth = max(200, min(geo.size.height * 0.548, geo.size.width * 0.5, (geo.size.width - hPad - lyricsInset * 2) / 2))
            let columnRight = hPad + columnWidth
            let coverSize = max(100, min(columnWidth, geo.size.height - 351))
            let lyricStart = max(columnRight, lyricTarget - lyricsInset)
            let compact = geo.size.width < columnRight + 400
            ZStack(alignment: .topLeading) {
                if compact {
                    compactBody
                } else {
                    // The left panel keeps one identity and slides between its
                    // left-column position and the centred one when the lyrics
                    // are hidden, so the change animates instead of flashing.
                    let leftX: CGFloat = showLyrics ? hPad : (geo.size.width - columnWidth) / 2
                    ZStack(alignment: .topLeading) {
                        if showLyrics {
                            lyricsView()
                                .frame(width: max(0, geo.size.width - lyricStart), height: geo.size.height)
                                .offset(x: lyricStart)
                                .transition(.opacity)
                        }
                        leftPanel(coverSize: coverSize)
                            .frame(width: columnWidth, height: geo.size.height)
                            .offset(x: leftX)
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                    .animation(.smooth(duration: 0.32), value: showLyrics)
                }
                topBar(compact: compact)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .onChange(of: compact) { _, isCompact in
                // Entering the compact layout mirrors the wide layout's
                // lyrics state: lyrics closed means the cover view.
                if isCompact {
                    showCompactCover = !showLyrics
                }
            }
        }
    }

    private func lyricsView(fixedHeight: CGFloat? = nil, topInsetFraction: CGFloat = 0) -> some View {
        NexMetalLyricsView(
            model: model,
            showTranslations: showTranslations,
            onUserScroll: { deltaY in
                // Positive deltaY moves the lyrics down (towards earlier
                // lines): tuck the compact controls away downward; scrolling
                // up brings them back.
                if deltaY > 0, !compactControlsHidden {
                    withAnimation(.smooth(duration: 0.25)) { compactControlsHidden = true }
                } else if deltaY < 0, compactControlsHidden {
                    withAnimation(.smooth(duration: 0.25)) { compactControlsHidden = false }
                }
            },
            fixedHeight: fixedHeight,
            topInsetFraction: topInsetFraction,
            onSeek: { seconds in
                // Let the player's reported progress drive the lyrics
                // after the seek (no optimistic local position jump).
                model.seek(seconds)
                // Like LyricsBlossom, tapping a lyric line starts
                // playback from that line even when paused.
                if !model.playing {
                    model.store.togglePlay()
                }
            }
        )
    }

    private var compactBody: some View {
        GeometryReader { geo in
            let side: CGFloat = 20
            let coverSize = max(120, min(geo.size.width - side * 2, geo.size.height - 340))
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    // Mode-specific upper area: lyrics view or big cover.
                    // Both stay mounted and cross-fade; the titles get their
                    // own rise/fade motion driven by the mode flag.
                    ZStack(alignment: .topLeading) {
                        compactLyricsTop(side: side, fullHeight: geo.size.height)
                            .opacity(showCompactCover ? 0 : 1)
                            .allowsHitTesting(!showCompactCover)
                        compactCoverTop(coverSize: coverSize, side: side)
                            .opacity(showCompactCover ? 1 : 0)
                            .allowsHitTesting(showCompactCover)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Shared bottom controls, identical in both modes and
                    // keeping the cover view's spacing/height.
                    VStack(spacing: 0) {
                        progressSection
                            .padding(.horizontal, side)
                            .padding(.bottom, 12)
                        transportRow
                            .padding(.horizontal, side)
                            .padding(.bottom, 14)
                        volumeRow
                            .padding(.horizontal, side)
                        // Compact layout: the lyrics/translation toggles sit
                        // at the bottom-left corner, below the volume slider.
                        HStack(spacing: 0) {
                            lyricsTogglesPill(compact: true)
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, side)
                        // Same gap as between the transport row and the volume.
                        .padding(.top, 14)
                        .padding(.bottom, side)
                    }
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: NexCompactControlsHeightKey.self, value: proxy.size.height)
                        }
                    )
                    // Collapsing the controls' height hands their space to
                    // the lyrics above; the content stays top-aligned so it
                    // slides out downward as the frame shrinks.
                    .frame(height: compactControlsHidden ? 0 : compactControlsHeight, alignment: .top)
                    .allowsHitTesting(!compactControlsHidden)
                    .animation(.smooth(duration: 0.25), value: compactControlsHidden)
                }
                // One persistent artwork view morphs between the small
                // avatar slot (lyrics view) and the big cover slot (cover
                // view), a shared-element transition rather than a cross-fade.
                let fallback = showCompactCover
                    ? CGRect(x: (geo.size.width - coverSize) / 2, y: 66, width: coverSize, height: coverSize)
                    : CGRect(x: 20, y: 52, width: 64, height: 64)
                let rect = coverSlots[showCompactCover] ?? coverSlots[!showCompactCover] ?? fallback
                Button(action: {
                    withAnimation(.smooth(duration: 0.3)) {
                        showCompactCover.toggle()
                        showLyrics = !showCompactCover
                        compactControlsHidden = false
                    }
                }) {
                    NexNowPlayingCover(
                        track: track,
                        accentHex: model.accentHex,
                        accentForegroundHex: model.accentForegroundHex,
                        playing: model.playing,
                        position: model.displayPosition,
                        size: rect.width,
                        corner: showCompactCover ? 14 : 10,
                        dragging: model.draggingSeek
                    )
                    .shadow(color: .black.opacity(showCompactCover ? 0.38 : 0), radius: 24, x: 0, y: 14)
                    .contentShape(RoundedRectangle(cornerRadius: showCompactCover ? 14 : 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(showCompactCover ? "Show Lyrics" : "Show Cover")
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
                .animation(.smooth(duration: 0.3), value: rect)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .coordinateSpace(name: "compactNowPlaying")
            .onPreferenceChange(NexCoverSlotKey.self) { slots in
                coverSlots = slots
            }
            .onPreferenceChange(NexCompactControlsHeightKey.self) { height in
                if height > 1 { compactControlsHeight = height }
            }
            .animation(.smooth(duration: 0.28), value: showCompactCover)
        }
    }

    private func compactLyricsTop(side: CGFloat, fullHeight: CGFloat) -> some View {
        // Header row: 52 top + 64 cover + 12 gap.
        let headerHeight: CGFloat = 128
        return VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                NexCoverSlot(mode: false)
                    .frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(track.artist.isEmpty ? "Unknown Artist" : track.artist)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                }
                // Fades in from slightly below as the cover title leaves.
                .opacity(showCompactCover ? 0 : 1)
                .offset(y: showCompactCover ? 12 : 0)
                Spacer(minLength: 8)
                trackMenuButton
            }
            .padding(.horizontal, side)
            .padding(.top, 52)
            .padding(.bottom, 12)

            if showLyrics {
                // The Metal view starts below the header (so nothing bleeds
                // behind it) and keeps the height of the fully expanded
                // lyrics area while the layout clips it; the focal point is
                // shifted so the active line stays at 40% of the window.
                let lyricsHeight = max(1, fullHeight - headerHeight)
                lyricsView(
                    fixedHeight: lyricsHeight,
                    topInsetFraction: headerHeight / max(1, fullHeight)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    private func compactCoverTop(coverSize: CGFloat, side: CGFloat) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8)
            NexCoverSlot(mode: true)
                .frame(width: coverSize, height: coverSize)
            Spacer(minLength: 16)
            titleRow
                .padding(.horizontal, side)
                .padding(.bottom, 14)
                // Fades out upward when switching back to the lyrics view.
                .opacity(showCompactCover ? 1 : 0)
                .offset(y: showCompactCover ? 0 : -12)
        }
        .padding(.top, 52)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func topBar(compact: Bool) -> some View {
        HStack(spacing: 0) {
            Button(action: { model.store.toggleExpanded() }) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Now Playing")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close Now Playing")
            Spacer(minLength: 0)
            if !compact {
                lyricsTogglesPill(compact: false)
            }
        }
        .padding(.leading, 80)
        .padding(.trailing, 14)
        .padding(.top, 10)
        .frame(height: 48)
        .background(NexWindowDragArea())
    }

    private func lyricsTogglesPill(compact: Bool) -> some View {
        HStack(spacing: 2) {
            topBarToggle(icon: "translate", isOn: showTranslations, help: "Show Translations") {
                showTranslations.toggle()
            }
            topBarToggle(
                icon: "quote.bubble",
                isOn: compact ? !showCompactCover : showLyrics,
                help: "Show Lyrics"
            ) {
                if compact {
                    // Compact layout: behaves exactly like tapping the cover,
                    // toggling between the cover view and the lyrics view.
                    withAnimation(.smooth(duration: 0.3)) {
                        showCompactCover.toggle()
                        showLyrics = !showCompactCover
                        compactControlsHidden = false
                    }
                } else {
                    showLyrics.toggle()
                }
            }
        }
        .modifier(NexToolbarPill())
    }

    private func topBarToggle(icon: String, isOn: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isOn ? Color.white : Color.white.opacity(0.45))
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.white.opacity(isOn ? 0.18 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: isOn)
        .help(help)
    }

    private func leftPanel(coverSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 8)
            NexNowPlayingCover(
                track: track,
                accentHex: model.accentHex,
                accentForegroundHex: model.accentForegroundHex,
                playing: model.playing,
                position: model.displayPosition,
                size: coverSize,
                corner: 14,
                dragging: model.draggingSeek
            )
            .shadow(color: .black.opacity(0.38), radius: 24, x: 0, y: 14)
            .frame(maxWidth: .infinity)
            .padding(.bottom, 48)
            titleRow
                .padding(.bottom, 16)
            progressSection
                .padding(.bottom, 14)
            transportRow
                .padding(.bottom, 16)
            volumeRow
            Spacer(minLength: 16)
        }
        .padding(.top, 56)
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(track.artist.isEmpty ? "Unknown Artist" : track.artist)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            trackMenuButton
        }
    }

    private var trackMenuButton: some View {
        Button(action: {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: track.id)])
        }) {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.72))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show in Finder")
    }

    private var progressSection: some View {
        NexElasticSlider(
            value: seekBinding,
            range: 0...max(1, model.duration),
            labelLocation: .bottom,
            // Small horizontal growth keeps the track just inside the
            // column's edges when collapsed and expands flush on hover.
            growth: 2,
            maxStretch: 0,
            onEditingChanged: { editing in
                if editing {
                    if !model.draggingSeek {
                        model.seekDraft = model.displayPosition
                        model.draggingSeek = true
                    }
                } else if model.draggingSeek {
                    let target = model.seekDraft
                    model.draggingSeek = false
                    model.beginSeek(target)
                    model.seek(target)
                }
            },
            leadingLabel: {
                Text(nexFormatTime(model.displayPosition))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .padding(.top, 6)
            },
            trailingLabel: {
                Text(remainingText)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .padding(.top, 6)
            }
        )
        .frame(height: 44, alignment: .top)
        .opacity(model.duration > 0 ? 1 : 0.5)
        .allowsHitTesting(model.duration > 0)
    }

    private var transportRow: some View {
        HStack(spacing: 0) {
            shuffleButton
            Spacer(minLength: 12)
            HStack(spacing: 30) {
                Button(action: {
                    backwardTrigger += 1
                    model.store.previousTrack()
                }) {
                    NexForwardLabel(size: 34, trigger: backwardTrigger)
                        .scaleEffect(x: -1)
                        .foregroundStyle(.white)
                }
                .buttonStyle(NexPlayerButtonStyle(size: 48))
                .help("Previous Track")

                playButton

                Button(action: {
                    forwardTrigger += 1
                    model.store.nextTrack()
                }) {
                    NexForwardLabel(size: 34, trigger: forwardTrigger)
                        .foregroundStyle(.white)
                }
                .buttonStyle(NexPlayerButtonStyle(size: 48))
                .help("Next Track")
            }
            Spacer(minLength: 12)
            repeatButton
        }
        .padding(.horizontal, 2)
    }

    private var playButton: some View {
        // Driven by explicit transactions rather than `.animation(value:)` so
        // the press-down scale and the release morph are independent: the
        // symbol swap starts together with the scale-back instead of queueing
        // behind it.
        Image(systemName: model.playing ? "pause.fill" : "play.fill")
            .font(.system(size: 34))
            .foregroundStyle(.white)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 54, height: 54)
            .background(
                Circle()
                    .fill(Color.white.opacity(playCircle ? 0.16 : 0))
            )
            .scaleEffect(playPressed ? 0.85 : 1)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !playPressed else { return }
                        withAnimation(.easeOut(duration: 0.15)) { playPressed = true }
                        withAnimation(.easeOut(duration: 0.1)) { playCircle = true }
                    }
                    .onEnded { _ in
                        guard playPressed else { return }
                        withAnimation(.easeOut(duration: 0.15)) { playPressed = false }
                        withAnimation(.easeInOut(duration: 0.08)) { model.store.togglePlay() }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            withAnimation(.easeOut(duration: 0.2)) { playCircle = false }
                        }
                    }
            )
            .help(model.playing ? "Pause" : "Play")
    }

    private var shuffleButton: some View {
        Button(action: { model.store.cycleShuffle() }) {
            Image(systemName: "shuffle")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(model.shuffle ? Color.white : Color.white.opacity(0.5))
                .symbolEffect(.bounce, value: model.shuffle)
        }
        .buttonStyle(NexPlayerButtonStyle(size: 36))
        .animation(.easeInOut(duration: 0.2), value: model.shuffle)
        .help(model.shuffle ? "Shuffle On" : "Shuffle Off")
    }

    private var repeatButton: some View {
        Button(action: { model.store.cycleRepeat() }) {
            Image(systemName: model.repeatMode == "one" ? "repeat.1" : "repeat")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(model.repeatMode != "off" ? Color.white : Color.white.opacity(0.5))
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: model.repeatMode)
        }
        .buttonStyle(NexPlayerButtonStyle(size: 36))
        .animation(.easeInOut(duration: 0.2), value: model.repeatMode)
        .help(repeatHelp)
    }

    private var volumeRow: some View {
        NexElasticSlider(
            value: volumeBinding,
            range: 0...1,
            labelLocation: .side,
            activeHeight: 12,
            hoverHeight: 12,
            maxStretch: 10,
            leadingLabel: {
                Image(systemName: "speaker.fill")
                    .symbolEffect(.bounce, value: minVolumeTrigger)
            },
            trailingLabel: {
                Image(systemName: "speaker.wave.3.fill")
                    .symbolEffect(.bounce, value: maxVolumeTrigger)
            }
        )
        .font(.system(size: 14))
        .frame(height: 40)
        .onChange(of: model.volume) { _, volume in
            if volume <= 0 { minVolumeTrigger.toggle() }
            if volume >= 1 { maxVolumeTrigger.toggle() }
        }
    }
}

// MARK: - Content root

struct NexContentView: View {
    @ObservedObject var model: NexContentModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        ZStack {
            ZStack(alignment: .bottom) {
                NexSectionContent(model: model, ctx: ctx, emit: emit)
                NexPlayerBar(model: model, track: model.currentTrack, ctx: ctx, emit: emit)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            // The progressive blur under the title bar: strongest at the top
            // and fading to clear at the bar's bottom edge.
            if model.windowBackground {
                NexVariableBlurBackdrop()
                    .frame(height: 52)
                    .allowsHitTesting(false)
            }
        }
        .background(NexWindowBackground(enabled: model.windowBackground, dark: model.dark))
        .ignoresSafeArea()
        .environment(\.colorScheme, model.dark ? .dark : .light)
        .preferredColorScheme(model.dark ? .dark : .light)
    }
}

/// The full-window Now Playing view (macOS): blurred cover backdrop, the
/// player controls on the left and the synced lyrics on the right.
struct NexNowPlayingRootView: View {
    @ObservedObject var model: NexContentModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        ZStack {
            if let track = model.currentTrack {
                NexNowPlayingBackdrop(track: track, accentHex: model.accentHex, dark: model.dark, playing: model.playing, position: model.displayPosition, dragging: model.draggingSeek)
                NexNowPlayingView(model: model, track: track, ctx: ctx, emit: emit)
            } else {
                NexWindowBackground(enabled: model.windowBackground, dark: model.dark).ignoresSafeArea()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .environment(\.colorScheme, model.dark ? .dark : .light)
        .preferredColorScheme(model.dark ? .dark : .light)
    }
}

// MARK: - C entry points

@_cdecl("nex_music_content_new")
public func nex_music_content_new(_ ctx: UnsafeMutableRawPointer?, _ emit: @escaping NexEmitCallback) -> UnsafeMutableRawPointer? {
    let model = NexContentModel(ctx: ctx, emit: emit)
    let view = NSHostingView(rootView: NexContentView(model: model, ctx: ctx, emit: emit))
    view.sizingOptions = []
    view.safeAreaRegions = []
    return Unmanaged.passRetained(view).toOpaque()
}

@_cdecl("nex_music_content_update")
public func nex_music_content_update(_ pointer: UnsafeMutableRawPointer?, _ json: UnsafePointer<CChar>?) {
    guard let pointer, let json else { return }
    let text = String(cString: json)
    let view = Unmanaged<NSHostingView<NexContentView>>.fromOpaque(pointer).takeUnretainedValue()
    view.rootView.model.update(json: text)
}

@_cdecl("nex_music_nowplaying_new")
public func nex_music_nowplaying_new(_ ctx: UnsafeMutableRawPointer?, _ emit: @escaping NexEmitCallback) -> UnsafeMutableRawPointer? {
    let model = NexContentModel()
    let view = NSHostingView(rootView: NexNowPlayingRootView(model: model, ctx: ctx, emit: emit))
    view.sizingOptions = []
    view.safeAreaRegions = []
    return Unmanaged.passRetained(view).toOpaque()
}

@_cdecl("nex_music_nowplaying_update")
public func nex_music_nowplaying_update(_ pointer: UnsafeMutableRawPointer?, _ json: UnsafePointer<CChar>?) {
    guard let pointer, let json else { return }
    let text = String(cString: json)
    let view = Unmanaged<NSHostingView<NexNowPlayingRootView>>.fromOpaque(pointer).takeUnretainedValue()
    view.rootView.model.update(json: text)
}
