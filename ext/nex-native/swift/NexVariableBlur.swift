// Progressive blur for the title bar's backdrop.
//
// A variable blur filter on a backdrop layer, with a vertical alpha gradient
// as its radius mask: the blur is strongest at the top and fades to clear
// toward the bottom. The backdrop layer is created directly rather than
// through NSVisualEffectView, whose material wrapper ignores the mask.

import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

struct NexVariableBlurBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> VariableBlurBackdropView {
        VariableBlurBackdropView()
    }

    func updateNSView(_ view: VariableBlurBackdropView, context: Context) {
        view.needsLayout = true
    }
}

final class VariableBlurBackdropView: NSView {
    private let maskImage: CGImage?
    private let blurFilter: NSObject?
    private var backdropLayer: CALayer?

    override init(frame frameRect: NSRect) {
        maskImage = VariableBlurBackdropView.makeMaskImage()
        blurFilter = VariableBlurBackdropView.makeFilter(mask: maskImage)
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installBackdrop()
    }

    override func layout() {
        super.layout()
        installBackdrop()
        backdropLayer?.frame = bounds
    }

    private func installBackdrop() {
        guard let blurFilter else { return }
        if backdropLayer == nil, let layer,
           let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type {
            let backdrop = backdropClass.init()
            backdrop.setValue(true, forKey: "allowsGroupBlending")
            layer.addSublayer(backdrop)
            backdropLayer = backdrop
        }
        guard let backdropLayer else { return }
        if let filters = backdropLayer.filters, filters.contains(where: { $0 as AnyObject === blurFilter }) {
            return
        }
        backdropLayer.filters = [blurFilter]
    }

    private static func makeFilter(mask: CGImage?) -> NSObject? {
        guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
        let selector = NSSelectorFromString("filterWithType:")
        guard let raw = filterClass.perform(selector, with: "variableBlur")?.takeUnretainedValue() as? NSObject else {
            return nil
        }
        raw.setValue(10.0, forKey: "inputRadius")
        if let mask {
            raw.setValue(mask, forKey: "inputMaskImage")
        }
        raw.setValue(true, forKey: "inputNormalizeEdges")
        return raw
    }

    private static func makeMaskImage() -> CGImage? {
        let width = 100
        let height = 100
        let gradient = CIFilter.linearGradient()
        // Opaque (blurred) at the top of the image and clear at the bottom,
        // matching the layer's top-down orientation: strongest blur at the
        // top, fading to clear toward the bottom.
        gradient.color0 = CIColor.black
        gradient.color1 = CIColor.clear
        gradient.point0 = CGPoint(x: 0, y: height)
        gradient.point1 = CGPoint(x: 0, y: 0)
        guard let output = gradient.outputImage else { return nil }
        return CIContext().createCGImage(output, from: CGRect(x: 0, y: 0, width: width, height: height))
    }
}
