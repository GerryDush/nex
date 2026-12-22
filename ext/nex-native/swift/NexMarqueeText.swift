// A reusable single-line marquee label: when `active` and the text is wider
// than the space available, it scrolls forward in a seamless loop.

import AppKit
import SwiftUI

/// A single-line text that loops forward while `active` when it is wider than
/// the space available (adapted from SimRadio's MarqueeText): two copies of
/// the text scroll left by one copy plus a gap, repeating seamlessly. The base
/// `Text` keeps the normal truncated layout; the marquee is drawn in an
/// overlay clipped to it, so it can replace a single-line `Text` in place.
struct NexMarqueeText: View {
    let text: String
    var active: Bool = true
    var color: Color = .primary
    var fontSize: CGFloat = 13
    var weight: Font.Weight = .medium
    var fadeWidth: CGFloat = 12

    @State private var containerWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    @State private var leftFaded = false

    private static let gap: CGFloat = 60
    private static let speed: CGFloat = 30

    private var font: Font { .system(size: fontSize, weight: weight) }

    private var nsWeight: NSFont.Weight {
        switch weight {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        default: return .regular
        }
    }

    private var textWidth: CGFloat {
        let nsFont = NSFont.systemFont(ofSize: fontSize, weight: nsWeight)
        return ceil((text as NSString).size(withAttributes: [.font: nsFont]).width)
    }

    private var lineWidth: CGFloat { textWidth + Self.gap }

    private var shouldScroll: Bool {
        active && containerWidth > 0 && textWidth > containerWidth + 0.5
    }

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .opacity(active ? 0 : 1)
            .overlay(alignment: .leading) {
                if active {
                    marquee
                }
            }
            .clipped()
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { containerWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in containerWidth = width }
                }
            )
            .onChange(of: active) { _, _ in restart() }
            .onChange(of: containerWidth) { _, _ in restart() }
    }

    @ViewBuilder
    private var marquee: some View {
        if shouldScroll {
            HStack(spacing: Self.gap) {
                Text(text)
                Text(text)
            }
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .offset(x: -offset)
            .frame(width: containerWidth, alignment: .leading)
            .mask(edgeFadeMask)
        } else {
            Text(text)
                .font(font)
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var edgeFadeMask: some View {
        let fade = min(fadeWidth, containerWidth / 3)
        // The left edge stays clear until the text actually starts moving,
        // then fades in as characters scroll under it.
        let leftColors: [Color] = leftFaded
            ? [.black.opacity(0), .black]
            : [.black, .black]
        return HStack(spacing: 0) {
            LinearGradient(colors: leftColors, startPoint: .leading, endPoint: .trailing)
                .frame(width: fade)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .leading, endPoint: .trailing)
                .frame(width: fade)
        }
    }

    private func restart() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            offset = 0
            leftFaded = false
        }
        guard shouldScroll else { return }
        let duration = Double(lineWidth / Self.speed)
        DispatchQueue.main.async {
            withAnimation(.linear(duration: duration).delay(0.5).repeatForever(autoreverses: false)) {
                offset = lineWidth
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                withAnimation(.easeOut(duration: 0.3)) { leftFaded = true }
            }
        }
    }
}
