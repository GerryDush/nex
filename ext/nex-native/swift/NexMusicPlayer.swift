// Native audio player for local music files whose AVFoundation timing is
// estimated (FLAC): AVPlayer built from a bare URL relies on imprecise
// duration/timing, so a seek lands seconds away from the requested time while
// `currentTime` reports the target. Opening the asset with
// `AVURLAssetPreferPreciseDurationAndTimingKey` makes the decoder read the
// stream's real timing (as in the just_audio FLAC seek fix) and seeking stays
// sample-accurate. The player mirrors the events of nsh's AudioPlayer and
// posts them as JSON to the Rust side, which forwards them to JS.

import AVFoundation
import Foundation

public typealias NexMusicPlayerEventCallback = @convention(c) (UnsafePointer<CChar>?) -> Void

/// The player's events for the Swift music store (the same ones JS receives
/// through the C callback).
enum NexMusicPlayerEvent {
    case load(duration: Double)
    case progress(currentTime: Double, duration: Double)
    case buffer(buffering: Bool)
    case end
    case error(message: String)
}

final class NexMusicAudioPlayer {
    static let shared = NexMusicAudioPlayer()

    private var player: AVPlayer?
    private var item: AVPlayerItem?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var controlObserver: NSKeyValueObservation?

    private var duration: Double = 0
    private var volume: Float = 0.8
    private var ready = false
    private var wantsPlay = false
    private var playing = false
    private var ended = false
    private var buffering = false
    private var pendingSeek: Double?
    private var generation = 0

    var onEvent: NexMusicPlayerEventCallback?
    var onSwiftEvent: ((NexMusicPlayerEvent) -> Void)?

    /// Whether playback reached the end of the file and has not restarted.
    var isEnded: Bool { ended }

    private init() {}

    private func emit(_ body: [String: Any]) {
        if let onSwiftEvent, let type = body["type"] as? String {
            switch type {
            case "load":
                onSwiftEvent(.load(duration: body["duration"] as? Double ?? 0))
            case "progress":
                onSwiftEvent(.progress(
                    currentTime: body["currentTime"] as? Double ?? 0,
                    duration: body["duration"] as? Double ?? 0
                ))
            case "buffer":
                onSwiftEvent(.buffer(buffering: body["buffering"] as? Bool ?? false))
            case "end":
                onSwiftEvent(.end)
            case "error":
                onSwiftEvent(.error(message: body["message"] as? String ?? "Playback failed"))
            default:
                break
            }
        }
        guard let callback = onEvent,
              let data = try? JSONSerialization.data(withJSONObject: body),
              let json = String(data: data, encoding: .utf8) else { return }
        json.withCString { callback($0) }
    }

    private func emitError(_ message: String) {
        emit(["type": "error", "message": message])
    }

    private func emitProgress(_ explicit: Double? = nil) {
        let raw: Double
        if let explicit {
            raw = explicit
        } else {
            raw = player?.currentTime().seconds ?? 0
        }
        guard raw.isFinite else { return }
        let upper = duration > 0 ? duration : max(0, raw)
        let current = min(max(0, raw), upper)
        emit(["type": "progress", "currentTime": current, "duration": duration])
    }

    private func teardown() {
        statusObserver?.invalidate()
        statusObserver = nil
        controlObserver?.invalidate()
        controlObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let player, let observer = timeObserver {
            player.removeTimeObserver(observer)
        }
        timeObserver = nil
        player?.pause()
        player = nil
        item = nil
        ready = false
        wantsPlay = false
        playing = false
        ended = false
        buffering = false
        pendingSeek = nil
        duration = 0
    }

    func open(path: String, volume: Float) {
        teardown()
        generation += 1
        let gen = generation
        self.volume = min(max(0, volume), 1)

        let url = URL(fileURLWithPath: path)
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.volume = self.volume
        player.automaticallyWaitsToMinimizeStalling = true
        self.item = item
        self.player = player

        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let seconds = item.duration.seconds
            let message = item.error?.localizedDescription
            DispatchQueue.main.async { [weak self] in
                self?.handleStatus(status, seconds: seconds, message: message, generation: gen)
            }
        }
        controlObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            DispatchQueue.main.async { [weak self] in
                self?.handleBuffering(waiting, generation: gen)
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.handleEnd(generation: gen)
        }

        let interval: TimeInterval = 0.1
        let observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: interval, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            self?.tick(generation: gen)
        }
        timeObserver = observer
    }

    private func handleStatus(_ status: AVPlayerItem.Status, seconds: Double, message: String?, generation gen: Int) {
        guard gen == generation else { return }
        switch status {
        case .readyToPlay:
            if !ready {
                ready = true
                if seconds.isFinite && seconds > 0 { duration = seconds }
                emit(["type": "load", "duration": duration])
            }
            if let target = pendingSeek {
                pendingSeek = nil
                seekInternal(to: target)
            }
            if wantsPlay {
                wantsPlay = false
                start()
            }
        case .failed:
            ready = false
            emitError(message ?? "Could not play this track")
        default:
            break
        }
    }

    private func handleBuffering(_ waiting: Bool, generation gen: Int) {
        guard gen == generation, buffering != waiting else { return }
        buffering = waiting
        emit(["type": "buffer", "buffering": waiting])
    }

    private func handleEnd(generation gen: Int) {
        guard gen == generation else { return }
        playing = false
        wantsPlay = false
        ended = true
        let total = duration > 0 ? duration : (player?.currentTime().seconds ?? 0)
        emitProgress(total)
        emit(["type": "end"])
    }

    private func tick(generation gen: Int) {
        guard gen == generation, ready, playing else { return }
        emitProgress()
    }

    private func start() {
        guard let player, ready else { return }
        ended = false
        playing = true
        player.playImmediately(atRate: 1.0)
        emitProgress()
    }

    private func seekInternal(to seconds: Double) {
        guard let player else { return }
        let target = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        ended = false
        if !ready {
            pendingSeek = target
            return
        }
        let gen = generation
        let time = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.generation else { return }
                self.emitProgress()
            }
        }
    }

    func play() {
        guard item != nil else { return }
        if !ready {
            wantsPlay = true
            return
        }
        let current = player?.currentTime().seconds ?? 0
        if ended || (duration > 0 && current >= duration - 0.05) {
            seekInternal(to: 0)
        }
        start()
    }

    func pause() {
        wantsPlay = false
        playing = false
        player?.pause()
    }

    func seek(to seconds: Double) {
        seekInternal(to: seconds)
    }

    func setVolume(_ value: Float) {
        volume = min(max(0, value), 1)
        player?.volume = volume
    }

    func close() {
        teardown()
        generation += 1
    }

    func setEventCallback(_ callback: NexMusicPlayerEventCallback?) {
        onEvent = callback
    }
}

private func nexMusicPlayerOnMain(_ body: @escaping () -> Void) {
    if Thread.isMainThread {
        body()
    } else {
        DispatchQueue.main.async(execute: body)
    }
}

@_cdecl("nex_music_player_set_event_callback")
public func nex_music_player_set_event_callback(_ callback: NexMusicPlayerEventCallback?) {
    nexMusicPlayerOnMain {
        NexMusicAudioPlayer.shared.setEventCallback(callback)
    }
}

@_cdecl("nex_music_player_open")
public func nex_music_player_open(_ path: UnsafePointer<CChar>?, _ volume: Double) {
    guard let path else { return }
    let value = String(cString: path)
    let level = Float(volume)
    nexMusicPlayerOnMain {
        NexMusicAudioPlayer.shared.open(path: value, volume: level)
    }
}

@_cdecl("nex_music_player_play")
public func nex_music_player_play() {
    nexMusicPlayerOnMain {
        NexMusicAudioPlayer.shared.play()
    }
}

@_cdecl("nex_music_player_pause")
public func nex_music_player_pause() {
    nexMusicPlayerOnMain {
        NexMusicAudioPlayer.shared.pause()
    }
}

@_cdecl("nex_music_player_seek")
public func nex_music_player_seek(_ seconds: Double) {
    nexMusicPlayerOnMain {
        NexMusicAudioPlayer.shared.seek(to: seconds)
    }
}

@_cdecl("nex_music_player_set_volume")
public func nex_music_player_set_volume(_ volume: Double) {
    let level = Float(volume)
    nexMusicPlayerOnMain {
        NexMusicAudioPlayer.shared.setVolume(level)
    }
}

@_cdecl("nex_music_player_close")
public func nex_music_player_close() {
    nexMusicPlayerOnMain {
        NexMusicAudioPlayer.shared.close()
    }
}
