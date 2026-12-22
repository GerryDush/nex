// The macOS music library and player, owned by Swift:
//
// - the library (paths and tags) persists as JSON in the app's data
//   directory (`music-library.json` and `music-player.json`, the same
//   documents the TSX store wrote), seeded once from NSH's storage when
//   those files do not exist yet;
// - imports open NSOpenPanel and read tags and cover art through the Rust
//   side's C entry points (`nex_music_metadata_json`, `nex_music_lyrics_text`);
// - playback drives the precise AVPlayer in NexMusicPlayer.swift and keeps
//   the transport, lyrics and search state the SwiftUI views observe.
//
// The JS shell only passes theme/background props to the views and hears a
// few events back (toasts and whether the Now Playing overlay shows).

import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

// MARK: - Rust C entry points

@_silgen_name("nex_music_metadata_json")
private func nexMusicMetadataJSON(_ paths: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?

@_silgen_name("nex_music_lyrics_text")
private func nexMusicLyricsText(_ path: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?

@_silgen_name("nex_music_free_string")
private func nexMusicFreeString(_ pointer: UnsafeMutablePointer<CChar>?)

private struct NexMetaJSON: Decodable {
    let path: String
    let title: String
    let artist: String
    let album: String
    let cover: String?
}

private func nexMusicMetadata(_ paths: [String]) -> [NexMetaJSON] {
    guard !paths.isEmpty,
          let data = try? JSONSerialization.data(withJSONObject: paths),
          let json = String(data: data, encoding: .utf8) else { return [] }
    guard let raw = json.withCString({ nexMusicMetadataJSON($0) }) else { return [] }
    defer { nexMusicFreeString(raw) }
    let text = String(cString: raw)
    return (try? JSONDecoder().decode([NexMetaJSON].self, from: Data(text.utf8))) ?? []
}

private func nexMusicLyrics(_ path: String) -> String? {
    guard let raw = path.withCString({ nexMusicLyricsText($0) }) else { return nil }
    defer { nexMusicFreeString(raw) }
    return String(cString: raw)
}

// MARK: - Shell events

/// One live view's event callback into the JS shell. Stored in the root view
/// (or model) so it lives as long as the native view; deinit unregisters it
/// from the weak registry.
final class NexShellTarget {
    private let ctx: UnsafeMutableRawPointer?
    private let emit: NexEmitCallback

    init(ctx: UnsafeMutableRawPointer?, emit: @escaping NexEmitCallback) {
        self.ctx = ctx
        self.emit = emit
    }

    fileprivate func send(_ name: String, _ data: Any?) {
        nexEmit(ctx, emit, name, data)
    }

    deinit {
        NexShell.shared.remove(self)
    }
}

/// The weak registry of views that receive the store's shell events
/// (`toast`, `nowPlaying`).
final class NexShell {
    static let shared = NexShell()

    private struct WeakTarget {
        weak var target: NexShellTarget?
    }

    private var targets: [WeakTarget] = []

    private init() {}

    @discardableResult
    func register(ctx: UnsafeMutableRawPointer?, emit: @escaping NexEmitCallback) -> NexShellTarget {
        let target = NexShellTarget(ctx: ctx, emit: emit)
        targets.removeAll { $0.target == nil }
        targets.append(WeakTarget(target: target))
        return target
    }

    fileprivate func remove(_ target: NexShellTarget) {
        targets.removeAll { $0.target == nil || $0.target === target }
    }

    func emit(_ name: String, _ data: Any? = nil) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.emit(name, data) }
            return
        }
        targets.removeAll { $0.target == nil }
        for box in targets {
            box.target?.send(name, data)
        }
    }
}

// MARK: - Store

final class NexMusicStore: ObservableObject {
    static let shared = NexMusicStore()

    static let audioExtensions = [
        "mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "caf", "mp4", "ogg", "oga", "opus",
    ]

    @Published var tracks: [NexTrack] = []
    @Published var section: String = "discover"
    @Published var searchOpen = false
    @Published var searchQuery = ""
    @Published var selectedAlbum: String? = nil
    @Published var selectedArtist: String? = nil
    @Published var currentId: String? = nil
    @Published var playing = false
    @Published var buffering = false
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var volume: Double = 0.8
    @Published var repeatMode: String = "off"
    @Published var shuffle = false
    @Published var lyrics: String? = nil
    @Published var expanded = false
    @Published var playerError: String? = nil

    private let player = NexMusicAudioPlayer.shared
    private var hasPlayer = false
    private var lyricsToken = 0

    /// Set while a seek is in flight: the target position and the time until
    /// which progress reports far from it are considered stale (so a drag
    /// release or a lyric click does not make the bar jump back to a progress
    /// tick the player emitted before the seek took effect).
    private var pendingSeekTarget: Double = 0
    private var pendingSeekAt: TimeInterval = 0
    private var pendingSeekDeadline: TimeInterval = 0

    private init() {
        loadLibrary()
        loadPlayerSettings()
        player.onSwiftEvent = { [weak self] event in
            self?.handlePlayerEvent(event)
        }
        fillMissingCovers()
    }

    // MARK: Persistence

    private var dataDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("com.huacnlee.nex", isDirectory: true)
    }

    private var libraryFile: URL { dataDirectory.appendingPathComponent("music-library.json") }
    private var playerFile: URL { dataDirectory.appendingPathComponent("music-player.json") }

    private func legacyStorageValue(_ key: String) -> String? {
        let file = dataDirectory.appendingPathComponent("storage.json")
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object[key] as? String else { return nil }
        return value
    }

    private func basename(_ path: String) -> String {
        let clean = path.replacingOccurrences(of: "\\", with: "/")
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let name: String
        if let slash = clean.lastIndex(of: "/") {
            name = String(clean[clean.index(after: slash)...])
        } else {
            name = clean
        }
        let stem: String
        if let dot = name.lastIndex(of: "."), dot > name.startIndex {
            stem = String(name[..<dot])
        } else {
            stem = name
        }
        return stem.isEmpty ? "Unknown Track" : stem
    }

    private func parseLibrary(_ data: Data) -> [NexTrack]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["tracks"] as? [[String: Any]] else { return nil }
        var seen = Set<String>()
        var result: [NexTrack] = []
        for row in rows {
            guard let path = row["path"] as? String, !path.isEmpty else { continue }
            let rawTitle = (row["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? basename(path) : rawTitle
            let artist = row["artist"] as? String ?? ""
            let album = row["album"] as? String ?? ""
            let addedAt = nexDouble(row["addedAt"]) ?? 0
            let rawCover = row["cover"] as? String
            let cover = (rawCover?.isEmpty == false) ? rawCover : nil
            guard seen.insert(path).inserted else { continue }
            result.append(NexTrack(
                id: path,
                title: title,
                artist: artist,
                album: album,
                addedAt: addedAt,
                cover: cover
            ))
        }
        return result
    }

    private func loadLibrary() {
        if let data = try? Data(contentsOf: libraryFile), let loaded = parseLibrary(data) {
            tracks = loaded
            return
        }
        if let text = legacyStorageValue("nex.music.library.v1"),
           let data = text.data(using: .utf8),
           let loaded = parseLibrary(data) {
            tracks = loaded
            persistLibrary()
        }
    }

    private func loadPlayerSettings() {
        var data = try? Data(contentsOf: playerFile)
        if data == nil, let text = legacyStorageValue("nex.music.player.v1") {
            data = text.data(using: .utf8)
            if let data, applyPlayerSettings(data) {
                persistPlayer()
                return
            }
        }
        if let data { _ = applyPlayerSettings(data) }
    }

    @discardableResult
    private func applyPlayerSettings(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        if let raw = nexDouble(object["volume"]), raw.isFinite {
            volume = min(1, max(0, raw))
        }
        if let repeatValue = object["repeat"] as? String,
           repeatValue == "off" || repeatValue == "all" || repeatValue == "one" {
            repeatMode = repeatValue
        }
        if let shuffleValue = object["shuffle"] as? Bool {
            shuffle = shuffleValue
        }
        return true
    }

    private func persistLibrary() {
        let rows: [[String: Any]] = tracks.map { track in
            let cover: Any = track.cover ?? NSNull()
            return [
                "id": track.id,
                "path": track.id,
                "title": track.title,
                "artist": track.artist,
                "album": track.album,
                "addedAt": track.addedAt,
                "cover": cover,
            ]
        }
        let doc: [String: Any] = ["version": 1, "tracks": rows]
        write(doc, to: libraryFile)
    }

    private func persistPlayer() {
        let doc: [String: Any] = ["volume": volume, "repeat": repeatMode, "shuffle": shuffle]
        write(doc, to: playerFile)
    }

    private func write(_ object: [String: Any], to url: URL) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            // Persisting is best effort; the in-memory library stays.
        }
    }

    private func fillMissingCovers() {
        let missing = tracks.filter { ($0.cover?.isEmpty ?? true) }.map { $0.id }
        guard !missing.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var found: [String: String] = [:]
            var index = 0
            while index < missing.count {
                let batch = Array(missing[index..<min(index + 50, missing.count)])
                index += 50
                for meta in nexMusicMetadata(batch) {
                    if let cover = meta.cover, !cover.isEmpty {
                        found[meta.path] = cover
                    }
                }
            }
            guard !found.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                var changed = false
                let updated = self.tracks.map { track -> NexTrack in
                    guard (track.cover?.isEmpty ?? true), let cover = found[track.id] else { return track }
                    changed = true
                    return NexTrack(
                        id: track.id,
                        title: track.title,
                        artist: track.artist,
                        album: track.album,
                        addedAt: track.addedAt,
                        cover: cover
                    )
                }
                if changed {
                    self.tracks = updated
                    self.persistLibrary()
                }
            }
        }
    }

    // MARK: Shell notifications

    func emitNowPlayingState() {
        NexShell.shared.emit("nowPlaying", ["expanded": expanded, "hasTrack": currentId != nil])
    }

    private func emitToast(kind: String, title: String, body: String? = nil, ms: Int = 5000) {
        var payload: [String: Any] = ["kind": kind, "title": title, "ms": ms]
        if let body, !body.isEmpty { payload["body"] = body }
        NexShell.shared.emit("toast", payload)
    }

    // MARK: Import

    func importMusicFiles() {
        let panel = NSOpenPanel()
        panel.title = "Import Music"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let types = NexMusicStore.audioExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowedContentTypes = types.isEmpty ? [.audio] : types
        if panel.runModal() == .OK {
            addPaths(panel.urls.map { $0.path })
        }
    }

    func importMusicFolder() {
        let panel = NSOpenPanel()
        panel.title = "Import Music Folder"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK else { return }
        let folders = panel.urls.map { $0.path }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let files = NexMusicStore.collectAudioFiles(folders)
            DispatchQueue.main.async {
                guard let self else { return }
                if files.isEmpty {
                    self.emitToast(kind: "info", title: "No Music Found", body: "That folder has no audio files.", ms: 3500)
                    return
                }
                self.addPaths(files)
            }
        }
    }

    private static func isAudioFile(_ url: URL) -> Bool {
        audioExtensions.contains(url.pathExtension.lowercased())
    }

    private static func collectAudioFiles(_ roots: [String]) -> [String] {
        let limit = 2000
        var out: [String] = []
        func pushUnique(_ path: String) {
            if !out.contains(path) { out.append(path) }
        }
        for root in roots {
            let rootURL = URL(fileURLWithPath: root)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: root, isDirectory: &isDir) {
                if !isDir.boolValue {
                    if isAudioFile(rootURL) { pushUnique(root) }
                    continue
                }
            } else {
                continue
            }
            var stack: [URL] = [rootURL]
            while let dir = stack.popLast() {
                if out.count >= limit { break }
                guard let entries = try? FileManager.default.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
                    options: []
                ) else { continue }
                let sorted = entries.sorted { $0.path < $1.path }
                for url in sorted {
                    if out.count >= limit { break }
                    let name = url.lastPathComponent
                    if name.hasPrefix(".") { continue }
                    guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]) else { continue }
                    if values.isSymbolicLink == true { continue }
                    if values.isDirectory == true {
                        stack.append(url)
                    } else if values.isRegularFile == true && isAudioFile(url) {
                        pushUnique(url.path)
                    }
                }
            }
        }
        return out.sorted { a, b in
            let la = a.lowercased()
            let lb = b.lowercased()
            if la != lb { return la < lb }
            return a < b
        }
    }

    private func addPaths(_ paths: [String]) {
        let existing = Set(tracks.map { $0.id })
        let fresh = paths.filter { !existing.contains($0) }
        if fresh.isEmpty {
            emitToast(kind: "info", title: "Already in Library", body: "Those files are already imported.", ms: 3000)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let metas = nexMusicMetadata(fresh)
            DispatchQueue.main.async {
                guard let self else { return }
                let now = Date().timeIntervalSince1970 * 1000
                var seen = Set(self.tracks.map { $0.id })
                var added: [NexTrack] = []
                for meta in metas {
                    let path = meta.path
                    guard !path.isEmpty, seen.insert(path).inserted else { continue }
                    let rawTitle = meta.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let title = rawTitle.isEmpty ? self.basename(path) : rawTitle
                    let rawCover = meta.cover
                    let cover = (rawCover?.isEmpty == false) ? rawCover : nil
                    added.append(NexTrack(
                        id: path,
                        title: title,
                        artist: meta.artist,
                        album: meta.album,
                        addedAt: now,
                        cover: cover
                    ))
                }
                if added.isEmpty {
                    self.emitToast(kind: "error", title: "Could Not Import", body: "No readable audio files were found.")
                    return
                }
                self.tracks.append(contentsOf: added)
                self.persistLibrary()
                let count = added.count
                self.emitToast(
                    kind: "success",
                    title: "Imported \(count) \(count == 1 ? "track" : "tracks")",
                    ms: 3500
                )
            }
        }
    }

    // MARK: Search, sections and expansion

    func openSearch() {
        if !searchQuery.isEmpty { searchQuery = "" }
        if !searchOpen {
            searchOpen = true
            NexShell.shared.emit("searchOpen", true)
        }
    }

    func closeSearch() {
        // Keep the query while the overlay fades out; openSearch resets it.
        if searchOpen {
            searchOpen = false
            NexShell.shared.emit("searchOpen", false)
        }
    }

    func toggleSearch() {
        if searchOpen { closeSearch() } else { openSearch() }
    }

    func setSection(_ value: String) {
        closeSearch()
        if section != value { section = value }
        selectedAlbum = nil
        selectedArtist = nil
        if expanded {
            expanded = false
            emitNowPlayingState()
        }
    }

    func setExpanded(_ value: Bool) {
        if expanded != value {
            expanded = value
            emitNowPlayingState()
        }
    }

    func toggleExpanded() {
        setExpanded(!expanded)
    }

    // MARK: Playback

    private func disposePlayer() {
        hasPlayer = false
        player.close()
    }

    private func failPlayback(_ message: String) {
        playing = false
        buffering = false
        playerError = message
        emitToast(kind: "error", title: "Playback Error", body: message)
    }

    private func handlePlayerEvent(_ event: NexMusicPlayerEvent) {
        switch event {
        case .load(let value):
            if value.isFinite && value > 0 && abs(value - duration) > 0.0001 {
                duration = value
            }
        case .progress(let currentTime, let reportedDuration):
            applyProgress(currentTime: currentTime, reportedDuration: reportedDuration)
        case .buffer(let waiting):
            if buffering != waiting { buffering = waiting }
        case .end:
            handleTrackEnded()
        case .error(let message):
            failPlayback(message)
        }
    }

    private func applyProgress(currentTime: Double, reportedDuration: Double) {
        if reportedDuration.isFinite && reportedDuration > 0
            && abs(reportedDuration - duration) > 0.0001 {
            duration = reportedDuration
        }
        guard currentTime.isFinite, abs(currentTime - position) > 0.0001 else { return }
        let now = Date.timeIntervalSinceReferenceDate
        let seeking = now < pendingSeekDeadline
        let nearTarget = currentTime >= pendingSeekTarget - 0.25
            && currentTime <= pendingSeekTarget + (now - pendingSeekAt) + 0.25
        let staleAfterSeek = seeking && !nearTarget
        if !staleAfterSeek {
            if nearTarget { pendingSeekDeadline = 0 }
            position = currentTime
        }
    }

    func beginSeek(_ target: Double) {
        let now = Date.timeIntervalSinceReferenceDate
        position = target
        pendingSeekTarget = target
        pendingSeekAt = now
        pendingSeekDeadline = now + 0.9
    }

    func playTrack(_ id: String) {
        guard let track = tracks.first(where: { $0.id == id }) else { return }
        if id == currentId && hasPlayer {
            togglePlay()
            return
        }
        disposePlayer()
        currentId = id
        position = 0
        duration = 0
        playerError = nil
        playing = false
        buffering = true
        lyricsToken += 1
        let token = lyricsToken
        if lyrics != nil { lyrics = nil }
        emitNowPlayingState()

        let path = track.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let text = nexMusicLyrics(path)
            DispatchQueue.main.async {
                guard let self, token == self.lyricsToken, self.currentId == id else { return }
                if self.lyrics != text { self.lyrics = text }
            }
        }

        player.open(path: track.id, volume: Float(volume))
        hasPlayer = true
        player.play()
        playing = true
        buffering = false
    }

    private func handleTrackEnded() {
        playing = false
        if repeatMode == "one" {
            beginSeek(0)
            player.seek(to: 0)
            player.play()
            playing = true
            return
        }
        if let next = neighbor(step: 1, wrap: repeatMode == "all" || shuffle) {
            playTrack(next.id)
            return
        }
        // End of the library with repeat off: stay on the last track, stopped.
        let total = duration
        if total.isFinite { position = total }
    }

    /// The track `step` places from the current one, wrapping when asked (or
    /// when there is no current track: the first or last track).
    private func neighbor(step: Int, wrap: Bool) -> NexTrack? {
        let list = tracks
        if list.isEmpty { return nil }
        let index = currentId.flatMap { id in list.firstIndex { $0.id == id } } ?? -1
        if index >= 0 && shuffle && list.count > 1 {
            var pick = index
            var tries = 0
            while tries < 8 && pick == index {
                pick = Int.random(in: 0..<list.count)
                tries += 1
            }
            if pick == index { pick = (index + 1) % list.count }
            return list[pick]
        }
        if index < 0 {
            if step > 0 { return list[0] }
            return wrap ? list[list.count - 1] : nil
        }
        var next = index + step
        if next < 0 { next = wrap ? list.count - 1 : 0 }
        if next >= list.count { next = wrap ? 0 : list.count - 1 }
        let target = list[next]
        return target.id != currentId ? target : nil
    }

    func togglePlay() {
        guard let id = currentId else {
            if let first = tracks.first { playTrack(first.id) }
            return
        }
        if !hasPlayer {
            playTrack(id)
            return
        }
        if playing {
            player.pause()
            playing = false
            return
        }
        let total = duration
        // A lyric click while paused/ended issues seek(target) right before
        // playPause; only restart from 0 when the playhead actually sits at the end.
        let positionedBeforeEnd = total.isFinite && total > 0 && position < total - 0.05
        if !positionedBeforeEnd && (player.isEnded || (total.isFinite && total > 0 && position >= total - 0.05)) {
            beginSeek(0)
            player.seek(to: 0)
        }
        buffering = true
        player.play()
        playing = true
        buffering = false
    }

    func nextTrack() {
        if let target = neighbor(step: 1, wrap: true) {
            playTrack(target.id)
        }
    }

    func previousTrack() {
        if position > 3 {
            seek(0)
            return
        }
        if let target = neighbor(step: -1, wrap: true) {
            playTrack(target.id)
        }
    }

    func seek(_ seconds: Double) {
        guard hasPlayer, seconds.isFinite else { return }
        let total = duration
        let maxSeconds = total > 0 ? total : max(0, seconds)
        let target = min(maxSeconds, max(0, seconds))
        player.seek(to: target)
    }

    func setVolume(_ value: Double) {
        let level = min(1, max(0, value.isFinite ? value : 0))
        volume = level
        if hasPlayer {
            player.setVolume(Float(level))
        }
        persistPlayer()
    }

    func cycleRepeat() {
        switch repeatMode {
        case "off": repeatMode = "all"
        case "all": repeatMode = "one"
        default: repeatMode = "off"
        }
        persistPlayer()
    }

    func cycleShuffle() {
        shuffle = !shuffle
        persistPlayer()
    }

    func removeTrack(_ id: String) {
        let wasCurrent = currentId == id
        tracks.removeAll { $0.id == id }
        persistLibrary()
        if wasCurrent {
            disposePlayer()
            currentId = nil
            position = 0
            duration = 0
            playing = false
            buffering = false
            playerError = nil
            lyricsToken += 1
            if lyrics != nil { lyrics = nil }
            if expanded { expanded = false }
            emitNowPlayingState()
        }
    }

    /// Stops playback and frees the player (app shutdown).
    func stopMusic() {
        lyricsToken += 1
        disposePlayer()
        playing = false
        buffering = false
    }
}
