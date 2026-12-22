// The music search panel: a command-palette-style overlay over the music
// content, opened from the title bar's search button. It searches songs,
// albums and artists in the local library (the pages themselves no longer
// carry search fields); Up/Down move, Return plays or opens the selection,
// Escape or a click outside closes.

import AppKit
import Combine
import SwiftUI

struct NexMusicSearchItem: Identifiable {
    enum Kind {
        case track(NexTrack)
        case album(NexAlbum)
        case artist(NexArtist)
    }

    let id: String
    let section: String
    let title: String
    let subtitle: String
    let kind: Kind
}

final class NexMusicSearchViewModel: ObservableObject {
    let store: NexMusicStore
    @Published var results: [NexMusicSearchItem] = []
    @Published var selectedIndex = 0

    private var cancellables = Set<AnyCancellable>()

    init(store: NexMusicStore) {
        self.store = store
        rebuild(tracks: store.tracks, query: store.searchQuery)
        store.$tracks
            .sink { [weak self] tracks in
                guard let self else { return }
                self.rebuild(tracks: tracks, query: self.store.searchQuery)
            }
            .store(in: &cancellables)
        store.$searchQuery
            .sink { [weak self] query in
                guard let self else { return }
                self.selectedIndex = 0
                self.rebuild(tracks: self.store.tracks, query: query)
            }
            .store(in: &cancellables)
        store.$section
            .sink { [weak self] _ in
                guard let self else { return }
                self.selectedIndex = 0
                self.rebuild(tracks: self.store.tracks, query: self.store.searchQuery)
            }
            .store(in: &cancellables)
    }

    /// The order the result sections are shown in: the current page's section
    /// comes first, followed by the others.
    var sectionOrder: [String] {
        switch store.section {
        case "albums": return ["Albums", "Songs", "Artists"]
        case "artists": return ["Artists", "Songs", "Albums"]
        default: return ["Songs", "Albums", "Artists"]
        }
    }

    private struct SectionRange {
        let name: String
        let start: Int
        let count: Int
    }

    private var sectionRanges: [SectionRange] {
        var ranges: [SectionRange] = []
        var start = 0
        for name in sectionOrder {
            let count = results.filter { $0.section == name }.count
            if count > 0 {
                ranges.append(SectionRange(name: name, start: start, count: count))
                start += count
            }
        }
        return ranges
    }

    private func rebuild(tracks: [NexTrack], query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func matches(_ text: String) -> Bool {
            q.isEmpty || text.lowercased().contains(q)
        }
        var songs: [NexMusicSearchItem] = []
        let matchedSongs = tracks.filter { matches("\($0.title) \($0.artist) \($0.album)") }
        for track in matchedSongs.prefix(6) {
            songs.append(NexMusicSearchItem(
                id: "track:\(track.id)",
                section: "Songs",
                title: track.title,
                subtitle: track.subtitle,
                kind: .track(track)
            ))
        }
        var albums: [NexMusicSearchItem] = []
        let matchedAlbums = nexBuildAlbums(tracks).filter { matches("\($0.title) \($0.artist)") }
        for album in matchedAlbums.prefix(8) {
            albums.append(NexMusicSearchItem(
                id: "album:\(album.id)",
                section: "Albums",
                title: album.title,
                subtitle: album.artist,
                kind: .album(album)
            ))
        }
        var artists: [NexMusicSearchItem] = []
        let matchedArtists = nexBuildArtists(tracks).filter { matches($0.name) }
        for artist in matchedArtists.prefix(8) {
            let count = artist.tracks.count
            artists.append(NexMusicSearchItem(
                id: "artist:\(artist.id)",
                section: "Artists",
                title: artist.name,
                subtitle: "\(count) \(count == 1 ? "song" : "songs")",
                kind: .artist(artist)
            ))
        }
        let bySection: [String: [NexMusicSearchItem]] = [
            "Songs": songs,
            "Albums": albums,
            "Artists": artists,
        ]
        let items = sectionOrder.flatMap { bySection[$0] ?? [] }
        results = items
        if selectedIndex >= items.count {
            selectedIndex = max(0, items.count - 1)
        }
    }

    /// Moves the selection by direction. Grid sections (albums, artists) move
    /// by rows with Up/Down and by columns with Left/Right; the song list is a
    /// vertical list, so Left/Right are left to the text field's cursor.
    func move(_ direction: NexSearchMoveDirection, albumColumns: Int, artistColumns: Int) -> Bool {
        let total = results.count
        guard total > 0 else { return direction == .up || direction == .down }
        let ranges = sectionRanges
        guard let rangeIndex = ranges.firstIndex(where: {
            selectedIndex >= $0.start && selectedIndex < $0.start + $0.count
        }) else { return false }
        let current = ranges[rangeIndex]
        let isGrid = current.name != "Songs"
        let columns = max(1, current.name == "Albums" ? albumColumns : artistColumns)

        switch direction {
        case .up, .down:
            if isGrid {
                let local = selectedIndex - current.start
                let row = local / columns
                let column = local % columns
                if direction == .down {
                    let nextRowStart = (row + 1) * columns
                    if nextRowStart < current.count {
                        // Same column in the next row; if that row is shorter,
                        // land on its last item rather than jumping away.
                        selectedIndex = current.start + min(nextRowStart + column, current.count - 1)
                    } else if rangeIndex + 1 < ranges.count {
                        let next = ranges[rangeIndex + 1]
                        if next.name == "Songs" {
                            selectedIndex = next.start
                        } else {
                            let nextColumns = max(1, next.name == "Albums" ? albumColumns : artistColumns)
                            selectedIndex = next.start + min(min(column, nextColumns - 1), next.count - 1)
                        }
                    }
                } else {
                    if row > 0 {
                        selectedIndex = current.start + (row - 1) * columns + column
                    } else if rangeIndex > 0 {
                        let prev = ranges[rangeIndex - 1]
                        if prev.name == "Songs" {
                            selectedIndex = prev.start + prev.count - 1
                        } else {
                            let prevColumns = max(1, prev.name == "Albums" ? albumColumns : artistColumns)
                            let bottomRowStart = ((prev.count - 1) / prevColumns) * prevColumns
                            selectedIndex = prev.start + min(bottomRowStart + min(column, prevColumns - 1), prev.count - 1)
                        }
                    }
                }
            } else if direction == .down {
                if selectedIndex + 1 < current.start + current.count {
                    selectedIndex += 1
                } else if rangeIndex + 1 < ranges.count {
                    selectedIndex = ranges[rangeIndex + 1].start
                }
            } else {
                if selectedIndex > current.start {
                    selectedIndex -= 1
                } else if rangeIndex > 0 {
                    let prev = ranges[rangeIndex - 1]
                    selectedIndex = prev.start + prev.count - 1
                }
            }
            return true
        case .left, .right:
            guard isGrid else { return false }
            selectedIndex = direction == .left
                ? (selectedIndex - 1 + total) % total
                : (selectedIndex + 1) % total
            return true
        }
    }

    func runSelected() {
        run(at: selectedIndex)
    }

    func run(at index: Int) {
        guard index >= 0, index < results.count else { return }
        switch results[index].kind {
        case .track(let track):
            store.playTrack(track.id)
            store.closeSearch()
        case .album(let album):
            store.setSection("albums")
            store.selectedAlbum = album.id
            store.closeSearch()
        case .artist(let artist):
            store.setSection("artists")
            store.selectedArtist = artist.id
            store.closeSearch()
        }
    }
}

enum NexSearchMoveDirection {
    case up, down, left, right
}

/// The panel's search field: a borderless NSTextField that takes focus when
/// the overlay appears. Navigation keys (arrows, Return, Escape) are caught
/// by the overlay's key monitor before the field editor sees them.
final class NexSearchInputField: NSTextField {
    private var requestedFocus = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !requestedFocus else { return }
        requestedFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }
}

struct NexSearchInput: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let dark: Bool

    func makeNSView(context: Context) -> NexSearchInputField {
        let field = NexSearchInputField()
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.isSelectable = true
        field.font = NSFont.systemFont(ofSize: 15)
        field.textColor = .labelColor
        field.placeholderString = placeholder
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NexSearchInputField, context: Context) {
        context.coordinator.parent = self
        // Never rewrite the field while it is being edited (an input method's
        // marked text is part of stringValue): doing so interrupts pinyin
        // composition.
        if field.currentEditor() == nil, field.stringValue != text {
            field.stringValue = text
        }
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
        }
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if field.appearance?.name != appearance?.name {
            field.appearance = appearance
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NexSearchInput

        init(_ parent: NexSearchInput) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            // While an input method is composing (marked text), keep the query
            // as it was; the committed text updates it when composition ends.
            if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() {
                return
            }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }
    }
}

/// Catches the panel's navigation keys (arrows, Return, Escape) while the
/// overlay is mounted, before the focused search field's editor handles them.
/// `onMove` returns whether the key was handled; an unhandled Left/Right is
/// passed to the text field so it can move its cursor in the song list.
struct NexSearchKeyMonitor: NSViewRepresentable {
    let onMove: (NexSearchMoveDirection) -> Bool
    let onSubmit: () -> Void
    let onCancel: () -> Void
    /// The results list's frame (top-left coordinates), the only place scroll
    /// events may pass through to the panel; elsewhere they are swallowed so
    /// the page behind the overlay does not scroll.
    let scrollPanelRect: CGRect

    final class Coordinator {
        weak var view: NSView?
        var monitor: Any?
        var scrollMonitor: Any?
        var scrollPanelRect: CGRect = .zero
        var onMove: ((NexSearchMoveDirection) -> Bool)?
        var onSubmit: (() -> Void)?
        var onCancel: (() -> Void)?
    }

    final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughView(frame: .zero)
        let coordinator = context.coordinator
        coordinator.view = view
        coordinator.onMove = onMove
        coordinator.onSubmit = onSubmit
        coordinator.onCancel = onCancel
        coordinator.scrollPanelRect = scrollPanelRect
        coordinator.scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak coordinator] event in
            guard let coordinator, let view = coordinator.view, event.window === view.window else {
                return event
            }
            let point = view.convert(event.locationInWindow, from: nil)
            let rect = coordinator.scrollPanelRect
            let panel = CGRect(x: rect.minX,
                               y: view.bounds.height - rect.maxY,
                               width: rect.width,
                               height: rect.height)
            return panel.contains(point) ? event : nil
        }
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator] event in
            guard let coordinator, let view = coordinator.view, event.window === view.window else {
                return event
            }
            // An input method composing pinyin owns the arrow keys, Return and
            // Escape until its candidate is committed: let the field editor see
            // them instead of moving the selection or closing the panel.
            if let editor = event.window?.firstResponder as? NSTextView, editor.hasMarkedText() {
                return event
            }
            switch event.keyCode {
            case 53:
                coordinator.onCancel?()
                return nil
            case 126:
                return coordinator.onMove?(.up) == true ? nil : event
            case 125:
                return coordinator.onMove?(.down) == true ? nil : event
            case 123:
                return coordinator.onMove?(.left) == true ? nil : event
            case 124:
                return coordinator.onMove?(.right) == true ? nil : event
            case 36, 76:
                coordinator.onSubmit?()
                return nil
            default:
                return event
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.view = nsView
        context.coordinator.onMove = onMove
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onCancel = onCancel
        context.coordinator.scrollPanelRect = scrollPanelRect
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor {
            NSEvent.removeMonitor(monitor)
            coordinator.monitor = nil
        }
        if let scrollMonitor = coordinator.scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            coordinator.scrollMonitor = nil
        }
    }
}

struct NexMusicSearchOverlay: View {
    @ObservedObject var model: NexContentModel
    @StateObject private var vm: NexMusicSearchViewModel
    @State private var mounted = false
    @State private var visible = false

    init(model: NexContentModel) {
        self.model = model
        _vm = StateObject(wrappedValue: NexMusicSearchViewModel(store: model.store))
    }

    private var queryBinding: Binding<String> {
        Binding(
            get: { model.searchQuery },
            set: { value in
                if model.searchQuery != value { model.searchQuery = value }
            }
        )
    }

    private func contentHeight(albumCols: Int, artistCols: Int, albumCardWidth: CGFloat) -> CGFloat {
        if vm.results.isEmpty { return 44 }
        let songCount = vm.results.filter { $0.section == "Songs" }.count
        let albumCount = vm.results.filter { $0.section == "Albums" }.count
        let artistCount = vm.results.filter { $0.section == "Artists" }.count
        var height: CGFloat = 8
        for name in vm.sectionOrder {
            switch name {
            case "Songs" where songCount > 0:
                height += 24 + CGFloat(songCount) * 32
            case "Albums" where albumCount > 0:
                let rows = CGFloat((albumCount + albumCols - 1) / albumCols)
                // Cover fills the card width; plus the two text lines and padding.
                let rowHeight = max(40, albumCardWidth - 12) + 51
                height += 24 + rows * rowHeight + max(0, rows - 1) * 12 + 6
            case "Artists" where artistCount > 0:
                let rows = CGFloat((artistCount + artistCols - 1) / artistCols)
                height += 24 + rows * 88 + max(0, rows - 1) * 10 + 6
            default:
                break
            }
        }
        return height
    }

    var body: some View {
        GeometryReader { geo in
            if mounted {
                let panelWidth = min(420, max(300, geo.size.width - 32))
                let albumGap: CGFloat = 14
                let artistGap: CGFloat = 12
                let innerWidth = panelWidth - 24
                let albumCols = max(1, Int((innerWidth + albumGap) / (80 + albumGap)))
                let artistCols = max(1, Int((innerWidth + artistGap) / (76 + artistGap)))
                let albumCardWidth = (innerWidth - CGFloat(albumCols - 1) * albumGap) / CGFloat(albumCols)
                let artistCardWidth = (innerWidth - CGFloat(artistCols - 1) * artistGap) / CGFloat(artistCols)
                let fieldHeight: CGFloat = 46
                let fieldGap: CGFloat = 10
                let maxListHeight = max(60, min(460, geo.size.height - 75 - fieldHeight - fieldGap - 34 - 30))
                let listHeight = vm.results.isEmpty
                    ? 44
                    : min(maxListHeight, contentHeight(albumCols: albumCols, artistCols: artistCols, albumCardWidth: albumCardWidth))
                ZStack(alignment: .top) {
                    Color.black.opacity(visible ? 0.16 : 0)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if visible { model.closeSearch() }
                        }
                    VStack(spacing: fieldGap) {
                        searchField
                        VStack(spacing: 0) {
                            content(
                                albumCols: albumCols,
                                artistCols: artistCols,
                                albumCardWidth: albumCardWidth,
                                artistCardWidth: artistCardWidth,
                                listHeight: listHeight
                            )
                            .frame(height: listHeight)
                            footer
                        }
                        .frame(width: panelWidth)
                        .modifier(
                            NexPanelGlass(
                                corner: 14,
                                cardHex: model.cardHex,
                                separatorHex: model.separatorHex
                            )
                        )
                    }
                    .frame(width: panelWidth)
                    .padding(.top, 75)
                    .contentShape(Rectangle())
                    .onTapGesture { }
                    .opacity(visible ? 1 : 0)
                    .blur(radius: visible ? 0 : 12)
                    .scaleEffect(visible ? 1 : 0.97)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(visible)
                .background {
                    if visible {
                        NexSearchKeyMonitor(
                            onMove: { direction in
                                vm.move(direction, albumColumns: albumCols, artistColumns: artistCols)
                            },
                            onSubmit: { vm.runSelected() },
                            onCancel: { model.closeSearch() },
                            scrollPanelRect: CGRect(
                                x: (geo.size.width - panelWidth) / 2,
                                y: 75 + fieldHeight + fieldGap,
                                width: panelWidth,
                                height: listHeight
                            )
                        )
                    }
                }
            }
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, model.dark ? .dark : .light)
        .onAppear {
            guard model.searchOpen else { return }
            mounted = true
            DispatchQueue.main.async {
                guard model.searchOpen else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    visible = true
                }
            }
        }
        .onChange(of: model.searchOpen) { _, open in
            if open {
                mounted = true
                DispatchQueue.main.async {
                    guard model.searchOpen else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        visible = true
                    }
                }
            } else {
                withAnimation(.easeIn(duration: 0.15)) {
                    visible = false
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    if !model.searchOpen {
                        mounted = false
                    }
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Color(hex: model.foregroundHex).opacity(0.68))
            NexSearchInput(
                text: queryBinding,
                placeholder: "Search songs, albums, and artists…",
                dark: model.dark
            )
            .frame(maxWidth: .infinity)
            .frame(height: 24)
        }
        .padding(.horizontal, 18)
        .frame(height: 46)
        .modifier(NexSearchFieldGlass(dark: model.dark))
    }

    private var songItems: [NexMusicSearchIndexed] {
        vm.results.enumerated().compactMap { index, item in
            item.section == "Songs" ? NexMusicSearchIndexed(index: index, item: item) : nil
        }
    }

    private var albumItems: [NexMusicSearchIndexed] {
        vm.results.enumerated().compactMap { index, item in
            item.section == "Albums" ? NexMusicSearchIndexed(index: index, item: item) : nil
        }
    }

    private var artistItems: [NexMusicSearchIndexed] {
        vm.results.enumerated().compactMap { index, item in
            item.section == "Artists" ? NexMusicSearchIndexed(index: index, item: item) : nil
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color(hex: model.foregroundHex).opacity(0.85))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .frame(height: 24)
    }

    private func chunks<T>(_ items: [T], size: Int) -> [[T]] {
        stride(from: 0, to: items.count, by: max(1, size)).map { start in
            Array(items[start..<min(start + max(1, size), items.count)])
        }
    }

    @ViewBuilder
    private func content(
        albumCols: Int,
        artistCols: Int,
        albumCardWidth: CGFloat,
        artistCardWidth: CGFloat,
        listHeight: CGFloat
    ) -> some View {
        if vm.results.isEmpty {
            Text(model.store.tracks.isEmpty ? "No music in your library" : "No matches")
                .font(.system(size: 13))
                .foregroundStyle(Color(hex: model.foregroundHex).opacity(0.72))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let albumRows = chunks(albumItems, size: albumCols)
            let artistRows = chunks(artistItems, size: artistCols)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: 0).id("search-top")
                        ForEach(vm.sectionOrder, id: \.self) { name in
                            switch name {
                            case "Songs":
                                if !songItems.isEmpty {
                                    sectionTitle("Songs")
                                    ForEach(songItems) { entry in
                                        NexMusicSearchRow(model: model, vm: vm, index: entry.index, item: entry.item)
                                    }
                                }
                            case "Albums":
                                if !albumRows.isEmpty {
                                    sectionTitle("Albums")
                                    VStack(alignment: .leading, spacing: 12) {
                                        ForEach(albumRows.indices, id: \.self) { rowIndex in
                                            HStack(alignment: .top, spacing: 14) {
                                                ForEach(albumRows[rowIndex]) { entry in
                                                    NexMusicSearchAlbumCard(
                                                        model: model,
                                                        vm: vm,
                                                        index: entry.index,
                                                        item: entry.item,
                                                        coverSize: max(40, albumCardWidth - 12)
                                                    )
                                                    .frame(width: albumCardWidth, alignment: .leading)
                                                }
                                            }
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 6)
                                }
                            case "Artists":
                                if !artistRows.isEmpty {
                                    sectionTitle("Artists")
                                    VStack(alignment: .leading, spacing: 10) {
                                        ForEach(artistRows.indices, id: \.self) { rowIndex in
                                            HStack(alignment: .top, spacing: 12) {
                                                ForEach(artistRows[rowIndex]) { entry in
                                                    NexMusicSearchArtistCell(model: model, vm: vm, index: entry.index, item: entry.item)
                                                        .frame(width: artistCardWidth)
                                                }
                                            }
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 6)
                                }
                            default:
                                EmptyView()
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.hidden)
                .onChange(of: vm.selectedIndex) { _, newValue in
                    guard newValue >= 0, newValue < vm.results.count else { return }
                    // Only a list taller than the panel scrolls: scrolling short
                    // content to an anchor would push its header down.
                    guard contentHeight(albumCols: albumCols, artistCols: artistCols, albumCardWidth: albumCardWidth) > listHeight else { return }
                    let target = "search-row-\(vm.results[newValue].id)"
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo(target)
                        }
                    }
                }
                .onChange(of: model.searchQuery) { _, _ in
                    proxy.scrollTo("search-top", anchor: .top)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Spacer(minLength: 0)
            keycap("↑↓←→")
            footerLabel("Navigate")
            keycap("↩")
            footerLabel("Open")
            keycap("esc")
            footerLabel("Close")
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(height: 1)
        }
    }

    private func footerLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(hex: model.foregroundHex).opacity(0.75))
    }

    private func keycap(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(Color(hex: model.foregroundHex).opacity(0.8))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.5)
            )
    }
}

struct NexMusicSearchIndexed: Identifiable {
    let index: Int
    let item: NexMusicSearchItem
    /// Matches the id ScrollViewReader scrolls to. Keeping the ForEach identity
    /// and the scroll target the same avoids the explicit `.id` on a ForEach
    /// child being ignored when the item ids are strings.
    var id: String { "search-row-\(item.id)" }
}

/// An album result: a cover card in the search panel's grid.
private struct NexMusicSearchAlbumCard: View {
    @ObservedObject var model: NexContentModel
    @ObservedObject var vm: NexMusicSearchViewModel
    let index: Int
    let item: NexMusicSearchItem
    let coverSize: CGFloat

    private var selected: Bool { vm.selectedIndex == index }
    @State private var hovered = false

    var body: some View {
        let foreground = Color(hex: model.foregroundHex)
        let secondary = Color(hex: model.foregroundHex).opacity(0.72)
        VStack(alignment: .leading, spacing: 5) {
            if case .album(let album) = item.kind {
                NexCoverArt(
                    title: album.title,
                    size: coverSize,
                    corner: 9,
                    accentHex: model.accentHex,
                    accentForegroundHex: model.accentForegroundHex,
                    cover: album.cover
                )
            }
            NexMarqueeText(text: item.title, active: selected, color: foreground, fontSize: 12)
                .frame(width: coverSize, alignment: .leading)
            Text(item.subtitle)
                .font(.system(size: 11))
                .foregroundStyle(secondary)
                .lineLimit(1)
                .frame(width: coverSize, alignment: .leading)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if selected || hovered {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(selected ? 0.12 : 0.06))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { hovered = $0 }
        .onTapGesture { vm.run(at: index) }
    }
}

/// An artist result: a circular avatar in the search panel's grid.
private struct NexMusicSearchArtistCell: View {
    @ObservedObject var model: NexContentModel
    @ObservedObject var vm: NexMusicSearchViewModel
    let index: Int
    let item: NexMusicSearchItem

    private var selected: Bool { vm.selectedIndex == index }
    @State private var hovered = false

    var body: some View {
        let foreground = Color(hex: model.foregroundHex)
        VStack(spacing: 5) {
            if case .artist(let artist) = item.kind {
                NexCoverArt(
                    title: artist.name,
                    size: 56,
                    corner: 28,
                    accentHex: model.accentHex,
                    accentForegroundHex: model.accentForegroundHex,
                    cover: artist.cover
                )
            }
            NexMarqueeText(text: item.title, active: selected, color: foreground, fontSize: 12)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity)
        .background {
            if selected || hovered {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(selected ? 0.12 : 0.06))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { hovered = $0 }
        .onTapGesture { vm.run(at: index) }
    }
}

/// One result row, observing the view model itself so its selection highlight
/// always follows `selectedIndex` (a single highlighted row).
private struct NexMusicSearchRow: View {
    @ObservedObject var model: NexContentModel
    @ObservedObject var vm: NexMusicSearchViewModel
    let index: Int
    let item: NexMusicSearchItem

    private var selected: Bool { vm.selectedIndex == index }
    @State private var hovered = false

    var body: some View {
        let foreground = Color(hex: model.foregroundHex)
        let secondary = Color(hex: model.foregroundHex).opacity(0.72)
        HStack(spacing: 8) {
            artwork
            NexMarqueeText(text: item.title, active: selected, color: foreground)
            Spacer(minLength: 8)
            Text(item.subtitle)
                .font(.system(size: 11))
                .foregroundStyle(secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if selected || hovered {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(selected ? 0.12 : 0.06))
            }
        }
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture { vm.run(at: index) }
    }

    @ViewBuilder
    private var artwork: some View {
        switch item.kind {
        case .track(let track):
            NexCoverArt(
                title: track.title,
                size: 24,
                corner: 5,
                accentHex: model.accentHex,
                accentForegroundHex: model.accentForegroundHex,
                cover: track.cover
            )
        case .album(let album):
            NexCoverArt(
                title: album.title,
                size: 24,
                corner: 5,
                accentHex: model.accentHex,
                accentForegroundHex: model.accentForegroundHex,
                cover: album.cover
            )
        case .artist(let artist):
            NexCoverArt(
                title: artist.name,
                size: 24,
                corner: 12,
                accentHex: model.accentHex,
                accentForegroundHex: model.accentForegroundHex,
                cover: artist.cover
            )
        }
    }
}

// MARK: - C entry points (full-window search overlay)

/// The overlay spans the whole window (sidebar, title bar and content) so its
/// mask is one continuous layer; while search is closed it lets clicks pass
/// through to the views underneath.
final class NexMusicSearchHostingView: NSHostingView<NexMusicSearchOverlay> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard NexMusicStore.shared.searchOpen else { return nil }
        return super.hitTest(point)
    }
}

@_cdecl("nex_music_search_new")
public func nex_music_search_new(_ ctx: UnsafeMutableRawPointer?, _ emit: @escaping NexEmitCallback) -> UnsafeMutableRawPointer? {
    let model = NexContentModel()
    let view = NexMusicSearchHostingView(rootView: NexMusicSearchOverlay(model: model))
    view.sizingOptions = []
    view.safeAreaRegions = []
    return Unmanaged.passRetained(view).toOpaque()
}

@_cdecl("nex_music_search_update")
public func nex_music_search_update(_ pointer: UnsafeMutableRawPointer?, _ json: UnsafePointer<CChar>?) {
    guard let pointer, let json else { return }
    let text = String(cString: json)
    let view = Unmanaged<NexMusicSearchHostingView>.fromOpaque(pointer).takeUnretainedValue()
    view.rootView.model.update(json: text)
}
