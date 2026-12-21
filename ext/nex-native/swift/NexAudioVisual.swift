// Real audio-driven motion and animated artwork for Now Playing.
//
// Audio bands: NSH's AudioPlayer exposes no spectrum, so the local file is
// decoded to 11 kHz mono PCM with ExtAudioFile (a one-time background
// analysis), then a 1024-point FFT at 30 fps extracts bass / low-mid / high
// energies (smoothed with attack/release envelopes) and caches them per
// track. The backdrop and artwork shaders read the band frame matching the
// current playback time, so movement is driven by the actual audio.
//
// Animated artwork: Apple Music serves looping motion artwork from its
// catalog; for a local library we play a sidecar `.mp4/.mov/.m4v` with the
// same stem (or cover.mp4/artwork.mp4) looped and muted via AVPlayerLooper.
// When there is no video, the cover is rendered by a Metal shader that
// drifts, tilts, sheens and breathes from the live audio bands instead of
// sitting as a static rectangle.

import Accelerate
import AppKit
import AudioToolbox
import AVFoundation
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import simd

// MARK: - Audio band analysis

final class NexAudioBands {
    static let shared = NexAudioBands()
    static let framesPerSecond: Double = 30

    private let lock = NSLock()
    private var cache: [String: [SIMD4<Float>]] = [:]
    private var pending: Set<String> = []
    private let queue = DispatchQueue(label: "com.nex.audio-bands", qos: .userInitiated)

    private init() {}

    /// Starts analysing `path` in the background once; later frames are read
    /// with `bands(for:at:)`.
    func request(_ path: String) {
        guard !path.isEmpty else { return }
        lock.lock()
        if cache[path] != nil || pending.contains(path) {
            lock.unlock()
            return
        }
        pending.insert(path)
        lock.unlock()
        queue.async {
            let result = NexAudioBands.analyze(path)
            self.lock.lock()
            self.cache[path] = result
            self.pending.remove(path)
            self.lock.unlock()
        }
    }

    func bands(for path: String, at time: Double) -> SIMD4<Float> {
        guard !path.isEmpty else { return .zero }
        lock.lock()
        let frames = cache[path]
        lock.unlock()
        guard let frames, !frames.isEmpty else { return .zero }
        let index = Int((max(0, time) * NexAudioBands.framesPerSecond).rounded(.down))
        if index < 0 { return .zero }
        if index >= frames.count { return frames[frames.count - 1] }
        return frames[index]
    }

    private static func percentile(_ values: [Float], _ fraction: Double) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * fraction)))
        return sorted[index]
    }

    private static func normalize(_ values: [Float]) -> [Float] {
        let peak = max(percentile(values, 0.985), values.max() ?? 0, 1e-7)
        var envelope: Float = 0
        var out = [Float](repeating: 0, count: values.count)
        for i in values.indices {
            let scaled = min(1, max(0, powf(values[i] / peak, 0.35)))
            let coeff: Float = scaled > envelope ? 0.55 : 0.14
            envelope += (scaled - envelope) * coeff
            out[i] = min(1, max(0, envelope))
        }
        return out
    }

    private static func sumRange(_ magnitudes: [Float], _ range: ClosedRange<Int>) -> Float {
        var sum: Float = 0
        var count = 0
        for index in range where index < magnitudes.count {
            sum += magnitudes[index]
            count += 1
        }
        return count > 0 ? sum / Float(count) : 0
    }

    private static func analyze(_ path: String) -> [SIMD4<Float>] {
        var fileRef: ExtAudioFileRef?
        let openStatus = ExtAudioFileOpenURL(URL(fileURLWithPath: path) as CFURL, &fileRef)
        guard openStatus == noErr, let fileRef else { return [] }
        defer { ExtAudioFileDispose(fileRef) }

        let sampleRate: Double = 11025
        var clientFormat = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileSetProperty(fileRef, kExtAudioFileProperty_ClientDataFormat, formatSize, &clientFormat) == noErr else {
            return []
        }

        var samples: [Float] = []
        let chunkFrames = 8192
        var chunk = [Float](repeating: 0, count: chunkFrames)
        let maxSamples = Int(sampleRate * 900)
        while samples.count < maxSamples {
            var frames = UInt32(chunkFrames)
            var status: OSStatus = noErr
            chunk.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(chunkFrames * MemoryLayout<Float>.size),
                        mData: raw.baseAddress
                    )
                )
                status = ExtAudioFileRead(fileRef, &frames, &list)
            }
            guard status == noErr, frames > 0 else { break }
            samples.append(contentsOf: chunk[0..<Int(frames)])
        }
        guard samples.count > 256 else { return [] }

        let hop = sampleRate / framesPerSecond
        let fftSize = 1024
        let logN = vDSP_Length(log2(Double(fftSize)))
        guard let setup = vDSP_create_fftsetup(logN, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }

        let totalFrames = min(20000, max(1, Int(Double(samples.count) / hop) + 1))
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        var windowed = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: fftSize / 2)
        var imag = [Float](repeating: 0, count: fftSize / 2)
        var magnitudes = [Float](repeating: 0, count: fftSize / 2)
        var bass = [Float](repeating: 0, count: totalFrames)
        var mid = [Float](repeating: 0, count: totalFrames)
        var high = [Float](repeating: 0, count: totalFrames)

        let binHz = sampleRate / Double(fftSize)
        let bassRange = max(1, Int(30 / binHz))...Int(160 / binHz)
        let midRange = Int(160 / binHz)...Int(700 / binHz)
        let highRange = Int(700 / binHz)...Int(3800 / binHz)

        for frame in 0..<totalFrames {
            let center = Int(Double(frame) * hop)
            let start = center - fftSize / 2
            for i in 0..<fftSize {
                let index = start + i
                windowed[i] = (index >= 0 && index < samples.count ? samples[index] : 0) * window[i]
            }
            windowed.withUnsafeBufferPointer { buffer -> Void in
                guard let base = buffer.baseAddress else { return }
                base.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { complex in
                    var split = DSPSplitComplex(realp: &real, imagp: &imag)
                    vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(fftSize / 2))
                    vDSP_fft_zrip(setup, &split, 1, logN, FFTDirection(FFT_FORWARD))
                }
            }
            var split = DSPSplitComplex(realp: &real, imagp: &imag)
            vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(fftSize / 2))
            magnitudes[0] = 0
            bass[frame] = sumRange(magnitudes, bassRange)
            mid[frame] = sumRange(magnitudes, midRange)
            high[frame] = sumRange(magnitudes, highRange)
        }

        let nb = normalize(bass)
        let nm = normalize(mid)
        let nh = normalize(high)
        var frames = [SIMD4<Float>]()
        frames.reserveCapacity(totalFrames)
        for i in 0..<totalFrames {
            let b = nb[i]
            let m = nm[i]
            let h = nh[i]
            frames.append(SIMD4<Float>(b, m, h, max(b, max(m, h))))
        }
        return frames
    }
}

// MARK: - Animated artwork (sidecar video + Metal shader cover)

private let nexCoverShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct CoverUniforms {
    float4 resolution; // w, h, time, playing
    float4 bands;      // bass, mid, high, level
    float4 accent;     // rgb, hasCover
    float4 mode;       // dark, 0, 0, 0
};

struct VOut {
    float4 position [[position]];
    float2 uv;
};

vertex VOut cover_vertex(uint vid [[vertex_id]]) {
    float2 pos = float2(float((vid << 1) & 2), float(vid & 2));
    VOut out;
    out.position = float4(pos * 2.0 - 1.0, 0.0, 1.0);
    out.uv = pos;
    return out;
}

fragment float4 cover_fragment(VOut in [[stage_in]],
                              texture2d<float> cover [[texture(0)]],
                              constant CoverUniforms& U [[buffer(0)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear, mip_filter::linear);
    // Metal NDC y is up while the uploaded texture row 0 is the image top.
    float2 uv = float2(in.uv.x, 1.0 - in.uv.y);
    float2 p = (uv - 0.5) * 2.0;
    float t = U.resolution.z;
    float playing = U.resolution.w;
    float bass = U.bands.x;
    float mid = U.bands.y;
    float high = U.bands.z;
    float energy = U.bands.w;
    float breathe = mix(0.45, 1.0, playing);

    // Slow Ken Burns drift + audio-driven breathing and a slight sway.
    float2 drift = float2(sin(t * 0.23), cos(t * 0.19)) * float2(0.018, 0.015) * breathe;
    float zoom = 1.06 + 0.045 * bass + 0.010 * sin(t * 0.7) * breathe;
    float2 q = p / zoom;
    q.x += sin(q.y * 1.6 + t * 0.7) * 0.016 * (0.30 + mid) * breathe;
    q.y += cos(q.x * 1.4 - t * 0.6) * 0.012 * (0.30 + mid) * breathe;
    float2 suv = q * 0.5 + 0.5 + drift;
    float lod = 0.20 + 0.85 * bass;
    float3 color = cover.sample(s, suv, level(lod)).rgb;

    // Moving light sheen, energised by the high band.
    float sweep = fract(t * 0.07 + 0.12);
    float sheen = exp(-pow((uv.x * 0.9 + uv.y * 0.55 - sweep * 1.65) * 4.2, 2.0));
    color += sheen * (0.045 + 0.20 * high) * float3(1.0, 0.97, 0.92);

    // Audio-reactive inner rim glow and vignette.
    float r = length(p);
    float rim = smoothstep(0.55, 1.30, r);
    color *= 1.0 - 0.26 * rim;
    float inner = smoothstep(1.20, 0.30, r);
    color += U.accent.rgb * inner * (0.06 + 0.26 * bass + 0.10 * energy) * 0.42;

    // Slight saturation pulse with the mids.
    float luma = dot(color, float3(0.299, 0.587, 0.114));
    color = mix(float3(luma), color, 1.05 + 0.07 * sin(t * 0.5) + 0.05 * mid);
    color = clamp(color, 0.0, 1.0);
    return float4(color, 1.0);
}
"""

private struct NexCoverUniforms {
    var resolution: SIMD4<Float>
    var bands: SIMD4<Float>
    var accent: SIMD4<Float>
    var mode: SIMD4<Float>
}

final class NexCoverRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState?
    private var sampler: MTLSamplerState?
    private var coverTexture: MTLTexture?
    private var coverKey = ""
    private var accent = SIMD3<Float>(0.18, 0.5, 0.96)
    private var trackPath = ""
    private var playing = false
    private var anchorPosition: Double = 0
    private var anchorTime: CFTimeInterval = CACurrentMediaTime()
    private var lastPosition: Double = -1
    private var lastPlaying = false
    private var dragging = false
    private var dragPausedAt: CFTimeInterval?
    private var dragPausedOffset: CFTimeInterval = 0
    private var frozenBands: SIMD4<Float>?
    private let startTime = CACurrentMediaTime()

    init(device: MTLDevice) {
        self.device = device
        self.queue = device.makeCommandQueue()!
        super.init()
        buildPipeline()
    }

    private func buildPipeline() {
        do {
            let library = try device.makeLibrary(source: nexCoverShaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "NexCover"
            descriptor.vertexFunction = library.makeFunction(name: "cover_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "cover_fragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            let samplerDescriptor = MTLSamplerDescriptor()
            samplerDescriptor.minFilter = .linear
            samplerDescriptor.magFilter = .linear
            samplerDescriptor.mipFilter = .linear
            samplerDescriptor.sAddressMode = .clampToEdge
            samplerDescriptor.tAddressMode = .clampToEdge
            sampler = device.makeSamplerState(descriptor: samplerDescriptor)
        } catch {
            print("NexCover Metal pipeline failed: \(error)")
            pipeline = nil
        }
    }

    func apply(cover: String?, accentHex: String, playing: Bool, position: Double, trackPath: String, dragging: Bool) {
        self.playing = playing
        self.trackPath = trackPath
        if let rgb = NexBackdropRenderer.parseHex(accentHex) { self.accent = rgb }
        let key = cover ?? ""
        if key != coverKey {
            coverKey = key
            coverTexture = nil
            if let cover, !cover.isEmpty, let image = NSImage(contentsOfFile: cover) {
                coverTexture = makeCoverTexture(image)
            }
        }
        let now = CACurrentMediaTime()
        if abs(position - lastPosition) > 0.0001 || playing != lastPlaying {
            anchorPosition = position
            anchorTime = now
            lastPosition = position
            lastPlaying = playing
        }
        if dragging != self.dragging {
            if dragging {
                // Hold the pulse at the pose the track was in when the drag
                // began; scrubbing must not retarget the audio bands.
                dragPausedAt = now
                frozenBands = NexAudioBands.shared.bands(for: self.trackPath, at: position)
            } else {
                if let pausedAt = dragPausedAt {
                    dragPausedOffset += now - pausedAt
                }
                dragPausedAt = nil
                frozenBands = nil
            }
            self.dragging = dragging
        }
        NexAudioBands.shared.request(trackPath)
    }

    private func makeCoverTexture(_ image: NSImage) -> MTLTexture? {
        let side = 768
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress, let ctx = CGContext(data: base, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space, bitmapInfo: info) else { return }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: side, height: side, mipmapped: true)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        bytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: base, bytesPerRow: side * 4)
            }
        }
        if let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
        }
        return texture
    }

    private func currentTime(_ now: CFTimeInterval) -> Double {
        if playing {
            return anchorPosition + max(0, now - anchorTime)
        }
        return anchorPosition
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor,
              let pipeline,
              let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let size = view.drawableSize
        let now = CACurrentMediaTime()
        let clock = dragPausedAt ?? now
        let time = currentTime(clock)
        let bands = dragging ? (frozenBands ?? .zero) : NexAudioBands.shared.bands(for: trackPath, at: time)
        var uniforms = NexCoverUniforms(
            resolution: SIMD4<Float>(Float(size.width), Float(size.height), Float(clock - startTime - dragPausedOffset), playing ? 1 : 0),
            bands: bands,
            accent: SIMD4<Float>(accent.x, accent.y, accent.z, coverTexture != nil ? 1 : 0),
            mode: SIMD4<Float>(1, 0, 0, 0)
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<NexCoverUniforms>.stride, index: 0)
        if let sampler { encoder.setFragmentSamplerState(sampler, index: 0) }
        encoder.setFragmentTexture(coverTexture ?? NexBackdropRenderer.blankTexture(device: device), index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

struct NexMetalCoverView: NSViewRepresentable {
    let cover: String?
    let accentHex: String
    let playing: Bool
    let position: Double
    let trackPath: String
    let corner: CGFloat
    let dragging: Bool

    final class Coordinator {
        var renderer: NexCoverRenderer?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        guard let device = view.device else { return view }
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.autoResizeDrawable = true
        view.layer?.cornerRadius = corner
        view.layer?.masksToBounds = true
        let renderer = NexCoverRenderer(device: device)
        renderer.apply(cover: cover, accentHex: accentHex, playing: playing, position: position, trackPath: trackPath, dragging: dragging)
        context.coordinator.renderer = renderer
        view.delegate = renderer
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        nsView.layer?.cornerRadius = corner
        nsView.layer?.masksToBounds = true
        context.coordinator.renderer?.apply(cover: cover, accentHex: accentHex, playing: playing, position: position, trackPath: trackPath, dragging: dragging)
    }
}

/// Finds looping animated artwork shipped beside a track: same-stem video
/// (`song.mov`) or cover.mp4 / artwork.mp4 in the track's folder.
func nexAnimatedArtworkURL(forTrackPath path: String) -> URL? {
    guard !path.isEmpty else { return nil }
    let url = URL(fileURLWithPath: path)
    let dir = url.deletingLastPathComponent()
    let stem = url.deletingPathExtension().lastPathComponent
    let names = [stem, "cover", "artwork"]
    let exts = ["mp4", "mov", "m4v"]
    for name in names {
        for ext in exts {
            let candidate = dir.appendingPathComponent(name + "." + ext)
            if candidate.path == path { continue }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.path),
                  let size = (attrs[.size] as? NSNumber)?.intValue, size > 1024 else { continue }
            return candidate
        }
    }
    return nil
}

struct NexArtworkVideoView: NSViewRepresentable {
    let url: URL

    final class Coordinator {
        var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
    }

    final class VideoView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = CALayer()
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.masksToBounds = true
            playerLayer.videoGravity = .resizeAspectFill
            layer?.addSublayer(playerLayer)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> VideoView {
        let view = VideoView(frame: .zero)
        let item = AVPlayerItem(url: url)
        let player = AVQueuePlayer()
        player.isMuted = true
        player.actionAtItemEnd = .none
        let looper = AVPlayerLooper(player: player, templateItem: item)
        view.playerLayer.player = player
        player.play()
        context.coordinator.player = player
        context.coordinator.looper = looper
        return view
    }

    func updateNSView(_ nsView: VideoView, context: Context) {
        if context.coordinator.player == nil {
            let item = AVPlayerItem(url: url)
            let player = AVQueuePlayer()
            player.isMuted = true
            player.actionAtItemEnd = .none
            let looper = AVPlayerLooper(player: player, templateItem: item)
            nsView.playerLayer.player = player
            player.play()
            context.coordinator.player = player
            context.coordinator.looper = looper
        }
    }
}

/// The Now Playing artwork: looping sidecar video when present, otherwise a
/// Metal shader cover that responds to the track's live audio bands.
struct NexNowPlayingCover: View {
    let track: NexTrack?
    let accentHex: String
    let accentForegroundHex: String
    let playing: Bool
    let position: Double
    let size: CGFloat
    let corner: CGFloat
    let dragging: Bool

    var body: some View {
        Group {
            if let path = track?.id, let video = nexAnimatedArtworkURL(forTrackPath: path) {
                NexArtworkVideoView(url: video)
            } else if let cover = track?.cover, !cover.isEmpty, FileManager.default.fileExists(atPath: cover) {
                NexMetalCoverView(cover: cover, accentHex: accentHex, playing: playing, position: position, trackPath: track?.id ?? "", corner: corner, dragging: dragging)
            } else {
                NexCoverArt(
                    title: track?.title ?? "Music",
                    size: size,
                    corner: corner,
                    accentHex: accentHex,
                    accentForegroundHex: accentForegroundHex,
                    cover: nil
                )
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }
}
