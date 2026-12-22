// SwiftUI views embedded in Nex through NSH's native component bridge
// (NSHostingView inside an AppKit NSView):
//
// - NexTitleBarView: the music view's unified toolbar (title and subtitle,
//   native toolbar pill buttons with SF Symbols, window drag area).
// - NexSidebarView: the menu sidebar (Discover, Songs, Albums, Artists)
//   with the sidebar toggle in its top row beside the traffic lights.
// - NexContentView (NexMusicContent.swift): the sections, the floating
//   liquid-glass player bar and the expanded Now Playing view.
//
// The library, playback and lyrics live in the shared Swift store
// (NexMusicStore.swift). The title bar and sidebar receive only a few shell
// props (appearance, sidebar state) from JS and report window actions
// (toggleSidebar, terminal, settings) back through the C callback.

import AppKit
import Combine
import SwiftUI

// MARK: - C bridge

public typealias NexEmitCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void

func nexEmit(_ ctx: UnsafeMutableRawPointer?, _ callback: NexEmitCallback?, _ name: String, _ data: Any? = nil) {
    guard let callback else { return }
    let payload: Any = data ?? NSNull()
    let bytes: Data
    if let encoded = try? JSONSerialization.data(withJSONObject: payload, options: [.fragmentsAllowed]) {
        bytes = encoded
    } else {
        bytes = Data("null".utf8)
    }
    let json = String(data: bytes, encoding: .utf8) ?? "null"
    name.withCString { event in
        json.withCString { body in
            callback(ctx, event, body)
        }
    }
}

func nexParseObject(_ json: String) -> [String: Any]? {
    guard let data = json.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

func nexDouble(_ value: Any?) -> Double? {
    if let n = value as? NSNumber { return n.doubleValue }
    if let d = value as? Double { return d }
    if let i = value as? Int { return Double(i) }
    return nil
}

func nexFormatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "--:--" }
    let total = Int(seconds.rounded(.down))
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: - Colors and shared AppKit pieces

extension Color {
    init(hex: String, fallback: Color = .accentColor) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        if text.count == 3 {
            text = text.map { "\($0)\($0)" }.joined()
        }
        guard (text.count == 6 || text.count == 8), let raw = UInt64(text, radix: 16) else {
            self = fallback
            return
        }
        let r: Double
        let g: Double
        let b: Double
        let a: Double
        if text.count == 8 {
            r = Double((raw >> 24) & 0xff) / 255
            g = Double((raw >> 16) & 0xff) / 255
            b = Double((raw >> 8) & 0xff) / 255
            a = Double(raw & 0xff) / 255
        } else {
            r = Double((raw >> 16) & 0xff) / 255
            g = Double((raw >> 8) & 0xff) / 255
            b = Double(raw & 0xff) / 255
            a = 1
        }
        self = Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

/// The native sidebar material behind the list.
struct NexVisualEffect: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let dark: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NexEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }
}

/// The native window background material behind the title bar and content
/// (the window's own backdrop, showing what is behind the window blurred).
private final class NexEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct NexWindowBackground: View {
    let enabled: Bool
    let dark: Bool

    var body: some View {
        if enabled {
            NexVisualEffect(material: .underWindowBackground, dark: dark)
                .ignoresSafeArea()
        } else {
            Color.clear
        }
    }
}

/// A background AppKit view that drags the window on an empty toolbar area
/// (the same gesture as a native title bar), leaving buttons in front to
/// take their own presses.
struct NexWindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = DraggingView()
        view.autoresizingMask = [.width, .height]
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    final class DraggingView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }
    }
}

// MARK: - Native toolbar button and pill

final class NexHoverState: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    var hovering = false {
        didSet {
            if oldValue != hovering { objectWillChange.send() }
        }
    }
}

struct NexToolbarButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @ObservedObject private var hover = NexHoverState()

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 30, height: 28)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(hover.hovering ? 0.10 : 0))
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .onHover { hover.hovering = $0 }
    }
}

struct NexToolbarPill: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .padding(.horizontal, 3)
                .padding(.vertical, 2)
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .padding(.horizontal, 3)
                .padding(.vertical, 2)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        }
    }
}

/// The floating liquid-glass (or frosted) capsule of the player bar.
struct NexFloatingGlass: ViewModifier {
    let corner: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: shape)
                .shadow(color: Color.black.opacity(0.22), radius: 14, x: 0, y: 6)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
                .shadow(color: Color.black.opacity(0.22), radius: 14, x: 0, y: 6)
        }
    }
}

/// The floating liquid-glass (or solid, on older systems) panel of overlays
/// such as the music search panel.
struct NexPanelGlass: ViewModifier {
    let corner: CGFloat
    let cardHex: String
    let separatorHex: String

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .shadow(color: Color.black.opacity(0.28), radius: 22, x: 0, y: 10)
        } else {
            content
                .background(Color(hex: cardHex), in: shape)
                .overlay(shape.strokeBorder(Color(hex: separatorHex).opacity(0.8), lineWidth: 0.5))
                .shadow(color: Color.black.opacity(0.28), radius: 22, x: 0, y: 10)
        }
    }
}

/// The separate floating liquid-glass capsule of the search field.
struct NexSearchFieldGlass: ViewModifier {
    let dark: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(dark ? 0.18 : 0.45), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.24), radius: 16, x: 0, y: 8)
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.24), radius: 16, x: 0, y: 8)
        }
    }
}



// MARK: - Tracks

struct NexTrack: Identifiable, Equatable {
    /// The file's absolute path.
    let id: String
    let title: String
    let artist: String
    let album: String
    /// Milliseconds since the Unix epoch.
    let addedAt: Double
    let cover: String?

    var subtitle: String {
        if !artist.isEmpty && !album.isEmpty { return "\(artist) — \(album)" }
        if !artist.isEmpty { return artist }
        if !album.isEmpty { return album }
        return "Local file"
    }

    var initial: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "M" }
        return String(first).uppercased()
    }
}

// MARK: - Title bar

final class NexTitleBarModel: ObservableObject {
    let store = NexMusicStore.shared
    @Published var sidebarOpen: Bool = true
    @Published var dark: Bool = true
    @Published var windowBackground: Bool = true

    private var cancellables = Set<AnyCancellable>()

    init() {
        store.$tracks
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        store.$section
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        store.$selectedAlbum
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        store.$selectedArtist
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    var title: String {
        switch store.section {
        case "songs":
            return "Songs"
        case "albums":
            if let id = store.selectedAlbum,
               let album = nexBuildAlbums(store.tracks).first(where: { $0.id == id }) {
                return album.title
            }
            return "Albums"
        case "artists":
            if let id = store.selectedArtist,
               let artist = nexBuildArtists(store.tracks).first(where: { $0.id == id }) {
                return artist.name
            }
            return "Artists"
        default:
            return "Discover"
        }
    }

    var subtitle: String {
        let tracks = store.tracks
        switch store.section {
        case "songs":
            let count = tracks.count
            return "\(count) \(count == 1 ? "song" : "songs")"
        case "albums":
            if let id = store.selectedAlbum,
               let album = nexBuildAlbums(tracks).first(where: { $0.id == id }) {
                let count = album.tracks.count
                return "\(album.artist) · \(count) \(count == 1 ? "song" : "songs")"
            }
            let albums = nexBuildAlbums(tracks)
            let count = albums.count
            return "\(count) \(count == 1 ? "album" : "albums")"
        case "artists":
            if let id = store.selectedArtist,
               let artist = nexBuildArtists(tracks).first(where: { $0.id == id }) {
                let count = artist.tracks.count
                return "\(count) \(count == 1 ? "song" : "songs")"
            }
            let artists = nexBuildArtists(tracks)
            let count = artists.count
            return "\(count) \(count == 1 ? "artist" : "artists")"
        default:
            if tracks.isEmpty { return "Local Library" }
            return "Music from your library"
        }
    }

    func update(json: String) {
        guard let object = nexParseObject(json) else { return }
        if let value = object["sidebarOpen"] as? Bool, value != sidebarOpen { sidebarOpen = value }
        if let value = object["dark"] as? Bool, value != dark { dark = value }
        if let value = object["windowBackground"] as? Bool, value != windowBackground { windowBackground = value }
    }
}

struct NexTitleBarView: View {
    @ObservedObject var model: NexTitleBarModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        HStack(spacing: 10) {
            if !model.sidebarOpen {
                NexToolbarButton(symbol: "sidebar.left", help: "Show Library") {
                    nexEmit(ctx, emit, "toggleSidebar")
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(model.title)
                    .font(.system(size: 17, weight: .bold))
                    .lineLimit(1)
                Text(model.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) {
                HStack(spacing: 0) {
                    NexToolbarButton(symbol: "plus", help: "Import Music Files") {
                        model.store.importMusicFiles()
                    }
                    NexToolbarButton(symbol: "folder", help: "Import Music Folder") {
                        model.store.importMusicFolder()
                    }
                }
                .modifier(NexToolbarPill())
                HStack(spacing: 0) {
                    NexToolbarButton(symbol: "terminal", help: "Terminal View") {
                        model.store.closeSearch()
                        nexEmit(ctx, emit, "terminal")
                    }
                    NexToolbarButton(symbol: "gearshape", help: "Settings") {
                        model.store.closeSearch()
                        nexEmit(ctx, emit, "settings")
                    }
                    NexToolbarButton(symbol: "magnifyingglass", help: "Search Music") {
                        model.store.toggleSearch()
                    }
                }
                .modifier(NexToolbarPill())
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NexWindowDragArea())
        .ignoresSafeArea()
        .environment(\.colorScheme, model.dark ? .dark : .light)
        .preferredColorScheme(model.dark ? .dark : .light)
    }
}

// MARK: - Sidebar menu

struct NexMenuItem: Identifiable {
    let id: String
    let title: String
    let symbol: String
}

private let nexMenuItems: [NexMenuItem] = [
    NexMenuItem(id: "discover", title: "Discover", symbol: "sparkles"),
    NexMenuItem(id: "songs", title: "Songs", symbol: "music.note.list"),
    NexMenuItem(id: "albums", title: "Albums", symbol: "square.stack"),
    NexMenuItem(id: "artists", title: "Artists", symbol: "music.microphone"),
]

final class NexSidebarModel: ObservableObject {
    let store = NexMusicStore.shared
    @Published var dark: Bool = true

    private var cancellables = Set<AnyCancellable>()

    init() {
        store.$section
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    var section: String { store.section }

    func update(json: String) {
        guard let object = nexParseObject(json) else { return }
        if let value = object["dark"] as? Bool, value != dark { dark = value }
    }
}

struct NexSidebarView: View {
    @ObservedObject var model: NexSidebarModel
    let ctx: UnsafeMutableRawPointer?
    let emit: NexEmitCallback?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                NexToolbarButton(symbol: "sidebar.left", help: "Hide Library") {
                    nexEmit(ctx, emit, "toggleSidebar")
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 80)
            .frame(height: 52)

            VStack(spacing: 2) {
                ForEach(nexMenuItems) { item in
                    let selected = model.section == item.id
                    Button(action: { model.store.setSection(item.id) }) {
                        HStack(spacing: 8) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 13))
                                .frame(width: 18)
                            Text(item.title)
                                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(selected ? 0.12 : 0))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NexVisualEffect(material: .sidebar, dark: model.dark).ignoresSafeArea())
        .ignoresSafeArea()
        .environment(\.colorScheme, model.dark ? .dark : .light)
        .preferredColorScheme(model.dark ? .dark : .light)
    }
}

// MARK: - C entry points (title bar and sidebar)

@_cdecl("nex_music_titlebar_new")
public func nex_music_titlebar_new(_ ctx: UnsafeMutableRawPointer?, _ emit: @escaping NexEmitCallback) -> UnsafeMutableRawPointer? {
    let model = NexTitleBarModel()
    let view = NSHostingView(rootView: NexTitleBarView(model: model, ctx: ctx, emit: emit))
    view.sizingOptions = []
    view.safeAreaRegions = []
    return Unmanaged.passRetained(view).toOpaque()
}

@_cdecl("nex_music_titlebar_update")
public func nex_music_titlebar_update(_ pointer: UnsafeMutableRawPointer?, _ json: UnsafePointer<CChar>?) {
    guard let pointer, let json else { return }
    let text = String(cString: json)
    let view = Unmanaged<NSHostingView<NexTitleBarView>>.fromOpaque(pointer).takeUnretainedValue()
    view.rootView.model.update(json: text)
}

@_cdecl("nex_music_sidebar_new")
public func nex_music_sidebar_new(_ ctx: UnsafeMutableRawPointer?, _ emit: @escaping NexEmitCallback) -> UnsafeMutableRawPointer? {
    let model = NexSidebarModel()
    let view = NSHostingView(rootView: NexSidebarView(model: model, ctx: ctx, emit: emit))
    view.sizingOptions = []
    view.safeAreaRegions = []
    return Unmanaged.passRetained(view).toOpaque()
}

@_cdecl("nex_music_sidebar_update")
public func nex_music_sidebar_update(_ pointer: UnsafeMutableRawPointer?, _ json: UnsafePointer<CChar>?) {
    guard let pointer, let json else { return }
    let text = String(cString: json)
    let view = Unmanaged<NSHostingView<NexSidebarView>>.fromOpaque(pointer).takeUnretainedValue()
    view.rootView.model.update(json: text)
}
