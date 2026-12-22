// GPU lyrics and dynamic backdrop for the full-window Now Playing view.
//
// LyricsBlossom renders its lyrics and backdrop on the GPU. The pieces
// recovered from its binary and the public reverse-engineering notes:
//
// - Vertical scrolling borrows AMLL's per-line spring + staggering: on a line
//   change each line gets the same target with a staggered delay (0.05 s per
//   line, decaying by 1/1.05 below the active line). The line-switch spring
//   itself follows LyricsBlossom: the gap between the incoming line's start
//   and the previous line's end (clamped to 0.2...0.75 s) maps to a period of
//   0.48...0.75 s and damping ratio 0.90...0.78 (mass 1), so a pause before a
//   line gives a subtle overshoot/rebound while tight lines stay almost
//   critically damped. Seeking
//   and interludes use stiffness 90, damping 15; the end of the song uses
//   stiffness 140, damping 22.
// - Non-active lines scale to 0.97 with a scale spring (mass 2, stiffness
//   100, damping 25) on the same stagger as the scroll, and every sung word
//   floats up 0.05 em with a CSS ease-out over max(1 s, word duration), as
//   in AMLL. Both are per-frame uniforms in the Metal pass.
// - Line switches also run through keyed transitions at 0.07 s / 0.084 s /
//   0.105 s / 0.21 s; the transition springs are response 0.35 s, damping
//   ratio 0.75 when opening (the new line) and response 0.49 s, damping
//   ratio 0.80 when closing (the old line).
// - Non-selected lines are not a single SwiftUI blur: a variable-radius
//   Gaussian is evaluated per pixel with a mip pyramid plus an ordered
//   luminance dither (the binary embeds `Renderer/VariableBlur/
//   noise-rgba8-32x32.png` and the Metal variable-blur pass).
// - The selected line's word sweep uses a feathered progression gradient
//   (40 pt feather, 5 pt glow radius, glow range 0.4...30, white), plus
//   word emphasis scaling 1.0...1.14 and a 2 pt syllable lift.
//
// Here every lyric row is rasterised once (CoreText -> r8Unorm texture
// with mip chain) and drawn by Metal: a transparent MTKView draws the
// blurred rows with the variable-blur shader and the active rows with the
// sweep/glow shader; springs are integrated at display-link rate. The
// backdrop is a separate Metal view that warps the cover in a flowing
// shader instead of showing a static blurred image.

import AppKit
import Combine
import CoreGraphics
import CoreText
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import simd

// MARK: - Spring

private struct NexMetalSpring {
    var value: Double = 0
    var velocity: Double = 0

    mutating func snap(_ target: Double) {
        value = target
        velocity = 0
    }

    /// Semi-implicit integrator for a unit-mass spring. `response` is the
    /// undamped period divided by two-pi (so stiffness = (2pi/response)^2
    /// as in the binary) and `dampingRatio` is zeta (damping = 2*zeta*omega).
    mutating func step(target: Double, response: Double, dampingRatio: Double, dt: Double) {
        guard dt > 0 else { return }
        let omega = 2 * Double.pi / max(0.02, response)
        let stiffness = omega * omega
        let damping = 2 * dampingRatio * omega
        var remaining = min(dt, 0.050)
        while remaining > 0.0001 {
            let h = min(remaining, 1.0 / 240.0)
            let acceleration = stiffness * (target - value) - damping * velocity
            velocity += acceleration * h
            value += velocity * h
            remaining -= h
        }
    }
}

/// A lyric line's position spring, using AMLL's closed-form `solveSpring`:
/// update is O(1), exact at any frame delta, and keeps velocity continuous
/// when the target or parameters change. A delayed target takes over once the
/// stagger delay has elapsed, exactly like AMLL's `Spring`.
private struct NexScrollSpring {
    private(set) var value: Double = 0
    private var target: Double = 0
    private var queuedTarget: Double?
    private var queuedDelay: Double = 0
    private var stiffness: Double = 90
    private var damping: Double = 15
    private var mass: Double = 0.9

    // Solver snapshot since the last target/parameter change.
    private var elapsed: Double = 0
    private var delta: Double = 0
    private var af: Double = 0
    private var leftover: Double = 0
    private var underdamped = false
    private var dfm: Double = 0
    private var dm: Double = 0
    private var leftoverUnder: Double = 0
    private var fixed = true

    mutating func snap(_ v: Double) {
        value = v
        target = v
        delta = 0
        elapsed = 0
        queuedTarget = nil
        queuedDelay = 0
        fixed = true
    }

    /// Moves the value and every pending target by `delta` without changing
    /// the solver state, so a layout reflow can carry the spring along
    /// smoothly instead of snapping it.
    mutating func shift(by delta: Double) {
        guard abs(delta) > 1e-9 else { return }
        value += delta
        target += delta
        if let pending = queuedTarget {
            queuedTarget = pending + delta
        }
    }

    mutating func setParams(stiffness: Double, damping: Double, mass: Double) {
        if abs(stiffness - self.stiffness) < 1e-9,
           abs(damping - self.damping) < 1e-9,
           abs(mass - self.mass) < 1e-9 { return }
        let currentVelocity = velocity()
        self.stiffness = stiffness
        self.damping = damping
        self.mass = mass
        resetSolver(velocity: currentVelocity)
    }

    mutating func setTarget(_ newTarget: Double, delay: Double) {
        if delay <= 0 {
            queuedTarget = nil
            if abs(target - newTarget) < 0.001 { return }
            let currentVelocity = velocity()
            target = newTarget
            resetSolver(velocity: currentVelocity)
        } else {
            if let pending = queuedTarget, abs(pending - newTarget) < 0.001 { return }
            queuedTarget = newTarget
            queuedDelay = delay
        }
    }

    private mutating func resetSolver(velocity v: Double) {
        delta = target - value
        elapsed = 0
        fixed = false
        let zeta = damping / (2 * sqrt(stiffness * mass))
        if zeta >= 1 {
            // AMLL treats zeta >= 1 (and `soft`) with the critical formula.
            underdamped = false
            af = -sqrt(stiffness / mass)
            leftover = -af * delta - v
        } else {
            underdamped = true
            let dampingFrequency = sqrt(max(0, 4 * mass * stiffness - damping * damping))
            leftoverUnder = (damping * delta - 2 * mass * v) / dampingFrequency
            dfm = 0.5 * dampingFrequency / mass
            dm = -0.5 * damping / mass
        }
    }

    private func velocity() -> Double {
        if fixed { return 0 }
        let t = elapsed
        if !underdamped {
            return -(leftover + (delta + t * leftover) * af) * exp(af * t)
        }
        let c = cos(dfm * t)
        let s = sin(dfm * t)
        let a = c * delta + s * leftoverUnder
        let da = dfm * (-s * delta + c * leftoverUnder)
        return -(da + a * dm) * exp(dm * t)
    }

    mutating func step(dt: Double) {
        guard dt > 0 else { return }
        if !fixed {
            elapsed += dt
            let t = elapsed
            if !underdamped {
                value = target - (delta + t * leftover) * exp(af * t)
            } else {
                value = target - (cos(t * dfm) * delta + sin(t * dfm) * leftoverUnder) * exp(t * dm)
            }
        }
        if let pending = queuedTarget {
            queuedDelay -= dt
            if queuedDelay <= 0 {
                queuedTarget = nil
                let currentVelocity = velocity()
                target = pending
                resetSolver(velocity: currentVelocity)
            }
        }
    }
}

// MARK: - Shaders (compiled at runtime)

private let nexLyricsShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct RowUniforms {
    float4 frame;     // x, y, w, h (pixels, top-left origin)
    float4 texInfo;   // texW, texH, mode (0 sweep, 1 blur/plain), opacity
    float4 sweep;     // fillX, featherHalf, glowRadius, glowStrength
    float4 blur;      // lod, sigmaPx, tintAlpha, unused
    float4 viewport;  // viewW, viewH, fadeTop, fadeBottom (fractions)
    float4 transform; // scaleX, liftY, scaleZ, offsetX
    float4 emphasis;  // glowRadiusPx, glowAlpha, 0, 0
};

struct VOut {
    float4 position [[position]];
    float2 uv;
    float2 px;
};

vertex VOut lyric_vertex(uint vid [[vertex_id]], constant RowUniforms& U [[buffer(0)]]) {
    float2 corner = float2(float(vid & 1), float((vid >> 1) & 1));
    float2 center = U.frame.xy + U.frame.zw * 0.5 + float2(U.transform.w, -U.transform.y);
    float2 local = (corner - 0.5) * U.frame.zw * float2(U.transform.x, U.transform.z);
    float2 px = center + local;
    VOut out;
    out.position = float4(px.x / U.viewport.x * 2.0 - 1.0,
                          1.0 - px.y / U.viewport.y * 2.0,
                          0.0, 1.0);
    out.uv = corner;
    out.px = px;
    return out;
}

static inline float nex_hash(float2 p) {
    return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453);
}

fragment float4 lyric_fragment(VOut in [[stage_in]],
                              texture2d<float> glyph [[texture(0)]],
                              constant RowUniforms& U [[buffer(0)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear, mip_filter::linear);
    float mode = U.texInfo.z;
    float opacity = U.texInfo.w;
    float hdrGain = 1.0;
    float alpha = 0.0;

    if (mode > 0.5) {
        // Variable blur: mip pyramid + 8-tap Gaussian at the per-row sigma,
        // dithered to remove banding in the soft falloff.
        float lod = U.blur.x;
        float sigma = U.blur.y;
        float coverage = 0.0;
        if (sigma <= 0.15) {
            coverage = glyph.sample(s, in.uv).r;
        } else {
            float2 texel = float2(1.0 / max(1.0, U.texInfo.x), 1.0 / max(1.0, U.texInfo.y));
            float2 d = texel * sigma;
            coverage = glyph.sample(s, in.uv, level(lod)).r * 0.30;
            const float2 offs[8] = {
                float2(1.0, 0.0), float2(-1.0, 0.0), float2(0.0, 1.0), float2(0.0, -1.0),
                float2(0.7071, 0.7071), float2(-0.7071, 0.7071),
                float2(0.7071, -0.7071), float2(-0.7071, -0.7071)
            };
            for (int i = 0; i < 8; ++i) {
                coverage += glyph.sample(s, in.uv + offs[i] * d * 0.9, level(lod)).r * 0.0875;
            }
            float noise = (nex_hash(in.px) - 0.5) * (1.6 / 255.0);
            coverage = max(0.0, coverage + noise * smoothstep(0.0, 0.08, coverage));
        }
        alpha = coverage * opacity * U.blur.z;
    } else {
        // Active line: swept progression gradient with head glow. Pixels
        // left of the head are fully lit, pixels right stay at the
        // upcoming-word alpha (0.44), with a smooth feather of
        // lineProgressionGradientFeather around the head.
        float coverage = glyph.sample(s, in.uv).r;
        float x = in.uv.x * U.texInfo.x;
        float fillX = U.sweep.x;
        float halfF = max(0.001, U.sweep.y);
        float reveal = clamp((fillX + halfF - x) / (2.0 * halfF), 0.0, 1.0);
        reveal = reveal * reveal * (3.0 - 2.0 * reveal);
        float bright = mix(0.44, 1.0, reveal);
        float blurred = glyph.sample(s, in.uv, level(2.5)).r;
        float head = exp(-pow((x - fillX) / max(1.0, U.sweep.z), 2.0));
        // Sustained-word glow: pre-blur the glyph through its mip pyramid and
        // combine 9 taps for a continuous, diffuse CSS text-shadow style halo
        // instead of sparse point samples that read as blocks.
        float empGlow = 0.0;
        float empRadiusTex = U.emphasis.x * (U.texInfo.x / max(1.0, U.frame.z));
        if (empRadiusTex > 0.5 && U.emphasis.y > 0.001) {
            float2 texel = float2(1.0 / max(1.0, U.texInfo.x), 1.0 / max(1.0, U.texInfo.y));
            float lod = log2(max(1.0, empRadiusTex * 1.15));
            float spread = empRadiusTex * 0.45;
            float total = 0.0;
            for (int j = -1; j <= 1; ++j) {
                for (int i = -1; i <= 1; ++i) {
                    float w = exp(-0.5 * float(i * i + j * j));
                    float2 off = float2(float(i), float(j)) * spread * texel;
                    empGlow += glyph.sample(s, in.uv + off, level(lod)).r * w;
                    total += w;
                }
            }
            empGlow /= total;
        }
        float glow = blurred * (0.16 * reveal + 0.9 * U.sweep.w * head) + empGlow * U.emphasis.y;
        alpha = min(1.0, coverage * bright + glow) * opacity * U.blur.z;
        // EDR / HDR coloring in linear light: scale towards the display's
        // current peak EDR headroom (`emphasis.z`), so the sung words and
        // sustained-word halo reach the panel's peak brightness while unsung
        // words stay SDR.
        float hdrAmount = clamp(reveal + empGlow * U.emphasis.y * 0.5, 0.0, 1.0);
        hdrGain = 1.0 + hdrAmount * max(0.0, U.emphasis.z - 1.0) * 0.7;
    }

    float vh = U.viewport.y;
    float fadeTop = smoothstep(0.0, U.viewport.z * vh, in.px.y);
    float fadeBottom = 1.0 - smoothstep(U.viewport.w * vh, vh, in.px.y);
    alpha *= fadeTop * fadeBottom;

    if (alpha <= 0.0005) discard_fragment();
    // Premultiplied white in the extended-linear sRGB drawable: keeping the
    // coverage alpha and premultiplying the (possibly HDR-boosted) white
    // colour renders SDR lines exactly like the previous sRGB drawable, and
    // only the active line's sung words (hdrGain > 1) exceed SDR white.
    return float4(float3(alpha * hdrGain), alpha);
}

struct HoverUniforms {
    float4 rect;   // x, y, w, h (pixels, top-left origin)
    float4 params; // corner radius, alpha, viewportW, viewportH
};

struct HoverVOut {
    float4 position [[position]];
    float2 local;
};

vertex HoverVOut hover_vertex(uint vid [[vertex_id]], constant HoverUniforms& U [[buffer(0)]]) {
    float2 corner = float2(float(vid & 1), float((vid >> 1) & 1));
    float2 px = U.rect.xy + corner * U.rect.zw;
    HoverVOut out;
    out.position = float4(px.x / U.params.z * 2.0 - 1.0,
                          1.0 - px.y / U.params.w * 2.0,
                          0.0, 1.0);
    out.local = corner * U.rect.zw;
    return out;
}

fragment float4 hover_fragment(HoverVOut in [[stage_in]], constant HoverUniforms& U [[buffer(0)]]) {
    float2 halfSize = U.rect.zw * 0.5;
    float r = clamp(U.params.x, 0.0, min(halfSize.x, halfSize.y));
    float2 q = abs(in.local - halfSize) - (halfSize - float2(r));
    float dist = length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - r;
    float aa = max(fwidth(dist), 1.0);
    float mask = 1.0 - smoothstep(-aa, aa, dist);
    float alpha = U.params.y * mask;
    if (alpha <= 0.0005) discard_fragment();
    // Premultiplied translucent white, matching AMLL's #fff1 hover tint.
    return float4(float3(alpha), alpha);
}
"""

private let nexBackdropShaderSource = """
#include <metal_stdlib>
using namespace metal;

// Port of AMLL's MeshGradientRenderer background (mesh-renderer):
// a 32x32 graded + blurred cover is warped through a bicubic Hermite
// mesh, then slowly rotated/zoomed with the low-frequency volume pulse.

struct BackdropUniforms {
    float4 params;  // u_volume (lowFreq/5), u_alpha, sin(angle), cos(angle)
    float4 extra;   // aspect, 0, 0, 0
};

struct VOut {
    float4 position [[position]];
    float2 uv;
};

struct MeshVertex {
    float2 pos;
    float2 uv;
};

vertex VOut backdrop_vertex(uint vid [[vertex_id]],
                            device const MeshVertex* verts [[buffer(0)]],
                            constant BackdropUniforms& U [[buffer(1)]]) {
    MeshVertex v = verts[vid];
    float2 pos = v.pos;
    float aspect = U.extra.x;
    if (aspect > 1.0) pos.y *= aspect; else pos.x /= aspect;
    VOut out;
    out.position = float4(pos, 0.0, 1.0);
    out.uv = v.uv;
    return out;
}

float gradientNoise(float2 uv) {
    return fract(52.9829189 * fract(dot(uv, float2(0.06711056, 0.00583715))));
}

fragment float4 backdrop_fragment(VOut in [[stage_in]],
                                  texture2d<float> cover [[texture(0)]],
                                  constant BackdropUniforms& U [[buffer(0)]]) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float volume = U.params.x;
    float alpha = U.params.y;
    float volumeEffect = volume * 2.0;
    float dither = (1.0 / 255.0) * gradientNoise(in.position.xy) - (0.5 / 255.0);

    // Rotate the mesh UVs around the texture center and zoom in with the
    // low-frequency volume pulse. The fit factor keeps the rotated UVs
    // inside [0,1] so sampling never folds over a mirrored-repeat seam
    // (those folds showed up as hard crease lines in the backdrop).
    float2 centeredUV = in.uv - float2(0.5);
    float2 rotatedUV = float2(
        U.params.w * centeredUV.x - U.params.z * centeredUV.y,
        U.params.z * centeredUV.x + U.params.w * centeredUV.y
    );
    float fit = 0.70;
    float2 finalUV = rotatedUV * (fit * max(0.001, 1.0 - volumeEffect)) + float2(0.5);
    float4 result = cover.sample(s, finalUV);
    float alphaVolumeFactor = alpha * max(0.5, 1.0 - volume * 0.5);
    result.rgb *= alphaVolumeFactor;
    result.rgb += float3(dither);
    float dist = distance(in.uv, float2(0.5));
    float vignette = smoothstep(0.8, 0.3, dist);
    float mask = 0.6 + vignette * 0.4;
    result.rgb *= mask;
    return float4(result.rgb, 1.0);
}
"""

// MARK: - Row layout

private struct NexRowUniforms {
    var frame: SIMD4<Float>
    var texInfo: SIMD4<Float>
    var sweep: SIMD4<Float>
    var blur: SIMD4<Float>
    var viewport: SIMD4<Float>
    var transform: SIMD4<Float>
    var emphasis: SIMD4<Float>
}

private struct NexHoverUniforms {
    var rect: SIMD4<Float>
    var params: SIMD4<Float>
}

/// AMLL's emphasized (sustained) word animation state, one per character.
private struct NexEmphasis: Equatable {
    let charIndex: Int
    let charCount: Int
    /// Word duration in seconds (`max(1 s, word duration)`, ×1.2 for the last word).
    let duration: Double
    let amount: Double
    let blur: Double
}

private struct NexWordQuad {
    let texture: MTLTexture
    let texW: Float
    let texH: Float
    let padTex: Float
    let x: Float
    let y: Float
    let w: Float
    let h: Float
    let layoutStartX: Float
    let layoutEndX: Float
    let start: Double
    let end: Double
    let isTranslation: Bool
    let emphasis: NexEmphasis?
}

private struct NexRowSpan {
    let range: Range<Int>
}

private struct NexRenderBlock {
    let lineIndex: Int
    let topY: Float
    let height: Float
    let anchorY: Float
    let mainRows: [NexRowSpan]
    let transRange: Range<Int>
    let bgRows: [NexRowSpan]
    let bgSubRange: Range<Int>
    let bgTopY: Float
    let bgGroupHeight: Float
    let bgIsFirst: Bool
}

private struct NexLyricsLayout {
    let blocks: [NexRenderBlock]
    let quads: [NexWordQuad]
    let timed: Bool
    let scale: Float
    let rasterScale: Float
    let sidePad: Float
    let width: Float
    let lineCount: Int
    /// Line whose background-vocal height is currently reserved in the flow.
    let expandedBackgroundLine: Int?
}

// MARK: - Interlude dots (AMLL)

private struct NexInterlude {
    let start: Double
    let end: Double
    let anchorLineIndex: Int
}

private struct NexInterludeDotSnapshot {
    var dot0: Double = 0
    var dot1: Double = 0
    var dot2: Double = 0
    var scale: Double = 1
    var opacity: Double = 0
}

/// Port of AMLL's `InterludeDotsBase`: three breathing dots shown during the
/// intro and instrumental gaps (>= 7 s) between lyric lines.
private final class NexInterludeDotsAnimator {
    private enum Phase {
        case idle, performing, fading
    }

    private static let dot3TrailingMs = 750.0
    private static let exitPhase1Ms = 750.0
    private static let exitPhase2Ms = 250.0
    private static let exitTotalMs = 1000.0
    private static let exitFadeMs = 250.0
    private static let dismissFadeMs = 150.0
    private static let enterHoldMs = 500.0
    private static let enterFadeMs = 180.0
    private static let dotEnterFadeMs = 750.0
    private static let dotEnterStaggerMs = 80.0
    private static let dotEnterTotalMs = 910.0
    private static let breatheBasePeriodMs = 4000.0
    private static let fallbackHoldThresholdMs = 3000.0
    private static let breatheMaxScale = 1.25
    private static let breatheMinScale = 0.4
    private static let dotInactiveOpacity = 0.2
    private static let dotActiveOpacity = 0.9

    private var phase: Phase = .idle
    private var startTime = 0.0
    private var endTime = 0.0
    private var anchorTime = 0.0
    private var delayEndMs = 0.0
    private var bodyEndMs = 0.0
    private var totalEndMs = 0.0
    private var breatheMode = true
    private var breathePeriodMs = 4000.0
    private var segmentMs = 0.0
    private var dot3DurationMs = 0.0
    private var dot3Target = 0.0
    private var fadeElapsedMs = 0.0
    private var fadeInitialOpacity = 0.0
    private var fadeScale = 1.0
    private var fadeDots: (Double, Double, Double) = (0, 0, 0)
    private var lastTime: Double?
    private var lastSnapshot = NexInterludeDotSnapshot()

    func reset() {
        phase = .idle
        lastTime = nil
        lastSnapshot = NexInterludeDotSnapshot()
    }

    func update(
        active: NexInterlude?,
        time: Double,
        dt: Double,
        playing: Bool,
        forceReset: Bool
    ) -> NexInterludeDotSnapshot? {
        if phase == .fading {
            if !playing {
                reset()
                return nil
            }
            fadeElapsedMs += dt * 1000
            let progress = Self.clamp01(fadeElapsedMs / Self.dismissFadeMs)
            if progress >= 1 {
                reset()
                return nil
            }
            let opacity = fadeInitialOpacity * (1 - Self.exitFadeEasing(progress))
            return NexInterludeDotSnapshot(
                dot0: fadeDots.0,
                dot1: fadeDots.1,
                dot2: fadeDots.2,
                scale: fadeScale,
                opacity: opacity
            )
        }

        let prevTime = lastTime ?? time
        let jumpedBack = time < prevTime - 0.4
        lastTime = time

        guard let interlude = active else {
            reset()
            return nil
        }

        let same = phase == .performing
            && abs(interlude.start - startTime) < 0.001
            && abs(interlude.end - endTime) < 0.001
        if forceReset || jumpedBack || !same {
            configure(interlude, time: time, forceReset: forceReset || jumpedBack, playing: playing)
        }
        guard phase == .performing else { return nil }
        let elapsedMs = max(0, (time - anchorTime) * 1000)
        return resolve(elapsedMs: elapsedMs)
    }

    private func configure(_ interlude: NexInterlude, time: Double, forceReset: Bool, playing: Bool) {
        phase = .idle
        startTime = interlude.start
        endTime = interlude.end
        if forceReset {
            // Seeked while playing waits out the enter hold; while paused,
            // start past the enter fade so the dots are visible at once.
            anchorTime = playing
                ? time
                : time - (Self.enterHoldMs + Self.dotEnterTotalMs + 40) / 1000
        } else {
            anchorTime = interlude.start
        }
        delayEndMs = forceReset ? Self.enterHoldMs : (interlude.anchorLineIndex == -1 ? 0 : Self.enterHoldMs)
        let remainingMs = max(0, (interlude.end - anchorTime) * 1000)
        let bodyMs = remainingMs - delayEndMs - Self.exitTotalMs
        lastSnapshot = NexInterludeDotSnapshot()
        if bodyMs < Self.dotEnterTotalMs {
            return
        }
        bodyEndMs = delayEndMs + bodyMs
        totalEndMs = bodyEndMs + Self.exitTotalMs
        if bodyMs < Self.fallbackHoldThresholdMs {
            breatheMode = false
            dot3Target = 1
        } else {
            breatheMode = true
            let cycles = max(1, floor(bodyMs / Self.breatheBasePeriodMs))
            breathePeriodMs = bodyMs / cycles
            segmentMs = ((bodyMs + Self.dot3TrailingMs) / 3).rounded()
            dot3DurationMs = bodyMs - segmentMs * 2
            dot3Target = dot3DurationMs / segmentMs
        }
        phase = .performing
    }

    private func resolve(elapsedMs: Double) -> NexInterludeDotSnapshot? {
        if elapsedMs >= totalEndMs {
            reset()
            return nil
        }
        if elapsedMs < delayEndMs {
            lastSnapshot = NexInterludeDotSnapshot(dot0: 0, dot1: 0, dot2: 0, scale: 1, opacity: 0)
            return lastSnapshot
        }
        let internalMs = elapsedMs - delayEndMs

        if elapsedMs >= bodyEndMs {
            let exitMs = elapsedMs - bodyEndMs
            let fadeT = Self.clamp01((exitMs - (Self.exitTotalMs - Self.exitFadeMs)) / Self.exitFadeMs)
            let opacity = Self.enterOpacity(internalMs) * (1 - Self.exitFadeEasing(fadeT))
            let scale: Double
            if exitMs < Self.exitPhase1Ms {
                scale = 1 + Self.exitPhase1Easing(Self.clamp01(exitMs / Self.exitPhase1Ms)) * (Self.breatheMaxScale - 1)
            } else {
                let t = Self.clamp01((exitMs - Self.exitPhase1Ms) / Self.exitPhase2Ms)
                scale = Self.breatheMaxScale - Self.exitPhase2Easing(t) * (Self.breatheMaxScale - Self.breatheMinScale)
            }
            let trailing = Self.clamp01(exitMs / Self.dot3TrailingMs)
            lastSnapshot = NexInterludeDotSnapshot(
                dot0: Self.dotOpacity(1) * Self.dotEnterAlpha(0, internalMs),
                dot1: Self.dotOpacity(1) * Self.dotEnterAlpha(1, internalMs),
                dot2: Self.dotOpacity(dot3Target + (1 - dot3Target) * trailing) * Self.dotEnterAlpha(2, internalMs),
                scale: scale,
                opacity: opacity
            )
            return lastSnapshot
        }

        let opacity = Self.enterOpacity(internalMs)
        if !breatheMode {
            lastSnapshot = NexInterludeDotSnapshot(
                dot0: Self.dotOpacity(1) * Self.dotEnterAlpha(0, internalMs),
                dot1: Self.dotOpacity(1) * Self.dotEnterAlpha(1, internalMs),
                dot2: Self.dotOpacity(1) * Self.dotEnterAlpha(2, internalMs),
                scale: 1,
                opacity: opacity
            )
            return lastSnapshot
        }

        let cycleT = internalMs.truncatingRemainder(dividingBy: breathePeriodMs) / breathePeriodMs
        let progress = Self.breathingProgress(cycleT)
        let scale = progress <= 0.5
            ? 1 + (progress / 0.5) * (Self.breatheMaxScale - 1)
            : Self.breatheMaxScale - ((progress - 0.5) / 0.5) * (Self.breatheMaxScale - 1)
        let f0 = Self.dotFraction(0, segmentMs, internalMs, 1)
        let f1 = Self.dotFraction(segmentMs, segmentMs, internalMs, 1)
        let f2 = Self.dotFraction(segmentMs * 2, dot3DurationMs, internalMs, dot3Target)
        lastSnapshot = NexInterludeDotSnapshot(
            dot0: Self.dotOpacity(f0) * Self.dotEnterAlpha(0, internalMs),
            dot1: Self.dotOpacity(f1) * Self.dotEnterAlpha(1, internalMs),
            dot2: Self.dotOpacity(f2) * Self.dotEnterAlpha(2, internalMs),
            scale: scale,
            opacity: opacity
        )
        return lastSnapshot
    }

    private static func clamp01(_ v: Double) -> Double { min(1, max(0, v)) }

    private static func bezier(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double) -> Double {
        let target = clamp01(x)
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<16 {
            let mid = (lo + hi) * 0.5
            let bx = 3 * (1 - mid) * (1 - mid) * mid * x1 + 3 * (1 - mid) * mid * mid * x2 + mid * mid * mid
            if bx < target { lo = mid } else { hi = mid }
        }
        let t = (lo + hi) * 0.5
        return 3 * (1 - t) * (1 - t) * t * y1 + 3 * (1 - t) * t * t * y2 + t * t * t
    }

    private static func lightingEasing(_ x: Double) -> Double { bezier(0.56, 0.01, 0.45, 1, x) }
    private static func enterFadeEasing(_ x: Double) -> Double { bezier(0.59, 0.02, 0.07, 1, x) }
    private static func exitPhase1Easing(_ x: Double) -> Double { bezier(0.14, 0.06, 0.25, 1, x) }
    private static func exitPhase2Easing(_ x: Double) -> Double { bezier(0.29, 0.03, 1, 0.38, x) }
    private static func exitFadeEasing(_ x: Double) -> Double { bezier(0.43, 0.08, 0.83, 0.31, x) }

    private static func breathingProgress(_ t: Double) -> Double {
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        let angle = 4.0 * Double.pi * t
        let s = sin(angle)
        let c = cos(angle)
        return t - 0.084 * s + 0.008 * (1 - c) + 0.0046 * s * (c - s)
    }

    private static func dotOpacity(_ fraction: Double) -> Double {
        dotInactiveOpacity + (dotActiveOpacity - dotInactiveOpacity) * clamp01(fraction)
    }

    private static func enterOpacity(_ internalMs: Double) -> Double {
        enterFadeEasing(clamp01(internalMs / enterFadeMs))
    }

    private static func dotEnterAlpha(_ index: Int, _ internalMs: Double) -> Double {
        let t = clamp01((internalMs - Double(index) * dotEnterStaggerMs) / dotEnterFadeMs)
        return t * t
    }

    private static func dotFraction(_ startDelay: Double, _ duration: Double, _ internalMs: Double, _ target: Double) -> Double {
        if internalMs <= startDelay { return 0 }
        let localT = (internalMs - startDelay) / max(0.001, duration)
        return lightingEasing(clamp01(localT)) * target
    }
}

private func nexMetalMeasure(_ text: String, font: NSFont) -> (CGFloat, CTLine) {
    let color = CGColor(gray: 1, alpha: 1)
    let attr = NSAttributedString(string: text, attributes: [
        .font: font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    ])
    let line = CTLineCreateWithAttributedString(attr)
    let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    return (width, line)
}

private func nexMetalTokenize(_ text: String) -> [String] {
    var tokens: [String] = []
    var latin = ""
    func flush() {
        if !latin.isEmpty { tokens.append(latin); latin = "" }
    }
    for ch in text {
        if ch.isWhitespace {
            flush()
            continue
        }
        if let scalar = ch.unicodeScalars.first, (0x3040...0x30FF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value) || (0xAC00...0xD7AF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value) {
            flush()
            tokens.append(String(ch))
        } else {
            latin.append(ch)
        }
    }
    flush()
    return tokens
}

private func nexMetalJoinTokens(_ text: String) -> [String] {
    let raw = nexMetalTokenize(text)
    var out: [String] = []
    for (i, token) in raw.enumerated() {
        let next = i + 1 < raw.count ? raw[i + 1] : nil
        if let last = token.last, let scalar = last.unicodeScalars.first,
           (0x3000...0x303F).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value) {
            out.append(token)
        } else if let next, let first = next.first, ",.!?;:%)]}>，。！？、；：".contains(first) {
            out.append(token)
        } else if next != nil, let last = token.last, !last.isASCII {
            out.append(token)
        } else {
            out.append(next != nil ? token + " " : token)
        }
    }
    return out
}

private func nexSmoothStep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
    let t = min(1, max(0, (x - edge0) / max(0.0001, edge1 - edge0)))
    return t * t * (3 - 2 * t)
}

/// Lyrics scale with the window past this reference content area (points);
/// below it they keep their original size as the minimum.
private let nexLyricsBaseWidth: Float = 600
private let nexLyricsBaseHeight: Float = 700
private let nexLyricsMaxZoom: Float = 2.5

/// Extended-range drawable for the lyrics overlay: values above 1.0 (the
/// active sweep's HDR highlight) are shown as EDR on displays with headroom
/// and clamped to SDR white elsewhere.
private let nexLyricsPixelFormat: MTLPixelFormat = .rgba16Float

/// How many seconds before a line ends the scroll aims at the next line
/// (also drives the background-vocal expansion and sweep rush).
private let nexLyricsScrollLookAhead: Double = 0.8

/// How long before the early scroll starts the outgoing line's remaining
/// sweep highlight is rushed to its end.
private let nexLyricsSweepRushLead: Double = 0.2

final class NexLyricsRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState?
    private var hoverPipeline: MTLRenderPipelineState?

    private var lines: [NexLyricLine] = []
    private var playing = false
    private var buffering = false
    private var duration: Double = 0
    private var draggingSeek = false
    private var seekDraft: Double = 0
    private var anchorPosition: Double = 0
    private var anchorTime: CFTimeInterval = CACurrentMediaTime()
    private var lastModelPosition: Double = -1
    private var lastModelPlaying = false
    private var lastTrackKey = ""

    private var needsLayout = true
    private var resetLayoutMotion = true
    private var layout: NexLyricsLayout?
    private var layoutWidth: Float = 0
    private var layoutScale: Float = 0
    private var lastRelayoutAt: CFTimeInterval = 0
    private let glyphCache = NexGlyphCache()

    private var activeMix: [NexMetalSpring] = []
    private var bgAlpha: [NexMetalSpring] = []
    private var blockOpacity: [NexMetalSpring] = []
    private var blockBlur: [NexMetalSpring] = []
    private var hoverAlpha: [NexMetalSpring] = []
    /// Residual per-line vertical offset while a translation toggle reflows
    /// the layout; each decays to zero with a spring so lines slide to their
    /// new heights instead of jumping.
    private var reflowOffset: [NexMetalSpring] = []

    // Each lyric line has its own scroll and scale spring (AMLL's player). On
    // a line change every line gets the same targets, but with a staggered
    // delay, so the lines spring into place one after another.
    private var lineScroll: [NexScrollSpring] = []
    private var lineScale: [NexScrollSpring] = []
    private var lineScrollInitialized = false
    private var lastActiveIndex = -2
    /// Line the scroll is aiming at; runs ahead of the active line so the
    /// next line arrives in place before its highlight begins.
    private var lastScrollIndex = -2
    /// 0...1 progress of rushing the outgoing line's remaining sweep to its
    /// end before the scroll is allowed to move on.
    private var sweepRush: [Double] = []
    private var lastScrollTarget: Double = .nan
    private var lastScalePlaying = false
    private var scrollStiffness: Double = 90
    private var scrollDamping: Double = 15
    private var lastFrameTime: CFTimeInterval = 0
    /// Presentation timestamp of the display-link frame being drawn, so the
    /// animation advances by the display's cadence rather than callback jitter.
    var frameTime: CFTimeInterval = 0

    /// Called when the user clicks a lyric line to seek to its start time.
    var onSeek: ((Double) -> Void)?
    /// Called with the raw scroll delta (positive when the lyrics move down,
    /// towards earlier lines) so the host view can react to scroll direction.
    var onUserScroll: ((Double) -> Void)?

    /// Fraction of the full window height that sits above the lyrics view
    /// (the compact layout's header row). The active line is positioned at
    /// 40% of the full window height, so the focal point shifts up by this
    /// amount inside the view.
    var topInsetFraction: Float = 0

    /// Top fade height as a fraction of the view height.
    var topFadeFraction: Float = 0.09

    /// Y (in view pixels) where the active line sits: 40% of the full window
    /// height, accounting for a header row above the view.
    private func focalY(for height: Float) -> Float {
        let f = min(0.45, max(0, topInsetFraction))
        return height * max(0.05, (0.40 - f) / max(0.01, 1 - f))
    }

    /// Whether translation/romanization lines are drawn (and laid out).
    var showTranslations = true
    /// Whether the current layout was built with translations included.
    private var layoutShowTranslations = true

    // Manual scroll, following AMLL's ScrollInteractionEngine: wheel/trackpad
    // input offsets the list from the auto-follow position and suspends
    // auto-alignment; once scrolling has stopped for a moment and the active
    // line changes, the lyrics spring back to follow playback again.
    private var userScrollOffset: Double = 0
    private var userScrollSuspended = false
    private var userScrollInteracting = false
    private var userScrollAnchorIndex: Int = -1
    private var userScrollFrozenBase: Double?
    private var lastUserInputAt: CFTimeInterval = 0
    private var lastUserScrollEndAt: CFTimeInterval = 0
    private var lastBackingScale: Float = 2

    // Pointer hover: removes blur while over the lyrics and tints the hovered
    // line with a rounded grey background, like AMLL's player CSS.
    private var hoverPoint: CGPoint?
    private var hoveredBlockIndex: Int = -1

    // A click on a lyric line seeks there; once the new time reaches the
    // player, the list animates smoothly to that line (no step-by-step
    // cascade and no snapping).
    private var pendingClickLineIndex: Int = -1
    private var pendingClickFromIndex: Int = -1
    private var pendingClickTargetTime: Double = 0
    private var pendingClickDeadline: CFTimeInterval = 0
    private var pendingClickAnimation = false

    // Interlude dots (intro / instrumental gaps >= 7 s), ported from AMLL.
    private var interludes: [NexInterlude] = []
    private let interludeDots = NexInterludeDotsAnimator()
    private var interludeShift = NexScrollSpring()
    private var interludeShiftInitialized = false
    private var interludeLayoutAnchor: Int = -2
    private var interludeForceReset = true
    private var wasInInterlude = false

    private let scrollMass: Double = 0.9
    private let scaleMass: Double = 2
    private let scaleStiffness: Double = 100
    private let scaleDamping: Double = 25
    private let staggerBaseDelay: Double = 0.05
    private let staggerDecay: Double = 1.0 / 1.05
    private let transitionResponse = 0.52
    private let transitionDamping = 0.92
    private let texSupersample: Float = 1.16
    // AMLL's per-word float: 0.05 em of the 30 pt main font, eased out.
    private let wordFloatEm: Float = 0.05
    private let mainFontPointSize: Float = 30

    init(view: MTKView, device: MTLDevice) {
        self.device = device
        self.queue = device.makeCommandQueue()!
        super.init()
        buildPipeline()
    }

    private func buildPipeline() {
        do {
            let library = try device.makeLibrary(source: nexLyricsShaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "NexLyrics"
            descriptor.vertexFunction = library.makeFunction(name: "lyric_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "lyric_fragment")
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = nexLyricsPixelFormat
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = .one
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            let hoverDescriptor = MTLRenderPipelineDescriptor()
            hoverDescriptor.label = "NexLyricsHover"
            hoverDescriptor.vertexFunction = library.makeFunction(name: "hover_vertex")
            hoverDescriptor.fragmentFunction = library.makeFunction(name: "hover_fragment")
            let hoverAttachment = hoverDescriptor.colorAttachments[0]!
            hoverAttachment.pixelFormat = nexLyricsPixelFormat
            hoverAttachment.isBlendingEnabled = true
            hoverAttachment.rgbBlendOperation = .add
            hoverAttachment.alphaBlendOperation = .add
            hoverAttachment.sourceRGBBlendFactor = .one
            hoverAttachment.sourceAlphaBlendFactor = .one
            hoverAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            hoverAttachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            hoverPipeline = try device.makeRenderPipelineState(descriptor: hoverDescriptor)
        } catch {
            print("NexLyrics Metal pipeline failed: \(error)")
            pipeline = nil
        }
    }

    private func resetUserScroll() {
        userScrollOffset = 0
        userScrollSuspended = false
        userScrollInteracting = false
        userScrollAnchorIndex = -1
        userScrollFrozenBase = nil
        lastUserInputAt = 0
        lastUserScrollEndAt = 0
    }

    private func rebuildInterludes() {
        interludes.removeAll()
        guard lines.count > 0, lines.first?.start != nil else { return }
        let minGap = 7.0
        // Show the breathing dots for any real intro before the first vocal,
        // even when shorter than the 7 s gap used between verses.
        let introMinGap = 1.0
        var maxEnd = 0.0
        for i in -1..<(lines.count - 1) {
            if i >= 0 {
                let lineEnd = lines[i].end ?? lines[i].start ?? maxEnd
                maxEnd = max(maxEnd, lineEnd)
            }
            guard let nextStart = lines[i + 1].start else { continue }
            let gapEnd = max(maxEnd, nextStart)
            let required = i == -1 ? introMinGap : minGap
            if gapEnd - maxEnd >= required {
                interludes.append(NexInterlude(start: maxEnd, end: gapEnd, anchorLineIndex: i))
            }
        }
    }

    private func resetInterludeMotion() {
        interludeDots.reset()
        interludeShift.snap(0)
        interludeShiftInitialized = false
        interludeLayoutAnchor = -2
        interludeForceReset = true
        wasInInterlude = false
    }

    /// Extra vertical shift applied to blocks below the active interlude so
    /// the dots sit in the gap like AMLL's inserted interlude block.
    private func blockShift(_ index: Int) -> Float {
        guard interludeLayoutAnchor >= -1, index > interludeLayoutAnchor else { return 0 }
        return Float(interludeShift.value)
    }

    /// Residual vertical offset of a line during a translation-toggle reflow.
    private func reflowShift(_ index: Int) -> Float {
        index >= 0 && index < reflowOffset.count ? Float(reflowOffset[index].value) : 0
    }

    /// Pointer moved over the lyrics (in view points), or left (`nil`).
    func updateHover(point: CGPoint?) {
        hoverPoint = point
    }

    /// The lyric block under a view-space point, in drawable pixels.
    private func blockHit(viewPoint: CGPoint, in view: MTKView, requireTimed: Bool) -> Int? {
        guard let layout, !layout.blocks.isEmpty else { return nil }
        let bounds = view.bounds
        let drawable = view.drawableSize
        guard bounds.width > 1, bounds.height > 1, drawable.width > 1, drawable.height > 1 else { return nil }
        guard viewPoint.x >= 0, viewPoint.x <= bounds.width, viewPoint.y >= 0, viewPoint.y <= bounds.height else { return nil }
        let yTop = Float(1 - viewPoint.y / bounds.height) * Float(drawable.height)
        let slop = 12 * layout.scale
        var hit = -1
        var best = Float.greatestFiniteMagnitude
        for i in layout.blocks.indices {
            let block = layout.blocks[i]
            if requireTimed {
                guard block.lineIndex >= 0, block.lineIndex < lines.count, lines[block.lineIndex].start != nil else { continue }
            }
            let scroll = i < lineScroll.count ? Float(lineScroll[i].value) : 0
            let top = block.topY + blockShift(i) + scroll + reflowShift(i)
            let bottom = top + block.height
            if yTop >= top - slop && yTop <= bottom + slop {
                let distance = abs(yTop - (top + bottom) * 0.5)
                if distance < best {
                    best = distance
                    hit = i
                }
            }
        }
        return hit >= 0 ? hit : nil
    }

    /// Trackpad / wheel scrolling: `deltaY` is in points and positive when
    /// the content should move down (towards earlier lines).
    func handleScroll(deltaY: Double, precise: Bool) {
        guard !lines.isEmpty else { return }
        onUserScroll?(deltaY)
        let points = precise ? deltaY : deltaY * 40
        let px = points * Double(max(1, lastBackingScale))
        let now = CACurrentMediaTime()
        if !userScrollSuspended {
            userScrollSuspended = true
            userScrollAnchorIndex = lastActiveIndex
            userScrollFrozenBase = lineScroll.first.map { $0.value }
        }
        userScrollInteracting = true
        lastUserInputAt = now
        // Positive userScrollOffset moves the content up (towards later lines).
        userScrollOffset -= px
    }

    /// Click on a visible lyric line seeks to that line's start; the lyrics
    /// clock and coloring stay driven by the player's reported progress.
    func handleClick(at point: CGPoint, in view: MTKView) {
        guard let layout, layout.timed else { return }
        guard let hit = blockHit(viewPoint: point, in: view, requireTimed: true) else { return }
        let lineIndex = layout.blocks[hit].lineIndex
        guard lineIndex >= 0, lineIndex < lines.count, let start = lines[lineIndex].start else { return }
        // Keep the manual scroll position as the animation's starting point
        // until the seek lands on the clicked line (resetting it now would
        // briefly retarget the list back to the line currently playing).
        pendingClickLineIndex = lineIndex
        // The line currently occupying the fixed active-line position is the
        // animating state's "current" line, whether or not it is the line the
        // player considers active (e.g. after the user scrolled away).
        let focalPoint = Double(focalY(for: Float(view.drawableSize.height)))
        var fromIndex = -1
        var bestDistance = Double.greatestFiniteMagnitude
        if layout.timed, lineScroll.count == layout.blocks.count {
            for i in layout.blocks.indices {
                let screenAnchor = Double(layout.blocks[i].anchorY + blockShift(i) + reflowShift(i)) + lineScroll[i].value
                let distance = abs(screenAnchor - focalPoint)
                if distance < bestDistance {
                    bestDistance = distance
                    fromIndex = i
                }
            }
        }
        pendingClickFromIndex = fromIndex
        pendingClickTargetTime = max(0, start)
        pendingClickDeadline = CACurrentMediaTime() + 0.5
        pendingClickAnimation = false
        onSeek?(pendingClickTargetTime)
    }

    func apply(_ model: NexContentModel) {
        let now = CACurrentMediaTime()
        if model.lyricLines != lines {
            lines = model.lyricLines
            needsLayout = true
            lineScrollInitialized = false
            resetLayoutMotion = true
            glyphCache.entries.removeAll()
            resetUserScroll()
            pendingClickLineIndex = -1
            pendingClickFromIndex = -1
            pendingClickAnimation = false
            rebuildInterludes()
            resetInterludeMotion()
        }
        let trackKey = model.currentId ?? ""
        if trackKey != lastTrackKey {
            needsLayout = true
            resetLayoutMotion = true
            resetUserScroll()
            pendingClickLineIndex = -1
            pendingClickFromIndex = -1
            pendingClickAnimation = false
            resetInterludeMotion()
        }
        let trackChanged = trackKey != lastTrackKey
        let playbackChanged = model.playing != lastModelPlaying
        let bufferingChanged = model.buffering != buffering
        if abs(model.position - lastModelPosition) > 0.0001 || playbackChanged || trackChanged {
            // Detect real seeks against the extrapolated clock instead of the
            // raw delta between progress events (~4 Hz), whose jitter can
            // exceed a fixed threshold and reset the interlude animation.
            let predicted = (lastModelPlaying && !buffering)
                ? anchorPosition + max(0, now - anchorTime)
                : anchorPosition
            let shift = abs(model.position - predicted)
            let jumped = !trackChanged && !playbackChanged && shift > 0.45
            // Progress reports travel through JS and SwiftUI props, so their
            // delivery latency jitters. A report ahead of the extrapolated
            // clock means the player really moved (e.g. a seek): re-anchor.
            // A report behind the clock is usually just a stale delivery while
            // playback stayed continuous: keep extrapolating instead of
            // rewinding the clock (which showed up as the sweep jumping back).
            // A genuine backward seek makes the reported position regress below
            // the previous report, which still re-anchors.
            let aheadJumped = !trackChanged && !playbackChanged && (model.position - predicted) > 0.05
            let regressed = !trackChanged && !playbackChanged && model.position < lastModelPosition - 0.0001
            if jumped {
                interludeForceReset = true
            }
            if jumped || trackChanged {
                if pendingClickLineIndex < 0 {
                    resetUserScroll()
                }
            }
            let paused = playbackChanged && !trackChanged && lastModelPlaying && !model.playing
            let resumed = playbackChanged && !trackChanged && !lastModelPlaying && model.playing
            if paused {
                // Pausing holds the extrapolated clock instead of rewinding to
                // the last (slightly stale) progress report: stepping back
                // would make the swept word colors retreat for a moment.
                anchorPosition = max(predicted, model.position)
                anchorTime = now
            } else if resumed {
                // Continue from the frozen position; later progress reports
                // settle any small offset forward.
                anchorTime = now
            } else if trackChanged || playbackChanged || !model.playing || jumped || aheadJumped || regressed {
                anchorPosition = model.position
                anchorTime = now
            } else {
                // Correct small forward lag gradually so the sweep and clock
                // don't jump on every progress event; never nudge backward.
                let predicted = anchorPosition + max(0, now - anchorTime)
                let error = model.position - predicted
                if error > 0.0005 {
                    anchorPosition = predicted + error * 0.25
                    anchorTime = now
                }
            }
            lastModelPosition = model.position
            lastModelPlaying = model.playing
            lastTrackKey = trackKey
        }
        if pendingClickLineIndex >= 0, abs(model.position - pendingClickTargetTime) < 0.5 {
            pendingClickAnimation = true
        }
        // Entering buffering freezes the lyrics clock; leaving it must resume
        // from that frozen position, not from the stale pre-buffer anchorTime
        // (which would jump the lyrics ahead by the buffering duration).
        if bufferingChanged {
            if model.buffering {
                let frozen = currentTime(now)
                anchorPosition = frozen
                anchorTime = now
            } else {
                anchorTime = now
            }
        }
        playing = model.playing
        buffering = model.buffering
        duration = model.duration
        if model.draggingSeek != draggingSeek {
            interludeForceReset = true
        }
        draggingSeek = model.draggingSeek
        seekDraft = model.seekDraft
    }

    private func currentTime(_ now: CFTimeInterval) -> Double {
        if draggingSeek { return seekDraft }
        if playing && !buffering {
            let raw = anchorPosition + max(0, now - anchorTime)
            if duration > 0 { return min(duration, max(0, raw)) }
            return max(0, raw)
        }
        return anchorPosition
    }

    /// AMLL's scroll spring policy: seeking (and interludes) use a slow,
    /// stable spring; the end of the song uses a medium one; normal playback
    /// maps the gap to the previous line to stiffness 170...220 with
    /// LyricsBlossom's line-switch spring: derived from the gap between the
    /// incoming line's start and the previous line's end (clamped to
    /// 0.2...0.75 s). The gap maps to a period of 0.48...0.75 s and a damping
    /// ratio of 0.90...0.78 (mass 1), converted to the 0.9 mass solver below.
    /// Continuous lines (gap <= 0.2 s) settle almost without overshoot, while
    /// a longer pause before the line gives the gentle ~2% overshoot/rebound.
    private func switchSpringPolicy(gap: Double) -> (stiffness: Double, damping: Double) {
        let t = min(1.0, max(0.0, (gap - 0.2) / 0.55))
        let period = 0.48 + 0.27 * t
        let zeta = 0.90 - 0.12 * t
        let omega = 2 * Double.pi / period
        return (scrollMass * omega * omega, 2 * zeta * scrollMass * omega)
    }

    private func scrollPolicy(time: Double, activeIndex: Int, seeking: Bool) -> (stiffness: Double, damping: Double) {
        // While scrubbing the progress bar, use a fast critically damped
        // spring (no overshoot) so the lyrics follow the slider without
        // bouncing back down.
        if seeking { return (500, 2 * sqrt(500 * scrollMass)) }
        if duration > 0, time >= duration - 0.05 { return (140, 22) }
        guard activeIndex > 0, activeIndex < lines.count,
              let current = lines[activeIndex].start else {
            return (90, 15)
        }
        let previous = lines[activeIndex - 1]
        let previousEnd = previous.end ?? previous.start ?? current
        return switchSpringPolicy(gap: max(0, current - previousEnd))
    }

    private func setScrollParams(stiffness: Double, damping: Double) {
        if abs(stiffness - scrollStiffness) < 0.0001, abs(damping - scrollDamping) < 0.0001 { return }
        scrollStiffness = stiffness
        scrollDamping = damping
        for i in lineScroll.indices {
            lineScroll[i].setParams(stiffness: stiffness, damping: damping, mass: scrollMass)
        }
    }

    /// Schedules the scroll and scale targets for every line. With `stagger`,
    /// lines that are in or below the viewport get an increasing delay:
    /// 0.05 s per line, decaying by 1/1.05 for the lines after the active one.
    private func applyScrollTargets(
        _ scrollTarget: Double,
        activeIndex: Int,
        scaleIndex: Int? = nil,
        layout: NexLyricsLayout,
        stagger: Bool
    ) {
        let focus = scaleIndex ?? activeIndex
        var delay = 0.0
        var baseDelay = staggerBaseDelay
        for i in layout.blocks.indices {
            let lineDelay = stagger ? delay : 0
            lineScroll[i].setTarget(scrollTarget, delay: lineDelay)
            // The line scale follows the scroll's look-ahead focus so it
            // shrinks/grows together with the early scroll.
            let scaleTarget = (!playing || i == focus) ? 1.0 : 0.97
            // AMLL applies the stagger delay only to the vertical position;
            // the line scale spring starts immediately.
            lineScale[i].setTarget(scaleTarget, delay: 0)
            if stagger {
                let block = layout.blocks[i]
                // Use the full line slot (content + inter-line gap) as AMLL's
                // measured line height does when accumulating the delay.
                let slotHeight: Double
                if i + 1 < layout.blocks.count {
                    slotHeight = Double(layout.blocks[i + 1].topY - block.topY)
                } else if i > 0 {
                    slotHeight = Double(block.topY - layout.blocks[i - 1].topY)
                } else {
                    slotHeight = Double(block.height)
                }
                if Double(block.topY + blockShift(i)) + scrollTarget + slotHeight >= 0 {
                    delay += baseDelay
                    if i >= activeIndex { baseDelay *= staggerDecay }
                }
            }
        }
    }

    private static func nexEaseOut(_ x: Double) -> Double {
        let target = min(1, max(0, x))
        // CSS ease-out is cubic-bezier(0, 0, 0.58, 1):
        // x(t) = 1.74 t^2 - 0.74 t^3, y(t) = 3 t^2 - 2 t^3.
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<18 {
            let mid = (lo + hi) * 0.5
            let bx = 1.74 * mid * mid - 0.74 * mid * mid * mid
            if bx < target { lo = mid } else { hi = mid }
        }
        let t = (lo + hi) * 0.5
        return 3 * t * t - 2 * t * t * t
    }

    /// AMLL's float-up: every sung word rises 0.05 em with an ease-out over
    /// max(1 s, word duration), starting at the word's own timestamp.
    private func wordFloatLift(_ quad: NexWordQuad, time: Double, scale: Float) -> Float {
        guard !quad.isTranslation, quad.end > quad.start else { return 0 }
        let duration = max(1.0, quad.end - quad.start)
        let progress = (time + 0.1 - quad.start) / duration
        guard progress > 0 else { return 0 }
        let eased = Self.nexEaseOut(progress)
        return Float(eased * Double(wordFloatEm * mainFontPointSize * scale))
    }

    private struct NexQuadAnimation {
        var lift: Float = 0
        var scale: Float = 1
        var offsetX: Float = 0
        var glowAlpha: Float = 0
    }

    /// Cubic-bezier easing, as AMLL's `bezier-easing`: solves x(t) = x, or
    /// returns y(t).
    private static func nexBezier(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double) -> Double {
        let target = min(1, max(0, x))
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<16 {
            let mid = (lo + hi) * 0.5
            let bx = 3 * (1 - mid) * (1 - mid) * mid * x1 + 3 * (1 - mid) * mid * mid * x2 + mid * mid * mid
            if bx < target { lo = mid } else { hi = mid }
        }
        let t = (lo + hi) * 0.5
        return 3 * (1 - t) * (1 - t) * t * y1 + 3 * (1 - t) * t * t * y2 + t * t * t
    }

    /// AMLL's `empEasing`: rises with bezier(0.2, 0.4, 0.58, 1) for the
    /// first half, then falls back with 1 - bezier(0.3, 0, 0.58, 1).
    private static func nexEmphasisEasing(_ x: Double) -> Double {
        let v = min(1, max(0, x))
        if v < 0.5 {
            return nexBezier(0.2, 0.4, 0.58, 1.0, v / 0.5)
        }
        return 1 - nexBezier(0.3, 0.0, 0.58, 1.0, (v - 0.5) / 0.5)
    }

    /// Per-quad animation: emphasized (sustained) words use AMLL's staggered
    /// per-character glow/scale and bounce-float; other words use the regular
    /// 0.05 em ease-out float.
    private func quadAnimation(_ quad: NexWordQuad, time: Double, scale: Float) -> NexQuadAnimation {
        guard !quad.isTranslation else { return NexQuadAnimation() }
        if let emphasis = quad.emphasis {
            let t = time + 0.1
            let emPx = Double(mainFontPointSize) * Double(scale)
            let stagger = emphasis.duration / 2.5 / Double(max(1, emphasis.charCount))
            let start = quad.start + stagger * Double(emphasis.charIndex)
            let glowProgress = min(1, max(0, (t - start) / max(0.001, emphasis.duration)))
            let mix = Self.nexEmphasisEasing(glowProgress)
            let glowScale = 1 + mix * 0.1 * emphasis.amount
            let offsetXEm = -mix * 0.03 * emphasis.amount * (Double(emphasis.charCount) / 2 - Double(emphasis.charIndex))
            let offsetYEm = -mix * 0.025 * emphasis.amount
            let floatProgress = min(1, max(0, (t - start) / max(0.001, emphasis.duration * 1.4)))
            let floatYEm = -(sin(floatProgress * Double.pi) * 0.05 + floatProgress * 0.05)
            return NexQuadAnimation(
                lift: Float(-(offsetYEm + floatYEm) * emPx),
                scale: Float(glowScale),
                offsetX: Float(offsetXEm * emPx),
                glowAlpha: Float(mix * emphasis.blur * 0.45)
            )
        }
        return NexQuadAnimation(lift: wordFloatLift(quad, time: time, scale: scale))
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = frameTime > 0 ? frameTime : CACurrentMediaTime()
        let dt = lastFrameTime > 0 ? min(0.05, max(0, now - lastFrameTime)) : 0
        lastFrameTime = now

        let drawableSize = view.drawableSize
        guard drawableSize.width > 1, drawableSize.height > 1,
              let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor,
              let pipeline,
              let commandBuffer = queue.makeCommandBuffer() else { return }

        let viewportW = Float(drawableSize.width)
        let viewportH = Float(drawableSize.height)
        let backingScale = max(1, Float(view.bounds.width) > 1 ? viewportW / Float(view.bounds.width) : 2)
        lastBackingScale = backingScale
        // Lyrics grow with the window once it passes the size they were laid
        // out for; below that they keep their original size as the minimum.
        let viewW = viewportW / backingScale
        let viewH = viewportH / backingScale
        let zoom = max(1, min(nexLyricsMaxZoom, min(viewW / nexLyricsBaseWidth, viewH / nexLyricsBaseHeight)))
        let scale = backingScale * zoom
        // Horizontal inset follows the pane's width so the lyrics block keeps
        // its relative position as the window widens (current 42 pt as floor).
        let sidePadPx = 42 * backingScale * max(1, viewW / nexLyricsBaseWidth)
        let wall = CACurrentMediaTime()
        let time = currentTime(now)
        let activeInterlude = interludes.first { time >= $0.start && time < $0.end }
        let layoutActiveIndex = lines.first?.start == nil ? -1 : max(0, nexCurrentLyricIndex(lines, position: time + 0.1))
        let rawActive: Int
        if lines.first?.start != nil {
            let idx = nexCurrentLyricIndex(lines, position: time + 0.1)
            rawActive = idx < 0 ? -1 : min(max(0, lines.count - 1), idx)
        } else {
            rawActive = -1
        }
        // Scroll look-ahead: the scroll aims at the next line
        // `nexLyricsScrollLookAhead` seconds before a line ends, and the
        // background-vocal layout expansion follows it so the translations
        // appear together with the early scroll.
        let scrollIndex: Int
        if lines.first?.start != nil {
            let ahead = nexCurrentLyricIndex(lines, position: time + nexLyricsScrollLookAhead)
            scrollIndex = ahead < 0 ? -1 : min(max(0, ahead), lines.count - 1)
        } else {
            scrollIndex = -1
        }
        // Rush look-ahead: `nexLyricsSweepRushLead` seconds before the early
        // scroll, the outgoing line starts finishing its remaining sweep so
        // the highlight completes as the scroll begins.
        let rushAheadIndex: Int
        if lines.first?.start != nil {
            let ahead = nexCurrentLyricIndex(lines, position: time + nexLyricsScrollLookAhead + nexLyricsSweepRushLead)
            rushAheadIndex = ahead < 0 ? -1 : min(max(0, ahead), lines.count - 1)
        } else {
            rushAheadIndex = -1
        }
        let activeIndexPreview = activeInterlude != nil ? -1 : (scrollIndex >= 0 ? scrollIndex : rawActive)
        let hasBackgroundLines = lines.contains { $0.background != nil }
        // Background-vocal height is only kept in the flow while its parent
        // line is active (AMLL toggles `bgWrapperActive`): collapsing it lets
        // the following lines spring up/down instead of leaving a blank gap.
        let expandedBackgroundLine: Int? = hasBackgroundLines
            && activeIndexPreview >= 0 && activeIndexPreview < lines.count
            && lines[activeIndexPreview].background != nil
            ? activeIndexPreview : nil
        let backgroundLayoutChanged = layout != nil && layout?.expandedBackgroundLine != expandedBackgroundLine
        let translationsLayoutChanged = layout != nil && layoutShowTranslations != showTranslations

        if needsLayout || abs(viewportW - layoutWidth) > 0.5 || abs(scale - layoutScale) > 0.01 || backgroundLayoutChanged || translationsLayoutChanged {
            rebuildLayout(width: viewportW, height: viewportH, scale: scale, sidePad: sidePadPx, activeIndex: layoutActiveIndex, time: time, expandedBackgroundLine: expandedBackgroundLine, scrollIndex: scrollIndex)
            layoutWidth = viewportW
            layoutScale = scale
            needsLayout = false
            lastRelayoutAt = wall
        } else if abs(scale - glyphCache.rasterScale) > 0.01, wall - lastRelayoutAt > 0.15 {
            // The resize has settled: re-rasterise the glyph textures at the
            // final size (while dragging, the cached ones are reused scaled).
            glyphCache.entries.removeAll()
            rebuildLayout(width: viewportW, height: viewportH, scale: scale, sidePad: sidePadPx, activeIndex: layoutActiveIndex, time: time, expandedBackgroundLine: expandedBackgroundLine, scrollIndex: scrollIndex)
            lastRelayoutAt = wall
        }
        guard let layout else { return }

        // Translation-toggle reflow: each line's residual offset springs back
        // to zero so the list slides into its new heights.
        if dt > 0 {
            for i in reflowOffset.indices {
                reflowOffset[i].step(target: 0, response: 0.34, dampingRatio: 0.86, dt: dt)
            }
        }

        let interludeJustEnded = wasInInterlude && activeInterlude == nil
        wasInInterlude = activeInterlude != nil
        var interludeFold: (anchor: Int, shift: Double)?
        if interludeJustEnded {
            // Interlude ended: hand the inserted vertical room over to the
            // per-line scroll springs so the lyrics keep their current
            // positions and settle with the normal line-change animation.
            if interludeLayoutAnchor >= -1, abs(interludeShift.value) > 0.001 {
                interludeFold = (interludeLayoutAnchor, interludeShift.value)
            }
            interludeShift.snap(0)
            interludeShiftInitialized = false
            interludeLayoutAnchor = -2
        }
        let em = 30 * layout.scale
        let interludeHeight = Double(2.1 * em)
        let blockGap = Double(25 * layout.scale)
        let activeIndex = activeInterlude != nil ? -1 : rawActive
        let policy = scrollPolicy(time: time, activeIndex: activeIndex, seeking: draggingSeek)

        // Interlude dots animation and the vertical room they insert between
        // lines (AMLL's interlude block).
        let forceInterlude = interludeForceReset
        interludeForceReset = false
        let interludeDotSnapshot = interludeDots.update(
            active: activeInterlude,
            time: time,
            dt: dt,
            playing: playing,
            forceReset: forceInterlude
        )
        if let interlude = activeInterlude {
            interludeLayoutAnchor = interlude.anchorLineIndex
        }
        let interludeTargetShift: Double
        if let interlude = activeInterlude {
            interludeTargetShift = interlude.anchorLineIndex == -1
                ? interludeHeight
                : max(0, interludeHeight - blockGap)
        } else {
            interludeTargetShift = 0
        }
        if interludeLayoutAnchor >= -1 {
            if !interludeShiftInitialized {
                interludeShift.setParams(stiffness: policy.stiffness, damping: policy.damping, mass: scrollMass)
                interludeShift.snap(0)
                interludeShiftInitialized = true
            } else {
                interludeShift.setParams(stiffness: policy.stiffness, damping: policy.damping, mass: scrollMass)
            }
            interludeShift.setTarget(interludeTargetShift, delay: 0)
            interludeShift.step(dt: dt)
            if activeInterlude == nil, abs(interludeShift.value) < 0.01 {
                interludeShift.snap(0)
                interludeLayoutAnchor = -2
                interludeShiftInitialized = false
            }
        }

        var snapVisuals = false
        var clickSeekTransition = false
        if pendingClickAnimation {
            pendingClickAnimation = false
            pendingClickLineIndex = -1
            clickSeekTransition = true
        } else if pendingClickLineIndex >= 0,
                  activeIndex == pendingClickLineIndex || wall > pendingClickDeadline {
            pendingClickLineIndex = -1
            clickSeekTransition = true
        }
        if clickSeekTransition {
            // The seek has reached the clicked line: drop the manual scroll
            // state now, preserving the current visual offset as the spring's
            // starting point for the scroll animation.
            resetUserScroll()
        }
        // If the scroll wants to move on to the next line while the current
        let targetY = focalY(for: viewportH)
        var scrollTarget: Double
        if let interlude = activeInterlude {
            let prevBottom: Double
            if interlude.anchorLineIndex >= 0, interlude.anchorLineIndex < layout.blocks.count {
                let block = layout.blocks[interlude.anchorLineIndex]
                prevBottom = Double(block.topY + block.height)
            } else {
                prevBottom = 0
            }
            scrollTarget = Double(targetY) - (prevBottom + interludeHeight * 0.5)
        } else if layout.timed, activeIndex >= 0, activeIndex < layout.blocks.count {
            // The scroll starts `nexLyricsScrollLookAhead` early; any unswept words on the outgoing
            // line are rushed to the end at the same time, not before it.
            let target = scrollIndex >= 0 ? min(scrollIndex, layout.blocks.count - 1) : activeIndex
            scrollTarget = Double(targetY - (layout.blocks[target].anchorY + blockShift(target)))
        } else {
            scrollTarget = Double(64 * scale)
        }
        // Finish the wheel gesture after a short idle, and resume following
        // playback once the user has stopped for a while and the active line
        // moves on (AMLL's auto-align resume).
        if userScrollInteracting, wall - lastUserInputAt > 0.15 {
            userScrollInteracting = false
            lastUserScrollEndAt = wall
        }
        if userScrollSuspended, !userScrollInteracting,
           wall - lastUserScrollEndAt >= 0.5,
           activeIndex >= 0, activeIndex != userScrollAnchorIndex {
            resetUserScroll()
        }
        if userScrollSuspended, !layout.blocks.isEmpty {
            // While the user is browsing, freeze the focal line (AMLL's
            // FocusController): playback moving on to the next line must not
            // shift the list under their scroll offset.
            let lastIndex = layout.blocks.count - 1
            let firstAnchor = Double(layout.blocks[0].anchorY + blockShift(0))
            let lastAnchor = Double(layout.blocks[lastIndex].anchorY + blockShift(lastIndex))
            let frozenIndex = (layout.timed && userScrollAnchorIndex >= 0 && userScrollAnchorIndex < layout.blocks.count)
                ? userScrollAnchorIndex : -1
            if frozenIndex >= 0 {
                let frozenAnchor = Double(layout.blocks[frozenIndex].anchorY + blockShift(frozenIndex))
                let baseScroll = Double(targetY) - frozenAnchor
                let minOffset = firstAnchor - frozenAnchor
                let maxOffset = lastAnchor - frozenAnchor
                userScrollOffset = min(max(userScrollOffset, minOffset), maxOffset)
                scrollTarget = baseScroll - userScrollOffset
            } else {
                let baseScroll = userScrollFrozenBase ?? Double(64 * scale)
                let lo = firstAnchor + baseScroll - Double(targetY)
                let hi = lastAnchor + baseScroll - Double(targetY)
                let minOffset = min(lo, hi)
                let maxOffset = max(lo, hi)
                userScrollOffset = min(max(userScrollOffset, minOffset), maxOffset)
                scrollTarget = baseScroll - userScrollOffset
            }
        }
        if lineScroll.count != layout.blocks.count {
            lineScroll = Array(repeating: NexScrollSpring(), count: layout.blocks.count)
            lineScale = Array(repeating: NexScrollSpring(), count: layout.blocks.count)
            reflowOffset = Array(repeating: NexMetalSpring(), count: layout.blocks.count)
            lineScrollInitialized = false
        } else if let fold = interludeFold {
            for i in layout.blocks.indices where i > fold.anchor {
                lineScroll[i].snap(lineScroll[i].value + fold.shift)
            }
        }
        if clickSeekTransition, layout.timed,
           pendingClickFromIndex >= 0, pendingClickFromIndex < layout.blocks.count {
            // Treat the line at the fixed active position as the current
            // active line, so the seek animates exactly like a progress-driven
            // line change from that line to the clicked one.
            let from = pendingClickFromIndex
            for i in layout.blocks.indices {
                activeMix[i].snap(i == from ? 1 : 0)
                let block = layout.blocks[i]
                let screenAnchor = block.anchorY + blockShift(i) + Float(lineScroll[i].value) + reflowShift(i)
                let distPt = abs(screenAnchor - targetY) / max(1, layout.scale)
                let opacity = Double(min(0.60, max(0.22, 0.56 - distPt * 0.00095)))
                let blur = i == from ? 0.0 : Double(min(6.0, max(0.9, distPt * 0.022))) * Double(layout.rasterScale)
                blockOpacity[i].snap(opacity)
                blockBlur[i].snap(blur)
                lineScale[i].snap((!playing || i == from) ? 1.0 : 0.97)
            }
            lastActiveIndex = from
        }
        pendingClickFromIndex = -1
        if !lineScrollInitialized {
            scrollStiffness = policy.stiffness
            scrollDamping = policy.damping
            for i in lineScroll.indices {
                lineScroll[i].setParams(stiffness: policy.stiffness, damping: policy.damping, mass: scrollMass)
                lineScroll[i].snap(scrollTarget)
                let scale = layout.timed ? (i == scrollIndex ? 1.0 : 0.97) : 1.0
                lineScale[i].setParams(stiffness: scaleStiffness, damping: scaleDamping, mass: scaleMass)
                lineScale[i].snap(scale)
            }
            lastScrollTarget = scrollTarget
            lastScalePlaying = playing
            lineScrollInitialized = true
        } else if userScrollSuspended {
            // Manual wheel/trackpad scrolling is 1:1 with the input: the scroll
            // position follows the offset directly, with no scroll spring.
            for i in lineScroll.indices {
                lineScroll[i].snap(scrollTarget)
            }
            let playingChanged = playing != lastScalePlaying
            let lineChanged = activeIndex != lastActiveIndex
            let scrollLineChanged = scrollIndex != lastScrollIndex
            if lineChanged || scrollLineChanged || abs(scrollTarget - lastScrollTarget) > 0.001 || playingChanged {
                applyScrollTargets(scrollTarget, activeIndex: activeIndex, scaleIndex: scrollIndex, layout: layout, stagger: false)
                lastScrollTarget = scrollTarget
                lastScalePlaying = playing
            }
            for i in lineScale.indices {
                lineScale[i].step(dt: dt)
            }
        } else {
            // A seek across several lines must not drag the whole list across
            // the viewport: snap to the destination and let nearby lines
            // settle normally. A lyric click instead always glides there.
            var spacing = Double(viewportH) * 0.15
            if layout.blocks.count > 1 {
                spacing = Double(abs(layout.blocks[1].anchorY - layout.blocks[0].anchorY))
            }
            let currentScroll = lineScroll.first?.value ?? scrollTarget
            // Only a seek across several lines snaps; a window resize changes
            // the scroll target too, and must follow through the springs.
            let bigJump = !userScrollSuspended && !clickSeekTransition
                && (draggingSeek || abs(activeIndex - lastActiveIndex) > 1)
                && abs(scrollTarget - currentScroll) > spacing * 2.2
            if bigJump {
                for i in lineScroll.indices {
                    lineScroll[i].snap(scrollTarget)
                    let scale = layout.timed ? (i == scrollIndex ? 1.0 : 0.97) : 1.0
                    lineScale[i].snap(scale)
                }
                lastScrollTarget = scrollTarget
                lastScalePlaying = playing
                snapVisuals = true
            } else {
                setScrollParams(stiffness: policy.stiffness, damping: policy.damping)
                let playingChanged = playing != lastScalePlaying
                let lineChanged = activeIndex != lastActiveIndex
                let scrollLineChanged = scrollIndex != lastScrollIndex
                if lineChanged || scrollLineChanged || abs(scrollTarget - lastScrollTarget) > 0.001 || playingChanged {
                    // Only a line change cascades; a viewport resize moves
                    // every line together, so they follow without stagger.
                    // A click seek glides the whole list together as well.
                    let stagger = layout.timed && (lineChanged || scrollLineChanged) && activeIndex >= 0
                        && activeIndex < layout.blocks.count && !draggingSeek && !playingChanged
                        && !userScrollSuspended
                    applyScrollTargets(scrollTarget, activeIndex: activeIndex, scaleIndex: scrollIndex, layout: layout, stagger: stagger)
                    lastScrollTarget = scrollTarget
                    lastScalePlaying = playing
                }
                for i in lineScroll.indices {
                    lineScroll[i].step(dt: dt)
                    lineScale[i].step(dt: dt)
                }
            }
        }
        lastActiveIndex = activeIndex
        lastScrollIndex = layout.timed ? scrollIndex : -1
        hoveredBlockIndex = hoverPoint.flatMap { blockHit(viewPoint: $0, in: view, requireTimed: false) } ?? -1
        let hovering = hoverPoint != nil

        if sweepRush.count != layout.blocks.count {
            sweepRush = Array(repeating: 0, count: layout.blocks.count)
        }
        for i in layout.blocks.indices {
            let block = layout.blocks[i]
            let hoverTarget: Double = i == hoveredBlockIndex ? 1 : 0
            if dt <= 0 || snapVisuals {
                hoverAlpha[i].snap(hoverTarget)
            } else {
                hoverAlpha[i].step(target: hoverTarget, response: 0.25, dampingRatio: 1.0, dt: dt)
            }
            if !layout.timed { continue }
            let isActive = i == activeIndex
            // The line at the scroll focus (the current line) is highlighted
            // as it scrolls in, so it doesn't sit dim after arriving and wait
            // for its start time. A line that still carries highlight after
            // losing focus fades it out quickly.
            let isFocused = activeIndex >= 0 && i == scrollIndex
            let highlightLeaving = isActive && !isFocused && activeMix[i].value > 0.001
            // Background vocals use AMLL's 0.3s opacity transition and follow
            // the scroll's look-ahead focus, so they fade in/out together with
            // the early scroll and line scale.
            if dt <= 0 || snapVisuals {
                bgAlpha[i].snap(isFocused ? 1 : 0)
            } else {
                bgAlpha[i].step(target: isFocused ? 1 : 0, response: 0.30, dampingRatio: 1.0, dt: dt)
            }
            let screenAnchor = block.anchorY + blockShift(i) + Float(lineScroll[i].value) + reflowShift(i)
            let distPx = abs(screenAnchor - targetY)
            let distPt = distPx / max(1, layout.scale)
            // The active line is drawn by the sweep pass with full brightness;
            // its plain-pass opacity stays on the same curve as every other
            // line, otherwise the crossfade briefly brightens before the
            // unsung line dims back down.
            let targetOpacity = Double(min(0.60, max(0.22, 0.56 - distPt * 0.00095)))
            // Hovering the lyrics removes the blur from every line (AMLL's
            // `.amll-lyric-player:hover .lyricLine { filter: unset }`), and
            // scrubbing the progress bar keeps all lines sharp too.
            let targetBlur = (isFocused || hovering || draggingSeek) ? 0.0 : Double(min(6.0, max(0.9, distPt * 0.022))) * Double(layout.rasterScale)
            let targetMix: Double = isFocused ? 1.0 : 0.0
            // Scrubbing the progress bar lets the outgoing line fade back to
            // the normal colour; the incoming line switches highlight directly.
            let snapColors = snapVisuals && !draggingSeek
            if dt <= 0 || snapColors {
                activeMix[i].snap(targetMix)
                blockOpacity[i].snap(targetOpacity)
                blockBlur[i].snap(targetBlur)
            } else {
                if snapVisuals {
                    blockOpacity[i].snap(targetOpacity)
                    blockBlur[i].snap(targetBlur)
                } else {
                    blockOpacity[i].step(target: targetOpacity, response: transitionResponse, dampingRatio: transitionDamping, dt: dt)
                    blockBlur[i].step(
                        target: targetBlur,
                        response: highlightLeaving ? 0.2 : transitionResponse,
                        dampingRatio: transitionDamping,
                        dt: dt
                    )
                }
                if draggingSeek {
                    if targetMix > 0.5 {
                        // Scrubbing: the incoming line switches highlight
                        // immediately, only the outgoing one fades out.
                        activeMix[i].snap(1)
                    } else if activeMix[i].value > 0.001 {
                        activeMix[i].step(target: 0, response: transitionResponse, dampingRatio: transitionDamping, dt: dt)
                    }
                } else if highlightLeaving, activeMix[i].value > 0.001 {
                    // Scroll moved on: run the (already completed) highlight
                    // out quickly so the line blurs as it leaves.
                    activeMix[i].step(target: 0, response: 0.18, dampingRatio: transitionDamping, dt: dt)
                } else if targetMix <= 0, activeMix[i].value > 0.001 {
                    // The outgoing line drops its highlight immediately
                    // instead of fading back to the normal colour.
                    activeMix[i].snap(0)
                } else {
                    activeMix[i].step(target: targetMix, response: transitionResponse, dampingRatio: transitionDamping, dt: dt)
                }
            }
            // Rush the outgoing line's remaining sweep to its end: starts
            // `nexLyricsSweepRushLead` before the early scroll moves on, and
            // continues over the same 0.18 s as the quick highlight fade.
            // Lines with per-character glow/scale emphasis keep their own
            // sweep timing and don't rush ahead of the scroll.
            let hasEmphasis = block.mainRows.contains { row in
                row.range.contains { layout.quads[$0].emphasis != nil }
            }
            let rushLead = isFocused && rushAheadIndex > i && !hasEmphasis
            if dt <= 0 || snapVisuals {
                sweepRush[i] = 0
            } else if rushLead || (!isFocused && (highlightLeaving || sweepRush[i] > 0)) {
                sweepRush[i] = min(1, sweepRush[i] + dt / 0.18)
            } else if isFocused {
                sweepRush[i] = 0
            }
        }

        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        let fadeTop: Float = max(0.09, topFadeFraction)
        let fadeBottom: Float = 0.86
        // Glyph textures may be rasterised at an earlier scale while a resize
        // is in flight; sweep and glow distances convert through this ratio.
        let texPerLayout = texSupersample * layout.rasterScale / max(0.001, layout.scale)
        let featherLayout = 18 * layout.scale
        let featherPx = featherLayout * texPerLayout
        let glowRadiusPx = 6 * layout.scale * texPerLayout
        let margin: Float = 160 * layout.scale
        // Current peak EDR headroom of the display the view sits on: 1.0 when
        // the display has none (or is at maximum SDR brightness).
        let hdrHeadroom = Float(max(1, Double(view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)))

        // Hovered line grey background and interlude dots, drawn under glyphs.
        if let hoverPipeline {
            let padX = em
            let padY = 0.4 * em
            let radius = 0.25 * em
            let contentWidth = layout.width - layout.sidePad * 2
            var usingHoverPipeline = false
            for i in layout.blocks.indices {
                let alpha = Float(min(1, max(0, hoverAlpha[i].value))) * 0.0667
                guard alpha > 0.0005 else { continue }
                if !usingHoverPipeline {
                    encoder.setRenderPipelineState(hoverPipeline)
                    usingHoverPipeline = true
                }
                let block = layout.blocks[i]
                let scroll = Float(lineScroll[i].value)
                let blockScale = Float(lineScale[i].value)
                let anchorY = block.anchorY + blockShift(i) + scroll + reflowShift(i)
                let isDuet = block.lineIndex >= 0 && block.lineIndex < lines.count && lines[block.lineIndex].isDuet
                let lineAnchorX = isDuet ? layout.width - layout.sidePad : layout.sidePad
                let baseX = layout.sidePad - padX
                let baseY = block.topY - padY
                let baseW = contentWidth + padX * 2
                let baseH = block.height + padY * 2
                var uniforms = NexHoverUniforms(
                    rect: SIMD4<Float>(
                        lineAnchorX + (baseX - lineAnchorX) * blockScale,
                        anchorY + (baseY - block.anchorY) * blockScale,
                        baseW * blockScale,
                        baseH * blockScale
                    ),
                    params: SIMD4<Float>(radius * blockScale, alpha, viewportW, viewportH)
                )
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<NexHoverUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<NexHoverUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            if let dots = interludeDotSnapshot, dots.opacity > 0.001, interludeLayoutAnchor >= -1 {
                if !usingHoverPipeline {
                    encoder.setRenderPipelineState(hoverPipeline)
                    usingHoverPipeline = true
                }
                let dotD = 0.3 * em
                let gap = 0.18 * em
                let rowW = 3 * dotD + 2 * gap
                let scroll = Float(lineScroll.first?.value ?? scrollTarget)
                let topY: Float
                if interludeLayoutAnchor >= 0, interludeLayoutAnchor < layout.blocks.count {
                    let anchorBlock = layout.blocks[interludeLayoutAnchor]
                    topY = anchorBlock.topY + anchorBlock.height
                } else {
                    topY = 0
                }
                let centerY = topY + Float(interludeHeight * 0.5) + scroll
                let centerX = layout.sidePad + rowW * 0.5
                let dotScale = Float(dots.scale)
                let containerOpacity = Float(dots.opacity)
                let opacities: [Double] = [dots.dot0, dots.dot1, dots.dot2]
                for (j, dotOpacity) in opacities.enumerated() {
                    let alpha = Float(dotOpacity) * containerOpacity
                    guard alpha > 0.0005 else { continue }
                    let offsetX = (Float(j) - 1) * (dotD + gap) * dotScale
                    let diameter = dotD * dotScale
                    let rect = SIMD4<Float>(
                        centerX + offsetX - diameter * 0.5,
                        centerY - diameter * 0.5,
                        diameter,
                        diameter
                    )
                    var uniforms = NexHoverUniforms(
                        rect: rect,
                        params: SIMD4<Float>(diameter * 0.5, alpha, viewportW, viewportH)
                    )
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<NexHoverUniforms>.stride, index: 0)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<NexHoverUniforms>.stride, index: 0)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
            }
            if usingHoverPipeline {
                encoder.setRenderPipelineState(pipeline)
            }
        }

        // Blurred / plain pass.
        for i in layout.blocks.indices {
            let block = layout.blocks[i]
            let scroll = Float(lineScroll[i].value)
            let blockScale = Float(lineScale[i].value)
            let mix = layout.timed ? Float(min(1, max(0, activeMix[i].value))) : 0
            let bgFade = layout.timed ? Float(min(1, max(0, bgAlpha[i].value))) : 0
            let opacity = Float(blockOpacity[i].value)
            let blurPx = Float(max(0, blockBlur[i].value))
            let inactiveWeight = layout.timed ? max(0, 1 - mix) : 1
            // Translations stay dim (0.42) on every line, including the
            // active one; only the main lyric carries the highlight.
            let transOpacity: Float = 0.42
            // Blur follows distance only (not the highlight state), so a
            // translation does not sharpen/brighten when its line lights up
            // and blur/gray out again when it leaves.
            let transBlur = blurPx * 0.65
            let transLod = transBlur > 0.5 ? log2(max(1, transBlur * 0.85)) : 0
            let mainLod = blurPx > 0.5 ? log2(max(1, blurPx * 0.85)) : 0

            if showTranslations {
                for qi in block.transRange {
                    let quad = layout.quads[qi]
                    let frame = lineFrame(quad, block: block, index: i, scroll: scroll, scale: blockScale, layout: layout)
                    if frame.y + frame.w < -margin || frame.y > viewportH + margin { continue }
                    drawQuad(quad, frame: frame, mode: 1, opacity: transOpacity, lod: transLod, sigma: transBlur, sweep: SIMD4(0, 0, 0, 0), transform: SIMD4<Float>(1, 0, 1, 0), emphasis: SIMD4<Float>(0, 0, 0, 0), viewportW: viewportW, viewportH: viewportH, fadeTop: fadeTop, fadeBottom: fadeBottom, encoder: encoder)
                }
            }
            // Background vocals belong to the active line only (AMLL's
            // `bgWrapperActive`): they slide/scale in and fade over 0.3s, then
            // are hidden and their layout height is released.
            if bgFade > 0.005 {
                let bgSubOpacity = Float(0.43) * bgFade
                if showTranslations {
                    for qi in block.bgSubRange {
                        let quad = layout.quads[qi]
                        let frame = bgLineFrame(quad, block: block, index: i, scroll: scroll, scale: blockScale, layout: layout, progress: bgFade)
                        if frame.y + frame.w < -margin || frame.y > viewportH + margin { continue }
                        drawQuad(quad, frame: frame, mode: 1, opacity: bgSubOpacity, lod: transLod, sigma: transBlur, sweep: SIMD4(0, 0, 0, 0), transform: SIMD4<Float>(1, 0, 1, 0), emphasis: SIMD4<Float>(0, 0, 0, 0), viewportW: viewportW, viewportH: viewportH, fadeTop: fadeTop, fadeBottom: fadeBottom, encoder: encoder)
                    }
                }
            }
            if inactiveWeight > 0.005 && opacity > 0.005 {
                let weight = opacity * inactiveWeight
                for row in block.mainRows {
                    for qi in row.range {
                        let quad = layout.quads[qi]
                        let frame = lineFrame(quad, block: block, index: i, scroll: scroll, scale: blockScale, layout: layout)
                        if frame.y + frame.w < -margin || frame.y > viewportH + margin { continue }
                        let anim = layout.timed ? quadAnimation(quad, time: time, scale: layout.scale) : NexQuadAnimation()
                        drawQuad(quad, frame: frame, mode: 1, opacity: weight, lod: mainLod, sigma: blurPx, sweep: SIMD4(0, 0, 0, 0), transform: SIMD4<Float>(anim.scale, anim.lift, anim.scale, anim.offsetX), emphasis: SIMD4<Float>(0, 0, 0, 0), viewportW: viewportW, viewportH: viewportH, fadeTop: fadeTop, fadeBottom: fadeBottom, encoder: encoder)
                    }
                }
            }
        }

        // Active sweep + per-word float. A line that just stopped being active
        // keeps drawing its sweep pass while its activeMix fades out, so it
        // cross-fades into the blurred pass instead of vanishing first.
        if layout.timed {
            for i in layout.blocks.indices {
                let mix = Float(min(1, max(0, activeMix[i].value)))
                let block = layout.blocks[i]
                let bgFade = Float(min(1, max(0, bgAlpha[i].value)))
                let bgWordTimed = i < lines.count && !(lines[i].background?.words.isEmpty ?? true)
                let hasBg = i < lines.count && lines[i].background != nil && !block.bgRows.isEmpty && bgFade > 0.005
                guard mix > 0.005 || hasBg else { continue }
                let scroll = Float(lineScroll[i].value)
                let blockScale = Float(lineScale[i].value)
                let rush = Float(min(1, max(0, i < sweepRush.count ? sweepRush[i] : 0)))
                let rushEased = rush * rush * (3 - 2 * rush)
                // While the remaining words are rushed out before the scroll,
                // fast-forward the sweep clock to the end of the last word so
                // they still light up in word order (time-driven).
                var sweepTime = time
                if rushEased > 0, i < lines.count {
                    let lineEnd = lines[i].words.last?.end ?? lines[i].end ?? lines[i].start ?? time
                    let target = max(time, lineEnd - 0.1 + 0.001)
                    sweepTime = time + (target - time) * Double(rushEased)
                }
                if mix > 0.005 {
                    // Lines with word-level timings sweep word by word; plain LRC
                    // lines have no word timings and are highlighted as a whole.
                    let wordTimed = i < lines.count && !lines[i].words.isEmpty
                    for row in block.mainRows {
                        guard row.range.lowerBound < row.range.upperBound else { continue }
                        let fill: (Float, Float) = wordTimed
                            ? rowFillState(layout.quads, row: row, time: sweepTime, featherLayout: featherLayout)
                            : (layout.width, 0)
                        for qi in row.range {
                            let quad = layout.quads[qi]
                            let frame = lineFrame(quad, block: block, index: i, scroll: scroll, scale: blockScale, layout: layout)
                            if frame.y + frame.w < -160 || frame.y > viewportH + 160 { continue }
                            let localFill = quad.padTex + (fill.0 - quad.layoutStartX) * texPerLayout
                            let anim = quadAnimation(quad, time: sweepTime, scale: layout.scale)
                            let emphasisRadius = Float(min(0.12, (quad.emphasis?.blur ?? 0) * 0.12)) * mainFontPointSize * layout.scale
                            drawQuad(quad, frame: frame, mode: 0, opacity: mix, lod: 0, sigma: 0, sweep: SIMD4(localFill, featherPx, glowRadiusPx, fill.1 * mix), transform: SIMD4<Float>(anim.scale, anim.lift, anim.scale, anim.offsetX), emphasis: SIMD4<Float>(emphasisRadius, anim.glowAlpha, (i == activeIndex || i == scrollIndex) ? hdrHeadroom : 0, 0), viewportW: viewportW, viewportH: viewportH, fadeTop: fadeTop, fadeBottom: fadeBottom, encoder: encoder)
                        }
                    }
                }
                if hasBg {
                    // Background vocal lines always use the same sweep shader
                    // (word-by-word sweep) so their colour depends only on the
                    // lyric time, not on whether the line is currently active.
                    let bgMainOpacity = bgFade * 0.58
                    for row in block.bgRows {
                        guard row.range.lowerBound < row.range.upperBound else { continue }
                        let fill: (Float, Float) = bgWordTimed
                            ? rowFillState(layout.quads, row: row, time: sweepTime, featherLayout: featherLayout)
                            : (layout.width, 0)
                        for qi in row.range {
                            let quad = layout.quads[qi]
                            let frame = bgLineFrame(quad, block: block, index: i, scroll: scroll, scale: blockScale, layout: layout, progress: bgFade)
                            if frame.y + frame.w < -160 || frame.y > viewportH + 160 { continue }
                            let localFill = quad.padTex + (fill.0 - quad.layoutStartX) * texPerLayout
                            drawQuad(quad, frame: frame, mode: 0, opacity: bgMainOpacity, lod: 0, sigma: 0, sweep: SIMD4(localFill, featherPx, glowRadiusPx, fill.1), transform: SIMD4<Float>(1, 0, 1, 0), emphasis: SIMD4<Float>(0, 0, 0, 0), viewportW: viewportW, viewportH: viewportH, fadeTop: fadeTop, fadeBottom: fadeBottom, encoder: encoder)
                        }
                    }
                }
            }
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func lineFrame(_ quad: NexWordQuad, block: NexRenderBlock, index: Int, scroll: Float, scale: Float, layout: NexLyricsLayout) -> SIMD4<Float> {
        let isDuet = block.lineIndex >= 0 && block.lineIndex < lines.count && lines[block.lineIndex].isDuet
        let anchorX = isDuet ? layout.width - layout.sidePad : layout.sidePad
        let shift = blockShift(index)
        let anchorY = block.anchorY + shift + scroll + reflowShift(index)
        let x = anchorX + (quad.x - anchorX) * scale
        let y = anchorY + (quad.y - block.anchorY) * scale
        return SIMD4<Float>(x, y, quad.w * scale, quad.h * scale)
    }

    /// AMLL's background wrapper transform: `bgSlideY` hides it 80% upward
    /// (or downward when it sits above the main line) and scales 0.8 -> 1 as
    /// the line becomes active. Derived from the activeMix spring here.
    private func bgLineFrame(_ quad: NexWordQuad, block: NexRenderBlock, index: Int, scroll: Float, scale: Float, layout: NexLyricsLayout, progress: Float) -> SIMD4<Float> {
        let base = lineFrame(quad, block: block, index: index, scroll: scroll, scale: scale, layout: layout)
        guard block.bgGroupHeight > 0.5 else { return base }
        let p = min(1, max(0, progress))
        let bgScale = 0.8 + 0.2 * p
        let isDuet = block.lineIndex >= 0 && block.lineIndex < lines.count && lines[block.lineIndex].isDuet
        let lineAnchorX = isDuet ? layout.width - layout.sidePad : layout.sidePad
        let shift = blockShift(index)
        let blockAnchorScreenY = block.anchorY + shift + scroll + reflowShift(index)
        let originLayoutY = block.bgIsFirst ? block.bgTopY + block.bgGroupHeight : block.bgTopY
        let originScreenY = blockAnchorScreenY + (originLayoutY - block.anchorY) * scale
        let hiddenOffset = (block.bgIsFirst ? block.bgGroupHeight : -block.bgGroupHeight) * scale
        let offY = (1 - p) * hiddenOffset
        let x = lineAnchorX + (base.x - lineAnchorX) * bgScale
        let y = originScreenY + (base.y - originScreenY) * bgScale + offY
        return SIMD4<Float>(x, y, base.z * bgScale, base.w * bgScale)
    }

    private func rowFillState(_ quads: [NexWordQuad], row: NexRowSpan, time: Double, featherLayout: Float) -> (Float, Float) {
        let first = quads[row.range.lowerBound]
        let last = quads[row.range.upperBound - 1]
        let t = time + 0.1 // animationHeadstart
        var head = first.layoutStartX - featherLayout
        var glow: Float = 0
        var finished = false
        var qi = row.range.lowerBound
        while qi < row.range.upperBound {
            let word = quads[qi]
            // Character quads of an emphasized word share its timing: sweep
            // across the whole word instead of treating each character as a
            // separate word (which would keep the rest of the word dark until
            // the word ends and then jump).
            var endQi = qi
            while endQi + 1 < row.range.upperBound,
                  abs(quads[endQi + 1].start - word.start) < 0.0001,
                  abs(quads[endQi + 1].end - word.end) < 0.0001 {
                endQi += 1
            }
            let wordEndX = quads[endQi].layoutEndX
            if t >= word.end {
                head = wordEndX
                if endQi == row.range.upperBound - 1 { finished = true }
                qi = endQi + 1
            } else if t >= word.start {
                let span = max(0.04, word.end - word.start)
                let fraction = Float(min(1, max(0, (t - word.start) / span)))
                head = word.layoutStartX + (wordEndX - word.layoutStartX) * fraction
                glow = 0.25 + 0.75 * Float(sin(Double(fraction) * Double.pi))
                break
            } else {
                break
            }
        }
        if finished {
            let progress = Float(min(1, max(0, (t - last.end) / 0.25)))
            let eased = progress * progress * (3 - 2 * progress)
            let edge = last.layoutEndX + featherLayout * 2
            head = last.layoutEndX + (edge - last.layoutEndX) * eased
            glow = (1 - eased) * 0.4
        }
        return (max(0, head), glow)
    }

    private func drawQuad(
        _ quad: NexWordQuad,
        frame: SIMD4<Float>,
        mode: Float,
        opacity: Float,
        lod: Float,
        sigma: Float,
        sweep: SIMD4<Float>,
        transform: SIMD4<Float>,
        emphasis: SIMD4<Float>,
        viewportW: Float,
        viewportH: Float,
        fadeTop: Float,
        fadeBottom: Float,
        encoder: MTLRenderCommandEncoder
    ) {
        var uniforms = NexRowUniforms(
            frame: frame,
            texInfo: SIMD4<Float>(quad.texW, quad.texH, mode, opacity),
            sweep: sweep,
            blur: SIMD4<Float>(lod, sigma, 1, 0),
            viewport: SIMD4<Float>(viewportW, viewportH, fadeTop, fadeBottom),
            transform: transform,
            emphasis: emphasis
        )
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<NexRowUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<NexRowUniforms>.stride, index: 0)
        encoder.setFragmentTexture(quad.texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func rebuildLayout(width: Float, height: Float, scale: Float, sidePad: Float, activeIndex: Int, time: Double, expandedBackgroundLine: Int? = nil, scrollIndex: Int = -1) {
        let builder = NexLayoutBuilder(device: device, width: width, scale: scale, sidePad: sidePad, supersample: texSupersample, cache: glyphCache)
        let built = builder.build(lines: lines, expandedBackgroundLine: expandedBackgroundLine, showTranslations: showTranslations)
        let previous = layout
        let canPreserve = !resetLayoutMotion
            && previous != nil
            && previous!.timed == built.timed
            && previous!.blocks.count == built.blocks.count
            && lineScroll.count == built.blocks.count
            && lineScale.count == built.blocks.count
            && activeMix.count == built.blocks.count
            && sweepRush.count == built.blocks.count
            && bgAlpha.count == built.blocks.count
            && blockOpacity.count == built.blocks.count
            && blockBlur.count == built.blocks.count
            && hoverAlpha.count == built.blocks.count
        let translationsChanged = layoutShowTranslations != showTranslations
        layout = built
        layoutShowTranslations = showTranslations
        resetLayoutMotion = false
        if canPreserve, let previous {
            if previous.expandedBackgroundLine != built.expandedBackgroundLine {
                // Expanding/collapsing a background vocal changes the flow
                // heights of the following lines. Carry each line's own
                // anchor delta so nothing jumps, then let the scroll springs
                // animate to the new targets (smooth height release).
                let count = min(previous.blocks.count, built.blocks.count)
                for i in 0..<count {
                    let delta = Double(previous.blocks[i].anchorY - built.blocks[i].anchorY)
                    if abs(delta) > 0.0001 {
                        lineScroll[i].shift(by: delta)
                    }
                }
                if built.timed, activeIndex >= 0, activeIndex < count {
                    lastScrollTarget += Double(previous.blocks[activeIndex].anchorY - built.blocks[activeIndex].anchorY)
                }
                return
            }
            if translationsChanged {
                // Showing/hiding translations changes every block's flow
                // height. Shift all scroll springs by the focused line's
                // anchor delta so that line stays put, then give every line
                // the residual offset that puts it back at its old position:
                // the springs decay that offset to zero, sliding the list
                // smoothly into its new heights.
                let count = min(previous.blocks.count, built.blocks.count)
                let focus = (built.timed && scrollIndex >= 0 && scrollIndex < count) ? scrollIndex : activeIndex
                if built.timed, focus >= 0, focus < count {
                    let delta = Double(previous.blocks[focus].anchorY - built.blocks[focus].anchorY)
                    for i in lineScroll.indices {
                        lineScroll[i].shift(by: delta)
                    }
                    lastScrollTarget += delta
                    if reflowOffset.count != built.blocks.count {
                        reflowOffset = Array(repeating: NexMetalSpring(), count: built.blocks.count)
                    }
                    for i in built.blocks.indices {
                        let residual = i < count
                            ? Double(previous.blocks[i].anchorY - built.blocks[i].anchorY) - delta
                            : 0
                        reflowOffset[i].snap(residual)
                    }
                }
                return
            }
            // A window resize changes the wrap and anchors; carry the running
            // springs along by the active line's anchor delta so the lyrics
            // stay where they are instead of snapping and bouncing.
            if built.timed, activeIndex >= 0, activeIndex < built.blocks.count {
                let shift = Double(previous.blocks[activeIndex].anchorY - built.blocks[activeIndex].anchorY)
                if abs(shift) > 0.0001 {
                    for i in lineScroll.indices {
                        lineScroll[i].shift(by: shift)
                    }
                    lastScrollTarget += shift
                }
            }
            return
        }
        activeMix = Array(repeating: NexMetalSpring(), count: built.blocks.count)
        reflowOffset = Array(repeating: NexMetalSpring(), count: built.blocks.count)
        sweepRush = Array(repeating: 0, count: built.blocks.count)
        bgAlpha = Array(repeating: NexMetalSpring(), count: built.blocks.count)
        blockOpacity = Array(repeating: NexMetalSpring(), count: built.blocks.count)
        blockBlur = Array(repeating: NexMetalSpring(), count: built.blocks.count)
        hoverAlpha = Array(repeating: NexMetalSpring(), count: built.blocks.count)
        let targetY = focalY(for: height)
        let initialScroll: Double
        if built.timed, activeIndex >= 0, activeIndex < built.blocks.count {
            initialScroll = Double(targetY - (built.blocks[activeIndex].anchorY + blockShift(activeIndex)))
        } else {
            initialScroll = Double(64 * scale)
        }
        let policy = scrollPolicy(time: time, activeIndex: activeIndex, seeking: false)
        scrollStiffness = policy.stiffness
        scrollDamping = policy.damping
        lineScroll = Array(repeating: NexScrollSpring(), count: built.blocks.count)
        lineScale = Array(repeating: NexScrollSpring(), count: built.blocks.count)
        for i in built.blocks.indices {
            lineScroll[i].setParams(stiffness: policy.stiffness, damping: policy.damping, mass: scrollMass)
            lineScroll[i].snap(initialScroll)
            lineScale[i].setParams(stiffness: scaleStiffness, damping: scaleDamping, mass: scaleMass)
            lineScale[i].snap(built.timed ? (i == activeIndex ? 1.0 : 0.97) : 1.0)
        }
        lineScrollInitialized = true
        lastScrollTarget = initialScroll
        lastScalePlaying = playing
        lastActiveIndex = activeIndex
        for i in built.blocks.indices {
            let block = built.blocks[i]
            hoverAlpha[i].snap(0)
            if !built.timed {
                activeMix[i].snap(0)
                blockOpacity[i].snap(0.82)
                blockBlur[i].snap(0)
                continue
            }
            let isActive = i == activeIndex
            let distPx = abs((block.anchorY + blockShift(i) + Float(lineScroll[i].value)) - targetY)
            let distPt = distPx / max(1, scale)
            activeMix[i].snap(isActive ? 1 : 0)
            bgAlpha[i].snap(isActive ? 1 : 0)
            blockOpacity[i].snap(isActive ? 1 : Double(min(0.60, max(0.22, 0.56 - distPt * 0.00095))))
            blockBlur[i].snap(isActive ? 0 : Double(min(6.0, max(0.9, distPt * 0.022))) * Double(scale))
        }
    }
}

private struct NexMetalToken {
    let text: String
    let start: Double
    let end: Double
    let emphasis: NexEmphasisSeed?
}

private struct NexEmphasisSeed {
    let duration: Double
    let amount: Double
    let blur: Double
    let chars: [String]
    let charOffset: Int
    let charCount: Int
}

/// Whether every character of `text` is CJK (AMLL's `isCJK`).
private func nexMetalIsCJK(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    for ch in trimmed {
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        let unified = (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v) || (0x20000...0x2A6DF).contains(v)
            || (0x2A700...0x2EBEF).contains(v) || (0x30000...0x323AF).contains(v)
        if !(unified || (0x0800...0x9FFC).contains(v)) { return false }
    }
    return true
}

/// AMLL's `chunkAndSplitLyricWords` + `shouldEmphasize` +
/// `calculateEmphasizeParams`: adjacent non-CJK words without a separating
/// space are merged into one emphasis chunk. A chunk held for at least one
/// second (CJK; or 2...7 characters otherwise) gets the staggered
/// per-character glow/scale and bounce-float animation, while each original
/// timed span keeps its own sweep timing.
private func nexChunkEmphasisSeeds(for words: [NexLyricWord]) -> [NexEmphasisSeed?] {
    var seeds = [NexEmphasisSeed?](repeating: nil, count: words.count)
    guard !words.isEmpty else { return seeds }
    var chunks: [[Int]] = []
    var current: [Int] = []
    func flush() {
        if !current.isEmpty {
            chunks.append(current)
            current = []
        }
    }
    for idx in words.indices {
        let trimmed = words[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            flush()
            continue
        }
        if nexMetalIsCJK(trimmed) {
            flush()
            chunks.append([idx])
        } else {
            current.append(idx)
        }
        if words[idx].text.last?.isWhitespace == true {
            flush()
        }
    }
    flush()
    let lastLineText = words.last?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    for chunk in chunks where !chunk.isEmpty {
        let mergedText = chunk.map { words[$0].text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined()
        guard !mergedText.isEmpty else { continue }
        let mergedStart = chunk.map { words[$0].start }.min() ?? 0
        let mergedEnd = chunk.map { words[$0].end }.max() ?? mergedStart
        let durationMs = max(0, (mergedEnd - mergedStart) * 1000)
        let charCount = mergedText.count
        let emphasized: Bool
        if nexMetalIsCJK(mergedText) {
            emphasized = chunk.contains { idx in
                (words[idx].end - words[idx].start) * 1000 >= 1000
            }
        } else {
            emphasized = durationMs >= 1000 && charCount > 1 && charCount <= 7
        }
        guard emphasized else { continue }
        let isLastWord = !lastLineText.isEmpty && mergedText.contains(lastLineText)
        var du = max(1000.0, durationMs)
        var amount = du / 2000
        amount = amount > 1 ? sqrt(amount) : pow(amount, 3)
        var blur = du / 3000
        blur = blur > 1 ? sqrt(blur) : pow(blur, 3)
        amount *= 0.6
        blur *= 0.5
        if isLastWord {
            amount *= 1.6
            blur *= 1.5
            du *= 1.2
        }
        amount = min(1.2, amount)
        blur = min(0.8, blur)
        let wordChars = chunk.map {
            words[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).map { String($0) }
        }
        let totalChars = wordChars.reduce(0) { $0 + $1.count }
        guard totalChars > 0 else { continue }
        var offset = 0
        for (ci, idx) in chunk.enumerated() {
            let chars = wordChars[ci]
            guard !chars.isEmpty else { continue }
            seeds[idx] = NexEmphasisSeed(
                duration: du / 1000,
                amount: amount,
                blur: blur,
                chars: chars,
                charOffset: offset,
                charCount: totalChars
            )
            offset += chars.count
        }
    }
    return seeds
}

private enum NexGlyphStyle: Hashable {
    case main
    case translation
    case background
    case backgroundSub
}

private struct NexGlyphKey: Hashable {
    let text: String
    let style: NexGlyphStyle
}

/// A rasterised word, kept in units of the scale it was rasterised at so it
/// can be re-laid out at another scale without being redrawn.
private struct NexGlyphInfo {
    let texture: MTLTexture
    let texW: Float
    let texH: Float
    let padTex: Float
    let padUnits: CGFloat
    let wUnits: CGFloat
    let hUnits: CGFloat
    let glyphWidthUnits: CGFloat
}

/// Rasterised word glyphs outlive a single layout pass: during a window
/// resize the lyrics scale and re-wrap, and the cached textures are reused
/// (drawn at the new size) instead of being rasterised and uploaded on every
/// resize tick. Once the resize settles the cache is refreshed at the final
/// scale so the glyphs are crisp again.
private final class NexGlyphCache {
    var entries: [NexGlyphKey: NexGlyphInfo] = [:]
    var rasterScale: Float = 0
    var spaceUnits: [NexGlyphStyle: CGFloat] = [:]
}

private final class NexLayoutBuilder {
    let device: MTLDevice
    let width: Float
    let scale: Float
    let ss: Float
    let rasterScale: Float

    private let cache: NexGlyphCache
    private let sidePad: CGFloat
    private let sidePadPx: Float
    private let mainRowHeight: CGFloat
    private let transRowHeight: CGFloat
    private let bgRowHeight: CGFloat
    private let bgSubRowHeight: CGFloat
    private let rowGap: CGFloat
    private let transGap: CGFloat
    private let bgGap: CGFloat
    private let bgSubGap: CGFloat
    private let blockGap: CGFloat
    private let rasterPad: CGFloat
    private let rasterMainFont: NSFont
    private let rasterTransFont: NSFont
    private let rasterBgFont: NSFont
    private let rasterBgSubFont: NSFont
    private let rasterMainRowHeight: CGFloat
    private let rasterTransRowHeight: CGFloat
    private let rasterBgRowHeight: CGFloat
    private let rasterBgSubRowHeight: CGFloat
    private let rasterMainDescent: CGFloat
    private let rasterTransDescent: CGFloat
    private let rasterBgDescent: CGFloat
    private let rasterBgSubDescent: CGFloat
    private var textures: [MTLTexture] = []

    private struct RowWord {
        let glyph: NexGlyphInfo
        let advance: CGFloat
        let start: Double
        let end: Double
        let emphasis: NexEmphasis?
    }

    private struct RowDraft {
        let words: [RowWord]
        let advance: CGFloat
    }

    init(device: MTLDevice, width: Float, scale: Float, sidePad: Float, supersample: Float, cache: NexGlyphCache) {
        self.device = device
        self.width = width
        self.scale = scale
        self.ss = supersample
        self.cache = cache
        if cache.entries.isEmpty {
            cache.rasterScale = scale
            cache.spaceUnits.removeAll()
        }
        let r = cache.rasterScale > 0 ? cache.rasterScale : scale
        self.rasterScale = r
        let s = CGFloat(scale)
        let rs = CGFloat(r)
        let sup = CGFloat(supersample)
        self.sidePad = CGFloat(sidePad)
        self.sidePadPx = sidePad
        let mainFont = NSFont.systemFont(ofSize: 30 * s, weight: .bold)
        let transFont = NSFont.systemFont(ofSize: 14.5 * s, weight: .semibold)
        let bgFont = NSFont.systemFont(ofSize: 21 * s, weight: .bold)
        let bgSubFont = NSFont.systemFont(ofSize: 10.5 * s, weight: .semibold)
        self.mainRowHeight = ceil(mainFont.ascender - mainFont.descender + mainFont.leading) + ceil(2 * s)
        self.transRowHeight = ceil(transFont.ascender - transFont.descender + transFont.leading) + ceil(2 * s)
        self.bgRowHeight = ceil(bgFont.ascender - bgFont.descender + bgFont.leading) + ceil(2 * s)
        self.bgSubRowHeight = ceil(bgSubFont.ascender - bgSubFont.descender + bgSubFont.leading) + ceil(2 * s)
        self.rowGap = ceil(3 * s)
        self.transGap = ceil(7 * s)
        self.bgGap = ceil(6 * s)
        self.bgSubGap = ceil(4 * s)
        self.blockGap = 25 * s
        self.rasterPad = ceil(8 * rs * sup)
        let rasterMainFont = NSFont.systemFont(ofSize: 30 * rs * sup, weight: .bold)
        let rasterTransFont = NSFont.systemFont(ofSize: 14.5 * rs * sup, weight: .semibold)
        let rasterBgFont = NSFont.systemFont(ofSize: 21 * rs * sup, weight: .bold)
        let rasterBgSubFont = NSFont.systemFont(ofSize: 10.5 * rs * sup, weight: .semibold)
        self.rasterMainFont = rasterMainFont
        self.rasterTransFont = rasterTransFont
        self.rasterBgFont = rasterBgFont
        self.rasterBgSubFont = rasterBgSubFont
        let rasterMainLayoutFont = NSFont.systemFont(ofSize: 30 * rs, weight: .bold)
        let rasterTransLayoutFont = NSFont.systemFont(ofSize: 14.5 * rs, weight: .semibold)
        let rasterBgLayoutFont = NSFont.systemFont(ofSize: 21 * rs, weight: .bold)
        let rasterBgSubLayoutFont = NSFont.systemFont(ofSize: 10.5 * rs, weight: .semibold)
        self.rasterMainRowHeight = ceil(rasterMainLayoutFont.ascender - rasterMainLayoutFont.descender + rasterMainLayoutFont.leading) + ceil(2 * rs)
        self.rasterTransRowHeight = ceil(rasterTransLayoutFont.ascender - rasterTransLayoutFont.descender + rasterTransLayoutFont.leading) + ceil(2 * rs)
        self.rasterBgRowHeight = ceil(rasterBgLayoutFont.ascender - rasterBgLayoutFont.descender + rasterBgLayoutFont.leading) + ceil(2 * rs)
        self.rasterBgSubRowHeight = ceil(rasterBgSubLayoutFont.ascender - rasterBgSubLayoutFont.descender + rasterBgSubLayoutFont.leading) + ceil(2 * rs)
        self.rasterMainDescent = ceil(-rasterMainFont.descender)
        self.rasterTransDescent = ceil(-rasterTransFont.descender)
        self.rasterBgDescent = ceil(-rasterBgFont.descender)
        self.rasterBgSubDescent = ceil(-rasterBgSubFont.descender)
        let fontForSpace: (NexGlyphStyle) -> NSFont = { style in
            switch style {
            case .main: return rasterMainFont
            case .translation: return rasterTransFont
            case .background: return rasterBgFont
            case .backgroundSub: return rasterBgSubFont
            }
        }
        for style in [NexGlyphStyle.main, .translation, .background, .backgroundSub] {
            if cache.spaceUnits[style] == nil {
                cache.spaceUnits[style] = nexMetalMeasure(" ", font: fontForSpace(style)).0 / sup / rs
            }
        }
    }

    private func rowHeight(for style: NexGlyphStyle) -> CGFloat {
        switch style {
        case .main: return mainRowHeight
        case .translation: return transRowHeight
        case .background: return bgRowHeight
        case .backgroundSub: return bgSubRowHeight
        }
    }

    func build(lines: [NexLyricLine], expandedBackgroundLine: Int?, showTranslations: Bool = true) -> NexLyricsLayout {
        let timed = lines.first?.start != nil
        let contentWidth = max(40, CGFloat(width) - sidePad * 2)
        // Apple Music / AMLL duet layout: when any line is a duet line, left
        // lines reserve 15% on the right and right lines reserve 15% on the
        // left, with right lines aligned to the right edge.
        let hasDuet = lines.contains { $0.isDuet }
        let duetInset = hasDuet ? contentWidth * 0.15 : 0
        let lineMaxWidth = max(40, contentWidth - duetInset)
        let duetRightEdge = sidePad + contentWidth
        var blocks: [NexRenderBlock] = []
        var quads: [NexWordQuad] = []
        var cursor: CGFloat = 0
        let s = CGFloat(scale)
        let mainSpace: CGFloat = (cache.spaceUnits[.main] ?? 0) * s
        let transSpace: CGFloat = (cache.spaceUnits[.translation] ?? 0) * s
        let bgSpace: CGFloat = (cache.spaceUnits[.background] ?? 0) * s
        let bgSubSpace: CGFloat = (cache.spaceUnits[.backgroundSub] ?? 0) * s

        for (lineIndex, line) in lines.enumerated() {
            let isDuet = line.isDuet
            var mainTokens: [NexMetalToken] = []
            if !line.words.isEmpty {
                let emphasisSeeds = nexChunkEmphasisSeeds(for: line.words)
                mainTokens = line.words.enumerated().map { index, word in
                    NexMetalToken(
                        text: word.text,
                        start: word.start,
                        end: word.end,
                        emphasis: emphasisSeeds[index]
                    )
                }
            } else if !line.text.isEmpty {
                mainTokens = nexMetalJoinTokens(line.text).map { NexMetalToken(text: $0, start: 0, end: 0, emphasis: nil) }
            }
            let mainDrafts = wrap(tokens: mainTokens, style: .main, spaceWidth: mainSpace, maxWidth: lineMaxWidth)
            let mainHeight: CGFloat = mainDrafts.isEmpty ? 0 : CGFloat(mainDrafts.count) * mainRowHeight + CGFloat(max(0, mainDrafts.count - 1)) * rowGap

            var subDrafts: [RowDraft] = []
            if showTranslations {
                if let translation = line.translation, !translation.isEmpty {
                    let tokens = nexMetalJoinTokens(translation).map { NexMetalToken(text: $0, start: 0, end: 0, emphasis: nil) }
                    subDrafts += wrap(tokens: tokens, style: .translation, spaceWidth: transSpace, maxWidth: lineMaxWidth)
                }
                if let romanization = line.romanization, !romanization.isEmpty {
                    let tokens = nexMetalJoinTokens(romanization).map { NexMetalToken(text: $0, start: 0, end: 0, emphasis: nil) }
                    subDrafts += wrap(tokens: tokens, style: .translation, spaceWidth: transSpace, maxWidth: lineMaxWidth)
                }
            }
            let subHeight: CGFloat = subDrafts.isEmpty ? 0 : transGap + CGFloat(subDrafts.count) * transRowHeight + CGFloat(max(0, subDrafts.count - 1)) * rowGap

            // Background vocal (TTML `ttm:role="x-bg"`): smaller, 0.58 opacity,
            // placed below the main group unless its first word starts before
            // the main vocal (AMLL `isBgFirst`).
            var bgTokens: [NexMetalToken] = []
            if let bg = line.background {
                if !bg.words.isEmpty {
                    bgTokens = bg.words.map { NexMetalToken(text: $0.text, start: $0.start, end: $0.end, emphasis: nil) }
                } else if !bg.text.isEmpty {
                    let start = bg.start ?? 0
                    let end = bg.end ?? start + 1
                    bgTokens = nexMetalJoinTokens(bg.text).map { NexMetalToken(text: $0, start: start, end: end, emphasis: nil) }
                }
            }
            let bgDrafts = bgTokens.isEmpty ? [] : wrap(tokens: bgTokens, style: .background, spaceWidth: bgSpace, maxWidth: lineMaxWidth)
            let bgHeight: CGFloat = bgDrafts.isEmpty ? 0 : CGFloat(bgDrafts.count) * bgRowHeight + CGFloat(max(0, bgDrafts.count - 1)) * rowGap
            var bgSubDrafts: [RowDraft] = []
            if showTranslations, let bg = line.background {
                if let translation = bg.translation, !translation.isEmpty {
                    let tokens = nexMetalJoinTokens(translation).map { NexMetalToken(text: $0, start: 0, end: 0, emphasis: nil) }
                    bgSubDrafts += wrap(tokens: tokens, style: .backgroundSub, spaceWidth: bgSubSpace, maxWidth: lineMaxWidth)
                }
                if let romanization = bg.romanization, !romanization.isEmpty {
                    let tokens = nexMetalJoinTokens(romanization).map { NexMetalToken(text: $0, start: 0, end: 0, emphasis: nil) }
                    bgSubDrafts += wrap(tokens: tokens, style: .backgroundSub, spaceWidth: bgSubSpace, maxWidth: lineMaxWidth)
                }
            }
            let bgSubHeight: CGFloat = bgSubDrafts.isEmpty ? 0 : bgSubGap + CGFloat(bgSubDrafts.count) * bgSubRowHeight + CGFloat(max(0, bgSubDrafts.count - 1)) * rowGap
            let hasBg = !bgDrafts.isEmpty
            let bgGroupHeight = bgHeight + bgSubHeight
            let mainGroupHeight = mainHeight + subHeight
            let groupGap = hasBg ? bgGap : 0
            let bgFirst: Bool = {
                guard let bg = line.background, hasBg else { return false }
                let bgStart = bg.words.first?.start ?? bg.start ?? 0
                let mainStart = line.words.first?.start ?? line.start ?? 0
                return bgStart > 0 && mainStart > 0 && bgStart < mainStart
            }()
            let blockTop = cursor
            // AMLL only reserves background-vocal height while its line is
            // active (`bgWrapperActive` is relative; otherwise it is absolute
            // and collapses out of the flow).
            let expandsBg = hasBg && expandedBackgroundLine == lineIndex
            let mainTop: CGFloat
            let bgTop: CGFloat
            let blockHeight: CGFloat
            if expandsBg {
                mainTop = bgFirst ? blockTop + bgGroupHeight + groupGap : blockTop
                bgTop = bgFirst ? blockTop : blockTop + mainGroupHeight + groupGap
                blockHeight = mainGroupHeight + bgGroupHeight + groupGap
            } else if hasBg {
                mainTop = blockTop
                bgTop = bgFirst ? blockTop - bgGroupHeight - groupGap : blockTop + mainGroupHeight + groupGap
                blockHeight = mainGroupHeight
            } else {
                mainTop = blockTop
                bgTop = blockTop
                blockHeight = mainGroupHeight
            }

            var mainRows: [NexRowSpan] = []
            var rowTop = mainTop
            for draft in mainDrafts {
                let start = quads.count
                var textX = isDuet ? max(sidePad, duetRightEdge - draft.advance) : sidePad
                for word in draft.words {
                    if let quad = makeQuad(word: word, textX: textX, rowTop: rowTop, style: .main) {
                        quads.append(quad)
                    }
                    textX += word.advance
                }
                mainRows.append(NexRowSpan(range: start..<quads.count))
                rowTop += mainRowHeight + rowGap
            }
            let transStart = quads.count
            if !subDrafts.isEmpty {
                var tTop = mainTop + mainHeight + transGap
                for draft in subDrafts {
                    var textX = isDuet ? max(sidePad, duetRightEdge - draft.advance) : sidePad
                    for word in draft.words {
                        if let quad = makeQuad(word: word, textX: textX, rowTop: tTop, style: .translation) {
                            quads.append(quad)
                        }
                        textX += word.advance
                    }
                    tTop += transRowHeight + rowGap
                }
            }
            let transEnd = quads.count

            var bgRows: [NexRowSpan] = []
            var bgCursor = bgTop
            for draft in bgDrafts {
                let start = quads.count
                var textX = isDuet ? max(sidePad, duetRightEdge - draft.advance) : sidePad
                for word in draft.words {
                    if let quad = makeQuad(word: word, textX: textX, rowTop: bgCursor, style: .background) {
                        quads.append(quad)
                    }
                    textX += word.advance
                }
                bgRows.append(NexRowSpan(range: start..<quads.count))
                bgCursor += bgRowHeight + rowGap
            }
            let bgSubStart = quads.count
            if !bgSubDrafts.isEmpty {
                var tTop = bgTop + bgHeight + bgSubGap
                for draft in bgSubDrafts {
                    var textX = isDuet ? max(sidePad, duetRightEdge - draft.advance) : sidePad
                    for word in draft.words {
                        if let quad = makeQuad(word: word, textX: textX, rowTop: tTop, style: .backgroundSub) {
                            quads.append(quad)
                        }
                        textX += word.advance
                    }
                    tTop += bgSubRowHeight + rowGap
                }
            }
            let bgSubEnd = quads.count

            blocks.append(NexRenderBlock(
                lineIndex: lineIndex,
                topY: Float(blockTop),
                height: Float(blockHeight),
                anchorY: Float(mainTop + mainHeight * 0.5),
                mainRows: mainRows,
                transRange: transStart..<transEnd,
                bgRows: bgRows,
                bgSubRange: bgSubStart..<bgSubEnd,
                bgTopY: Float(bgTop),
                bgGroupHeight: Float(hasBg ? bgGroupHeight : 0),
                bgIsFirst: hasBg && bgFirst
            ))
            cursor += blockHeight + blockGap
        }

        if !textures.isEmpty, let commandBuffer = device.makeCommandQueue()?.makeCommandBuffer(), let blit = commandBuffer.makeBlitCommandEncoder() {
            for texture in textures { blit.generateMipmaps(for: texture) }
            blit.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }
        return NexLyricsLayout(blocks: blocks, quads: quads, timed: timed, scale: scale, rasterScale: rasterScale, sidePad: sidePadPx, width: width, lineCount: lines.count, expandedBackgroundLine: expandedBackgroundLine)
    }

    private func wrap(tokens: [NexMetalToken], style: NexGlyphStyle, spaceWidth: CGFloat, maxWidth: CGFloat) -> [RowDraft] {
        var rows: [RowDraft] = []
        var current: [RowWord] = []
        var x: CGFloat = 0
        let layoutScale = CGFloat(scale)
        for token in tokens {
            let trimmed = token.text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let trailingSpace = token.text.last?.isWhitespace == true
            if let seed = token.emphasis {
                // Emphasized (sustained) words are laid out per grapheme so
                // each character can carry the staggered glow/float animation.
                var pieces: [NexGlyphInfo] = []
                var total: CGFloat = 0
                for ch in seed.chars {
                    guard let info = glyph(text: ch, style: style) else { continue }
                    pieces.append(info)
                    total += info.glyphWidthUnits * layoutScale
                }
                let advance = total + (trailingSpace ? spaceWidth : 0)
                if !current.isEmpty && x + total > maxWidth + 0.5 {
                    rows.append(RowDraft(words: current, advance: x))
                    current = []
                    x = 0
                }
                let count = pieces.count
                for i in pieces.indices {
                    let extra = (i == count - 1 && trailingSpace) ? spaceWidth : 0
                    let emphasis = NexEmphasis(
                        charIndex: seed.charOffset + i,
                        charCount: seed.charCount,
                        duration: seed.duration,
                        amount: seed.amount,
                        blur: seed.blur
                    )
                    current.append(RowWord(
                        glyph: pieces[i],
                        advance: pieces[i].glyphWidthUnits * layoutScale + extra,
                        start: token.start,
                        end: token.end,
                        emphasis: emphasis
                    ))
                }
                x += advance
                continue
            }
            guard let info = glyph(text: trimmed, style: style) else { continue }
            let glyphWidth = info.glyphWidthUnits * layoutScale
            let advance = glyphWidth + (trailingSpace ? spaceWidth : 0)
            if !current.isEmpty && x + glyphWidth > maxWidth + 0.5 {
                rows.append(RowDraft(words: current, advance: x))
                current = []
                x = 0
            }
            current.append(RowWord(glyph: info, advance: advance, start: token.start, end: token.end, emphasis: nil))
            x += advance
        }
        if !current.isEmpty { rows.append(RowDraft(words: current, advance: x)) }
        return rows
    }

    /// Measures and rasterises a word once, keeping the result in the glyph
    /// cache for later layout passes (including window resizes).
    private func glyph(text: String, style: NexGlyphStyle) -> NexGlyphInfo? {
        let key = NexGlyphKey(text: text, style: style)
        if let cached = cache.entries[key] { return cached }
        let font: NSFont
        let rowHeight: CGFloat
        let descent: CGFloat
        switch style {
        case .main:
            font = rasterMainFont
            rowHeight = rasterMainRowHeight
            descent = rasterMainDescent
        case .translation:
            font = rasterTransFont
            rowHeight = rasterTransRowHeight
            descent = rasterTransDescent
        case .background:
            font = rasterBgFont
            rowHeight = rasterBgRowHeight
            descent = rasterBgDescent
        case .backgroundSub:
            font = rasterBgSubFont
            rowHeight = rasterBgSubRowHeight
            descent = rasterBgSubDescent
        }
        let sup = CGFloat(ss)
        let rs = CGFloat(rasterScale)
        let (glyphWidthTex, line) = nexMetalMeasure(text, font: font)
        let widthPx = max(1, Int(ceil(glyphWidthTex + rasterPad * 2)))
        let heightPx = max(1, Int(ceil(rowHeight * sup + rasterPad * 2)))
        var bytes = [UInt8](repeating: 0, count: widthPx * heightPx)
        let gray = CGColorSpaceCreateDeviceGray()
        let drawn: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: widthPx, height: heightPx, bitsPerComponent: 8, bytesPerRow: widthPx, space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: widthPx, height: heightPx))
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(false)
            ctx.setShouldSmoothFonts(false)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: rasterPad, y: rasterPad + descent)
            CTLineDraw(line, ctx)
            return true
        }
        guard drawn else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: widthPx, height: heightPx, mipmapped: true)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        bytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, widthPx, heightPx), mipmapLevel: 0, withBytes: base, bytesPerRow: widthPx)
            }
        }
        textures.append(texture)
        let info = NexGlyphInfo(
            texture: texture,
            texW: Float(widthPx),
            texH: Float(heightPx),
            padTex: Float(rasterPad),
            padUnits: rasterPad / sup / rs,
            wUnits: (CGFloat(widthPx) / sup) / rs,
            hUnits: (CGFloat(heightPx) / sup) / rs,
            glyphWidthUnits: (glyphWidthTex / sup) / rs
        )
        cache.entries[key] = info
        return info
    }

    private func makeQuad(word: RowWord, textX: CGFloat, rowTop: CGFloat, style: NexGlyphStyle) -> NexWordQuad? {
        let info = word.glyph
        let s = CGFloat(scale)
        let padLayout = info.padUnits * s
        return NexWordQuad(
            texture: info.texture,
            texW: info.texW,
            texH: info.texH,
            padTex: info.padTex,
            x: Float(textX - padLayout),
            y: Float(rowTop - padLayout),
            w: Float(info.wUnits * s),
            h: Float(info.hUnits * s),
            layoutStartX: Float(textX),
            layoutEndX: Float(textX + info.glyphWidthUnits * s),
            start: word.start,
            end: word.end,
            isTranslation: style != .main,
            emphasis: word.emphasis
        )
    }
}

/// Lets the lyrics layer show values above SDR white as EDR. EDR needs all
/// three: the layer opted in, an extended linear colour space (with no
/// colorspace set the drawable stays SDR), and the float drawable format;
/// the shader writes linear premultiplied values where 1.0 is SDR white.
private func nexConfigureLyricsEDR(_ layer: CALayer?) {
    guard let metalLayer = layer as? CAMetalLayer else { return }
    metalLayer.wantsExtendedDynamicRangeContent = true
    if #available(macOS 26.0, *) {
        metalLayer.preferredDynamicRange = .high
    }
    if #available(macOS 15.0, *) {
        metalLayer.toneMapMode = .never
    }
    metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
}

private final class NexTransparentMTKView: MTKView {
    var onAttachedToWindow: (() -> Void)?
    private var mouseDownPoint: CGPoint?
    private var hoverTrackingArea: NSTrackingArea?
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        nexConfigureLyricsEDR(layer)
        if window != nil { onAttachedToWindow?() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(for: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(for: event)
    }

    /// The tracking area still reports the pointer while it is over SwiftUI
    /// controls layered above the lyrics (e.g. the top-right toggles), so
    /// only forward hover when the lyrics view is the hit view under the
    /// cursor; otherwise clear it so the lyrics behind don't react.
    private func updateHover(for event: NSEvent) {
        guard let renderer = delegate as? NexLyricsRenderer else { return }
        guard isPointerOverSelf(event) else {
            renderer.updateHover(point: nil)
            return
        }
        renderer.updateHover(point: convert(event.locationInWindow, from: nil))
    }

    private func isPointerOverSelf(_ event: NSEvent) -> Bool {
        guard let window, let root = window.contentView else { return true }
        let windowPoint = event.locationInWindow
        let superPoint = root.superview?.convert(windowPoint, from: nil) ?? windowPoint
        guard let hit = root.hitTest(superPoint) else { return false }
        return hit === self || hit.isDescendant(of: self)
    }

    override func mouseExited(with event: NSEvent) {
        (delegate as? NexLyricsRenderer)?.updateHover(point: nil)
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY
        guard abs(dy) > 0.0001, let renderer = delegate as? NexLyricsRenderer else {
            super.scrollWheel(with: event)
            return
        }
        renderer.handleScroll(deltaY: Double(dy), precise: event.hasPreciseScrollingDeltas)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        defer { mouseDownPoint = nil }
        guard let down = mouseDownPoint, hypot(point.x - down.x, point.y - down.y) < 5 else { return }
        (delegate as? NexLyricsRenderer)?.handleClick(at: point, in: self)
    }
}

/// Hosts the Metal lyrics view. When `fixedHeight` is set the MTKView keeps
/// that height (top-aligned) while this container clips it to its animated
/// bounds, so resizing the container (e.g. collapsing the bottom controls in
/// the compact layout) never changes the drawable size or relayouts the
/// lyrics; it just reveals or hides the bottom part.
final class NexLyricsClipView: NSView {
    let metalView: MTKView
    private let maskLayer = CAGradientLayer()
    private let fadeHeight: CGFloat = 56
    private let topFadeHeight: CGFloat = 44
    var fixedHeight: CGFloat? {
        didSet {
            guard fixedHeight != oldValue else { return }
            needsLayout = true
        }
    }

    init(metalView: MTKView) {
        self.metalView = metalView
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(metalView)
        // Mask layer geometry is unflipped (y = 0 at the bottom): clear at
        // the clip edge fading up to opaque over `fadeHeight`.
        maskLayer.isGeometryFlipped = false
        maskLayer.startPoint = CGPoint(x: 0.5, y: 0)
        maskLayer.endPoint = CGPoint(x: 0.5, y: 1)
        maskLayer.colors = [
            NSColor.clear.cgColor,
            NSColor.black.cgColor,
            NSColor.black.cgColor
        ]
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height = fixedHeight ?? bounds.height
        metalView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        updateMask()
    }

    /// Real layer mask on the Metal layer: fades the lyrics out at the top
    /// edge always, and at the bottom edge while the container is shorter
    /// than the Metal view (bottom controls shown) instead of cutting the
    /// lines off hard.
    private func updateMask() {
        guard let fixedHeight, bounds.height > 1 else {
            metalView.layer?.mask = nil
            return
        }
        let h = bounds.height
        let clipped = fixedHeight - h > 0.5
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The visible part sits at the top of the Metal view; in the Metal
        // layer's (unflipped) coordinates that's the upper `bounds.height`.
        maskLayer.frame = CGRect(x: 0, y: fixedHeight - h, width: bounds.width, height: h)
        let topStart = max(0, 1 - topFadeHeight / h)
        if clipped, h > fadeHeight + 1 {
            maskLayer.colors = [
                NSColor.clear.cgColor,
                NSColor.black.cgColor,
                NSColor.black.cgColor,
                NSColor.clear.cgColor
            ]
            maskLayer.locations = [
                0,
                NSNumber(value: Double(fadeHeight / h)),
                NSNumber(value: Double(topStart)),
                1
            ]
        } else {
            maskLayer.colors = [
                NSColor.black.cgColor,
                NSColor.black.cgColor,
                NSColor.clear.cgColor
            ]
            maskLayer.locations = [0, NSNumber(value: Double(topStart)), 1]
        }
        CATransaction.commit()
        metalView.layer?.mask = maskLayer
    }
}

struct NexMetalLyricsView: NSViewRepresentable {
    @ObservedObject var model: NexContentModel
    var showTranslations: Bool = true
    var onUserScroll: ((Double) -> Void)? = nil
    /// When set, the Metal view keeps this height while the container clips
    /// it to the layout bounds (see `NexLyricsClipView`).
    var fixedHeight: CGFloat? = nil
    /// Fraction of the full window height above the lyrics view (compact
    /// header row), used to keep the active line at 40% of the window.
    var topInsetFraction: CGFloat = 0
    var topFadeFraction: CGFloat = 0.09
    let onSeek: (Double) -> Void

    final class Coordinator {
        var renderer: NexLyricsRenderer?
        weak var view: MTKView?
        var displayLink: CADisplayLink?

        @objc func onDisplayLink(_ link: CADisplayLink) {
            renderer?.frameTime = link.targetTimestamp
            view?.draw()
        }

        /// Drive the Metal view from a display link so it follows ProMotion
        /// (up to 120 Hz) instead of being capped at 60, as AMLL's player runs
        /// with the browser's requestAnimationFrame. Created only once the
        /// view is on a display, otherwise the link never fires.
        func ensureDisplayLink(for view: MTKView) {
            self.view = view
            guard displayLink == nil, view.window != nil else { return }
            let link = view.displayLink(target: self, selector: #selector(onDisplayLink(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NexLyricsClipView {
        let view = NexTransparentMTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        let container = NexLyricsClipView(metalView: view)
        container.fixedHeight = fixedHeight
        guard let device = view.device else { return container }
        view.colorPixelFormat = nexLyricsPixelFormat
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.layer?.isOpaque = false
        nexConfigureLyricsEDR(view.layer)
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.isPaused = true
        view.autoResizeDrawable = true
        let renderer = NexLyricsRenderer(view: view, device: device)
        renderer.apply(model)
        renderer.onSeek = onSeek
        renderer.onUserScroll = onUserScroll
        renderer.showTranslations = showTranslations
        renderer.topFadeFraction = Float(topFadeFraction)
        renderer.topInsetFraction = Float(topInsetFraction)
        context.coordinator.renderer = renderer
        context.coordinator.view = view
        view.delegate = renderer
        view.onAttachedToWindow = { [weak view, weak coordinator = context.coordinator] in
            guard let view else { return }
            coordinator?.ensureDisplayLink(for: view)
        }
        DispatchQueue.main.async { [weak view, weak coordinator = context.coordinator] in
            guard let view else { return }
            coordinator?.ensureDisplayLink(for: view)
        }
        return container
    }

    func updateNSView(_ nsView: NexLyricsClipView, context: Context) {
        if nsView.fixedHeight != fixedHeight {
            nsView.fixedHeight = fixedHeight
        }
        context.coordinator.renderer?.apply(model)
        context.coordinator.renderer?.onSeek = onSeek
        context.coordinator.renderer?.onUserScroll = onUserScroll
        context.coordinator.renderer?.showTranslations = showTranslations
        context.coordinator.renderer?.topFadeFraction = Float(topFadeFraction)
        context.coordinator.renderer?.topInsetFraction = Float(topInsetFraction)
        context.coordinator.ensureDisplayLink(for: nsView.metalView)
    }

    func dismantleNSView(_ nsView: NexLyricsClipView, coordinator: Coordinator) {
        coordinator.displayLink?.invalidate()
        coordinator.displayLink = nil
    }
}

// MARK: - Dynamic shader backdrop

private struct NexBackdropUniforms {
    var params: SIMD4<Float>  // u_volume, u_alpha, sin(angle), cos(angle)
    var extra: SIMD4<Float>   // aspect, 0, 0, 0
}

private struct NexBackdropMeshVertex {
    var x: Float
    var y: Float
    var u: Float
    var v: Float
}

private struct NexMeshControlPoint {
    let x: Float
    let y: Float
    let ur: Float
    let vr: Float
    let up: Float
    let vp: Float
}

private func nexMeshCP(_ x: Float, _ y: Float, _ ur: Float = 0, _ vr: Float = 0, _ up: Float = 1, _ vp: Float = 1) -> NexMeshControlPoint {
    NexMeshControlPoint(x: x, y: y, ur: ur, vr: vr, up: up, vp: vp)
}

// Gentle procedural mesh: regular grid with small interior displacement
// and default tangents. AMLL's hand-tuned presets twist tangents so hard
// that the Jacobian nearly folds (or flips sign), which produced sharp
// crease lines on many covers, so we keep the same Hermite mesh pipeline
// but use well-conditioned control points instead.
private func nexMakeBackdropPreset(width: Int, height: Int, seed: UInt32) -> [NexMeshControlPoint] {
    var state = seed
    func nextRandom() -> Float {
        state = state &* 1664525 &+ 1013904223
        return Float((state >> 8) & 0xFFFFFF) / Float(0x1000000)
    }
    var points: [NexMeshControlPoint] = []
    points.reserveCapacity(width * height)
    for y in 0..<height {
        for x in 0..<width {
            var px = -1 + Float(x) * 2 / Float(width - 1)
            var py = -1 + Float(y) * 2 / Float(height - 1)
            let onX = x == 0 || x == width - 1
            let onY = y == 0 || y == height - 1
            if !onX && !onY {
                px += (nextRandom() - 0.5) * 0.16
                py += (nextRandom() - 0.5) * 0.16
            } else if onX && !onY {
                py += (nextRandom() - 0.5) * 0.08
            } else if onY && !onX {
                px += (nextRandom() - 0.5) * 0.08
            }
            points.append(NexMeshControlPoint(x: px, y: py, ur: 0, vr: 0, up: 1, vp: 1))
        }
    }
    return points
}

private func nexBackdropTranspose(_ m: [Float]) -> [Float] {
    var out = [Float](repeating: 0, count: 16)
    for i in 0..<4 { for j in 0..<4 { out[i * 4 + j] = m[j * 4 + i] } }
    return out
}

private func nexBackdropMatMul(_ a: [Float], _ b: [Float]) -> [Float] {
    var out = [Float](repeating: 0, count: 16)
    for c in 0..<4 {
        for r in 0..<4 {
            var sum: Float = 0
            for k in 0..<4 { sum += a[r + k * 4] * b[k + c * 4] }
            out[r + c * 4] = sum
        }
    }
    return out
}

private func nexBackdropVecMul(_ m: [Float], _ v: [Float]) -> [Float] {
    var out = [Float](repeating: 0, count: 4)
    for r in 0..<4 {
        out[r] = m[r] * v[0] + m[r + 4] * v[1] + m[r + 8] * v[2] + m[r + 12] * v[3]
    }
    return out
}

/// Builds the AMLL bicubic-Hermite mesh (positions + texture coordinates)
/// for the given control-point grid.
private func nexBuildBackdropMesh(preset: [NexMeshControlPoint], width: Int, height: Int, sub: Int = 40) -> ([NexBackdropMeshVertex], [UInt32]) {
    struct CP { var lx, ly, ux, uy, vx, vy: Float }
    let uPower = 2.0 / Float(width - 1)
    let vPower = 2.0 / Float(height - 1)
    var cps: [CP] = []
    cps.reserveCapacity(preset.count)
    for cp in preset {
        let ur = cp.ur * Float.pi / 180
        let vr = cp.vr * Float.pi / 180
        let us = uPower * cp.up
        let vs = vPower * cp.vp
        cps.append(CP(lx: cp.x, ly: cp.y, ux: cos(ur) * us, uy: sin(ur) * us, vx: -sin(vr) * vs, vy: cos(vr) * vs))
    }
    let hMat: [Float] = [2, -2, 1, 1, -3, 3, -2, -1, 0, 0, 1, 0, 1, 0, 0, 0]
    let hT = nexBackdropTranspose(hMat)
    func coefficients(_ p00: CP, _ p01: CP, _ p10: CP, _ p11: CP, axis: Int) -> [Float] {
        func l(_ p: CP) -> Float { axis == 0 ? p.lx : p.ly }
        func u(_ p: CP) -> Float { axis == 0 ? p.ux : p.uy }
        func v(_ p: CP) -> Float { axis == 0 ? p.vx : p.vy }
        var o = [Float](repeating: 0, count: 16)
        o[0] = l(p00); o[1] = l(p01); o[2] = v(p00); o[3] = v(p01)
        o[4] = l(p10); o[5] = l(p11); o[6] = v(p10); o[7] = v(p11)
        o[8] = u(p00); o[9] = u(p01); o[12] = u(p10); o[13] = u(p11)
        return o
    }
    let subM1 = sub - 1
    let invTH = 1.0 / Float(subM1 * (width - 1))
    let invTW = 1.0 / Float(subM1 * (height - 1))
    let vw = (width - 1) * sub
    let vh = (height - 1) * sub
    var verts = [NexBackdropMeshVertex](repeating: NexBackdropMeshVertex(x: 0, y: 0, u: 0, v: 0), count: vw * vh)
    for x in 0..<(width - 1) {
        for y in 0..<(height - 1) {
            let p00 = cps[y * width + x]
            let p01 = cps[(y + 1) * width + x]
            let p10 = cps[y * width + x + 1]
            let p11 = cps[(y + 1) * width + x + 1]
            let accX = nexBackdropMatMul(hT, nexBackdropMatMul(nexBackdropTranspose(coefficients(p00, p01, p10, p11, axis: 0)), hMat))
            let accY = nexBackdropMatMul(hT, nexBackdropMatMul(nexBackdropTranspose(coefficients(p00, p01, p10, p11, axis: 1)), hMat))
            let sX = Float(x) / Float(width - 1)
            let sY = Float(y) / Float(height - 1)
            let baseVx = y * sub
            let baseVy = x * sub
            for u in 0..<sub {
                let nu = Float(u) / Float(subM1)
                let uPow: [Float] = [nu * nu * nu, nu * nu, nu, 1]
                let tx = nexBackdropVecMul(accX, uPow)
                let ty = nexBackdropVecMul(accY, uPow)
                for v in 0..<sub {
                    let nv = Float(v) / Float(subM1)
                    let v0 = nv * nv * nv
                    let v1 = nv * nv
                    let v2 = nv
                    let px = v0 * tx[0] + v1 * tx[1] + v2 * tx[2] + tx[3]
                    let py = v0 * ty[0] + v1 * ty[1] + v2 * ty[2] + ty[3]
                    let uvX = sX + Float(v) * invTH
                    let uvY = 1 - sY - Float(u) * invTW
                    let gx = baseVx + u
                    let gy = baseVy + v
                    verts[gx + gy * vw] = NexBackdropMeshVertex(x: px, y: py, u: uvX, v: uvY)
                }
            }
        }
    }
    var indices = [UInt32]()
    indices.reserveCapacity((vw - 1) * (vh - 1) * 6)
    for y in 0..<(vh - 1) {
        for x in 0..<(vw - 1) {
            let a = UInt32(y * vw + x)
            let b = UInt32(y * vw + x + 1)
            let c = UInt32((y + 1) * vw + x)
            let d = UInt32((y + 1) * vw + x + 1)
            indices.append(contentsOf: [a, b, c, b, d, c])
        }
    }
    return (verts, indices)
}

final class NexBackdropRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState?
    private var coverTexture: MTLTexture?
    private var coverKey: String = ""
    private var fallbackKey: String = ""
    private var vertexBuffer: MTLBuffer?
    private var indexBuffer: MTLBuffer?
    private var indexCount: Int = 0
    private var meshKey: String = ""
    private var accent = SIMD3<Float>(0.18, 0.5, 0.96)
    private var dark = true
    private var playing = false
    private var trackPath = ""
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
            let library = try device.makeLibrary(source: nexBackdropShaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "NexBackdrop"
            descriptor.vertexFunction = library.makeFunction(name: "backdrop_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "backdrop_fragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            print("NexBackdrop Metal pipeline failed: \(error)")
            pipeline = nil
        }
    }

    func apply(trackPath: String, cover: String?, accentHex: String, dark: Bool, playing: Bool, position: Double, dragging: Bool) {
        self.dark = dark
        self.playing = playing
        let trackChanged = trackPath != self.trackPath
        self.trackPath = trackPath
        if let rgb = NexBackdropRenderer.parseHex(accentHex) { accent = rgb }
        let now = CACurrentMediaTime()
        if abs(position - lastPosition) > 0.0001 || playing != lastPlaying || trackChanged {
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
        if trackChanged || meshKey != trackPath {
            meshKey = trackPath
            rebuildMesh(for: trackPath)
        }
        NexAudioBands.shared.request(trackPath)
        let key = cover ?? ""
        if key != coverKey {
            coverKey = key
            coverTexture = nil
            fallbackKey = ""
            if let cover, !cover.isEmpty, let image = NSImage(contentsOfFile: cover) {
                coverTexture = makeCoverTexture(image)
            }
        }
        if coverTexture == nil && fallbackKey != accentHex {
            fallbackKey = accentHex
            coverTexture = makeFallbackTexture(accent: accent)
        }
    }

    private func rebuildMesh(for trackPath: String) {
        var hash: UInt32 = 2166136261
        for byte in trackPath.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16777619
        }
        let gridSize = (hash & 1) == 1 ? 5 : 4
        let preset = nexMakeBackdropPreset(width: gridSize, height: gridSize, seed: hash)
        let (verts, indices) = nexBuildBackdropMesh(preset: preset, width: gridSize, height: gridSize)
        vertexBuffer = verts.withUnsafeBytes { raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
        }
        indexBuffer = indices.withUnsafeBytes { raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
        }
        indexCount = indices.count
    }

    static func parseHex(_ hex: String) -> SIMD3<Float>? {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return SIMD3<Float>(
            Float((value >> 16) & 0xff) / 255,
            Float((value >> 8) & 0xff) / 255,
            Float(value & 0xff) / 255
        )
    }

    // MARK: 32x32 cover processing (AMLL image data pipeline)

    private static let coverSide = 32

    private func drawCoverBytes(_ image: NSImage) -> [UInt8]? {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        let side = NexBackdropRenderer.coverSide
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? bytes : nil
    }

    private func makeCoverTexture(_ image: NSImage) -> MTLTexture? {
        guard var bytes = drawCoverBytes(image) else { return nil }
        for i in stride(from: 0, to: bytes.count, by: 4) {
            var r = Float(bytes[i])
            var g = Float(bytes[i + 1])
            var b = Float(bytes[i + 2])
            r = (r - 128) * 0.4 + 128
            g = (g - 128) * 0.4 + 128
            b = (b - 128) * 0.4 + 128
            let gray = r * 0.3 + g * 0.59 + b * 0.11
            r = gray * -2.0 + r * 3.0
            g = gray * -2.0 + g * 3.0
            b = gray * -2.0 + b * 3.0
            r = (r - 128) * 1.7 + 128
            g = (g - 128) * 1.7 + 128
            b = (b - 128) * 1.7 + 128
            bytes[i] = UInt8(max(0, min(255, Int((r * 0.75).rounded()))))
            bytes[i + 1] = UInt8(max(0, min(255, Int((g * 0.75).rounded()))))
            bytes[i + 2] = UInt8(max(0, min(255, Int((b * 0.75).rounded()))))
            bytes[i + 3] = 255
        }
        NexBackdropRenderer.blur(&bytes, width: NexBackdropRenderer.coverSide, height: NexBackdropRenderer.coverSide, radius: 2, quality: 4)
        return uploadCover(bytes)
    }

    private func makeFallbackTexture(accent: SIMD3<Float>) -> MTLTexture? {
        let side = NexBackdropRenderer.coverSide
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let dark = accent * 0.32
        let tint = SIMD3<Float>(accent.y, accent.z, accent.x) * 0.85
        for y in 0..<side {
            for x in 0..<side {
                let fx = Float(x) / Float(side - 1)
                let fy = Float(y) / Float(side - 1)
                let a = 0.5 + 0.5 * sin(fx * 3.1 + fy * 2.2)
                let b = 0.5 + 0.5 * sin(fx * 1.5 - fy * 2.7 + 1.7)
                var color = dark + (accent - dark) * a
                color = color + (tint - color) * (b * 0.45)
                let idx = (y * side + x) * 4
                bytes[idx] = UInt8(max(0, min(255, Int(color.x * 255))))
                bytes[idx + 1] = UInt8(max(0, min(255, Int(color.y * 255))))
                bytes[idx + 2] = UInt8(max(0, min(255, Int(color.z * 255))))
                bytes[idx + 3] = 255
            }
        }
        NexBackdropRenderer.blur(&bytes, width: side, height: side, radius: 2, quality: 4)
        return uploadCover(bytes)
    }

    private func uploadCover(_ bytes: [UInt8]) -> MTLTexture? {
        let side = NexBackdropRenderer.coverSide
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: side, height: side, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        bytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: base, bytesPerRow: side * 4)
            }
        }
        return texture
    }

    /// Port of AMLL's `blurImage` (box blur applied `quality` times).
    private static func blur(_ pixels: inout [UInt8], width: Int, height: Int, radius: Int, quality: Int) {
        let wm = width - 1
        let hm = height - 1
        let rad1x = radius + 1
        let divx = radius + rad1x
        let rad1y = radius + 1
        let divy = radius + rad1y
        let div2 = 1.0 / Double(divx * divy)
        var r = [Int](repeating: 0, count: width * height)
        var g = [Int](repeating: 0, count: width * height)
        var b = [Int](repeating: 0, count: width * height)
        var a = [Int](repeating: 0, count: width * height)
        var vmin = [Int](repeating: 0, count: max(width, height))
        var vmax = [Int](repeating: 0, count: max(width, height))
        for _ in 0..<quality {
            var yw = 0
            var yi = 0
            for y in 0..<height {
                var rsum = Int(pixels[yw]) * rad1x
                var gsum = Int(pixels[yw + 1]) * rad1x
                var bsum = Int(pixels[yw + 2]) * rad1x
                var asum = Int(pixels[yw + 3]) * rad1x
                for i in 1...radius {
                    let p = yw + ((min(i, wm)) << 2)
                    rsum += Int(pixels[p])
                    gsum += Int(pixels[p + 1])
                    bsum += Int(pixels[p + 2])
                    asum += Int(pixels[p + 3])
                }
                for x in 0..<width {
                    r[yi] = rsum
                    g[yi] = gsum
                    b[yi] = bsum
                    a[yi] = asum
                    if y == 0 {
                        vmin[x] = min(x + rad1x, wm) << 2
                        vmax[x] = max(x - radius, 0) << 2
                    }
                    let p1 = yw + vmin[x]
                    let p2 = yw + vmax[x]
                    rsum += Int(pixels[p1]) - Int(pixels[p2])
                    gsum += Int(pixels[p1 + 1]) - Int(pixels[p2 + 1])
                    bsum += Int(pixels[p1 + 2]) - Int(pixels[p2 + 2])
                    asum += Int(pixels[p1 + 3]) - Int(pixels[p2 + 3])
                    yi += 1
                }
                yw += width << 2
            }
            for x in 0..<width {
                var yp = x
                var rsum = r[yp] * rad1y
                var gsum = g[yp] * rad1y
                var bsum = b[yp] * rad1y
                var asum = a[yp] * rad1y
                for i in 1...radius {
                    yp += i > hm ? 0 : width
                    rsum += r[yp]
                    gsum += g[yp]
                    bsum += b[yp]
                    asum += a[yp]
                }
                yi = x << 2
                for y in 0..<height {
                    pixels[yi] = UInt8(max(0, min(255, Int(Double(rsum) * div2 + 0.5))))
                    pixels[yi + 1] = UInt8(max(0, min(255, Int(Double(gsum) * div2 + 0.5))))
                    pixels[yi + 2] = UInt8(max(0, min(255, Int(Double(bsum) * div2 + 0.5))))
                    pixels[yi + 3] = UInt8(max(0, min(255, Int(Double(asum) * div2 + 0.5))))
                    if x == 0 {
                        vmin[y] = min(y + rad1y, hm) * width
                        vmax[y] = max(y - radius, 0) * width
                    }
                    let p1 = x + vmin[y]
                    let p2 = x + vmax[y]
                    rsum += r[p1] - r[p2]
                    gsum += g[p1] - g[p2]
                    bsum += b[p1] - b[p2]
                    asum += a[p1] - a[p2]
                    yi += width << 2
                }
            }
        }
    }

    private static var blank: MTLTexture?
    static func blankTexture(device: MTLDevice) -> MTLTexture {
        if let blank { return blank }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        let texture = device.makeTexture(descriptor: descriptor)!
        var pixel: [UInt8] = [0, 0, 0, 255]
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 4)
        blank = texture
        return texture
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor,
              let pipeline,
              let vertexBuffer,
              let indexBuffer,
              let coverTexture,
              indexCount > 0,
              let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let size = view.drawableSize
        let now = CACurrentMediaTime()
        let clock = dragPausedAt ?? now
        let elapsed = clock - startTime - dragPausedOffset
        let playback = playing ? anchorPosition + max(0, clock - anchorTime) : anchorPosition
        let bands = dragging ? (frozenBands ?? .zero) : NexAudioBands.shared.bands(for: trackPath, at: playback)
        let lowFreq = playing ? Double(max(0, min(1, bands.x))) : 0
        let volume = Float(lowFreq / 5.0)
        let angle = (elapsed * 0.1 + Double(volume)) * 2.0
        let aspect = Float(size.width / max(1.0, size.height))
        var uniforms = NexBackdropUniforms(
            params: SIMD4<Float>(volume, 1, Float(sin(angle)), Float(cos(angle))),
            extra: SIMD4<Float>(aspect, 0, 0, 0)
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<NexBackdropUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<NexBackdropUniforms>.stride, index: 0)
        encoder.setFragmentTexture(coverTexture, index: 0)
        encoder.drawIndexedPrimitives(
            type: .triangle,
            indexCount: indexCount,
            indexType: .uint32,
            indexBuffer: indexBuffer,
            indexBufferOffset: 0
        )
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

struct NexMetalBackdropView: NSViewRepresentable {
    let trackPath: String
    let cover: String?
    let accentHex: String
    let dark: Bool
    let playing: Bool
    let position: Double
    let dragging: Bool

    final class Coordinator {
        var renderer: NexBackdropRenderer?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        guard let device = view.device else { return view }
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 120
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.autoResizeDrawable = true
        let renderer = NexBackdropRenderer(device: device)
        renderer.apply(trackPath: trackPath, cover: cover, accentHex: accentHex, dark: dark, playing: playing, position: position, dragging: dragging)
        context.coordinator.renderer = renderer
        view.delegate = renderer
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.renderer?.apply(trackPath: trackPath, cover: cover, accentHex: accentHex, dark: dark, playing: playing, position: position, dragging: dragging)
    }
}
