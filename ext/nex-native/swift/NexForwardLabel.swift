// The double-triangle "fast forward" glyph used by the previous/next
// controls in the Now Playing view.

import SwiftUI

/// The double-triangle "fast forward" glyph. On press the triangles march
/// forward: the left triangle slides into the right slot while shrinking a
/// little, the old right triangle shrinks and fades away, a new triangle
/// grows in at the left, then the pair pops forward and settles back.
///
/// Each press immediately starts a fresh pass, interrupting whatever is still
/// playing instead of waiting for it to finish.
struct NexForwardLabel: View {
    let size: CGFloat
    let trigger: Int
    @State private var progress: Double = 0
    @State private var task: Task<Void, Never>?

    private static let duration: Double = 0.55

    var body: some View {
        NexForwardGlyphs(size: size, progress: progress)
            .onChange(of: trigger) { _, _ in
                task?.cancel()
                progress = 0
                task = Task { @MainActor in
                    let start = Date()
                    while !Task.isCancelled {
                        let elapsed = Date().timeIntervalSince(start)
                        if elapsed >= Self.duration { break }
                        progress = elapsed / Self.duration
                        try? await Task.sleep(nanoseconds: 8_000_000)
                    }
                    if !Task.isCancelled {
                        progress = 0
                        task = nil
                    }
                }
            }
            .onDisappear {
                task?.cancel()
                task = nil
                progress = 0
            }
    }
}

private struct NexForwardGlyphs: View {
    let size: CGFloat
    var progress: Double

    // Keyframes sampled per frame (33 frames at 60 fps) from the reference
    // animation. Positions are in slot units (one triangle's advance) and
    // scales are relative to the resting triangle.
    private static let mainTravel: [Double] = [
        0, 0.025, 0.093, 0.178, 0.271, 0.364, 0.449, 0.534, 0.610, 0.678, 0.746,
        0.805, 0.864, 0.918, 0.966, 1.002, 1.034, 1.042, 1.042, 1.051, 1.051,
        1.051, 1.051, 1.051, 1.034, 1.034, 1.025, 1.017, 1.017, 1.017, 1.008,
        1.008, 1.008, 1
    ]
    private static let mainScale: [Double] = [
        1, 1.01, 1.01, 0.99, 0.93, 0.92, 0.89, 0.87, 0.86, 0.86, 0.86, 0.87,
        0.88, 0.88, 0.91, 0.94, 0.97, 1, 1.02, 1.03, 1.03, 1.05, 1.06, 1.06,
        1.06, 1.04, 1.03, 1.03, 1.03, 1.02, 1, 1, 1, 1
    ]
    private static let incomingTravel: [Double] = [
        -0.88, -0.79, -0.695, -0.602, -0.508, -0.415, -0.322, -0.246, -0.169,
        -0.119, -0.068, -0.025, 0.008, 0.008, 0.016, 0.025, 0.042, 0.050, 0.050,
        0.059, 0.059, 0.059, 0.059, 0.059, 0.042, 0.042, 0.033, 0.025, 0.025,
        0.025, 0.016, 0.016, 0.016, 0
    ]
    private static let incomingScale: [Double] = [
        0, 0, 0.08, 0.16, 0.25, 0.33, 0.42, 0.47, 0.56, 0.63, 0.70, 0.78, 0.82,
        0.86, 0.90, 0.94, 0.97, 1, 1.02, 1.03, 1.03, 1.05, 1.06, 1.06, 1.06,
        1.04, 1.03, 1.03, 1.03, 1.02, 1, 1, 1, 1
    ]
    // Fades in more gradually than the raw capture so the triangle visibly
    // shifts from grey to white while it grows in from the left.
    private static let incomingOpacity: [Double] = [
        0, 0, 0.22, 0.36, 0.47, 0.57, 0.66, 0.74, 0.81, 0.86, 0.90, 0.94, 0.96,
        0.98, 1
    ]
    private static let rightDrift: [Double] = [
        0, 0.008, 0.034, 0.076, 0.136, 0.212, 0.30, 0.40
    ]

    var body: some View {
        let tau = min(max(progress, 0), 1) * 33
        let triW = size * 0.486
        let triH = size * 0.58
        let slot = size * 0.503
        let leftSlot = -slot / 2

        let mainTravel = Self.sample(Self.mainTravel, tau)
        let mainScale = Self.sample(Self.mainScale, tau)
        let incomingTravel = Self.sample(Self.incomingTravel, tau)
        let incomingScale = Self.sample(Self.incomingScale, tau)
        let incomingOpacity = Self.sample(Self.incomingOpacity, tau)
        let rightFade = min(tau / 7, 1)
        let rightDrift = Self.sample(Self.rightDrift, tau)

        return ZStack {
            // Outgoing right triangle: shrinks and fades while being nudged out.
            glyph
                .frame(width: triW, height: triH)
                .scaleEffect(CGFloat(1 - rightFade))
                .opacity(1 - rightFade)
                .offset(x: slot / 2 + CGFloat(rightDrift) * slot)
            // Incoming left triangle: grows and fades in while moving right.
            glyph
                .frame(width: triW, height: triH)
                .scaleEffect(CGFloat(incomingScale))
                .opacity(incomingOpacity)
                .offset(x: leftSlot + CGFloat(incomingTravel) * slot)
            // Leading triangle: travels from the left slot to the right slot.
            glyph
                .frame(width: triW, height: triH)
                .scaleEffect(CGFloat(mainScale))
                .offset(x: leftSlot + CGFloat(mainTravel) * slot)
        }
        .frame(width: size * 1.5, height: size)
    }

    private var glyph: some View {
        Image(systemName: "play.fill")
            .resizable()
            .aspectRatio(contentMode: .fit)
    }

    private static func sample(_ keys: [Double], _ tau: Double) -> Double {
        guard keys.count > 1 else { return keys.first ?? 0 }
        if tau <= 0 { return keys[0] }
        let last = Double(keys.count - 1)
        if tau >= last { return keys[keys.count - 1] }
        let index = Int(tau)
        let fraction = tau - Double(index)
        return keys[index] + (keys[index + 1] - keys[index]) * fraction
    }
}
