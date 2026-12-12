import AppKit
@testable import CodeConnect

/// Reading what a render drew: the accessibility elements of a view, its pixels.
@MainActor enum ToolCallMeasure {
    static func attribute(_ object: NSObject, _ name: String) -> AnyObject? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }

    /// The elements below the hosting views in `root`, by identifier.
    static func elements(in root: NSView) -> [String: NSObject] {
        var found: [String: NSObject] = [:]
        walk(root) { object in
            if let id = attribute(object, "accessibilityIdentifier") as? String, !id.isEmpty { found[id] = object }
        }
        return found
    }

    /// Every accessibility element below the hosting views in `root`, parents first.
    static func walk(_ root: NSView, _ visit: (NSObject) -> Void) {
        func below(_ object: NSObject) {
            visit(object)
            (attribute(object, "accessibilityChildren") as? [NSObject] ?? []).forEach(below)
        }
        func hosts(_ view: NSView) {
            if String(describing: type(of: view)).contains("NSHostingView") { below(view) } else { view.subviews.forEach(hosts) }
        }
        hosts(root)
    }

    /// What is wrong with the controls drawn below `root`: names, labels or values holding an ellipsis, and buttons with
    /// no identifier.
    static func problems(in root: NSView) -> (ellipses: [String], unnamed: Int) {
        var bad: [String] = [], unnamed = 0
        walk(root) { object in
            for name in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
                if let text = attribute(object, name) as? String, text.contains("\u{2026}") || text.contains("...") {
                    bad.append(text)
                }
            }
            if attribute(object, "accessibilityRole") as? String == "AXButton",
                (attribute(object, "accessibilityIdentifier") as? String ?? "").isEmpty
            {
                unnamed += 1
            }
        }
        return (bad, unnamed)
    }

    /// A picture of the view, `scale` pixels to the point.
    static func snapshot(_ view: NSView, scale: CGFloat = 1) -> NSBitmapImageRep {
        let rect = view.bounds
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(rect.width * scale), pixelsHigh: Int(rect.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = rect.size
        view.cacheDisplay(in: rect, to: rep)
        return rep
    }

    /// The x of the rightmost pixel brighter or darker than the line's ground, right of `from`.
    static func rightmostInk(_ rep: NSBitmapImageRep, from: CGFloat) -> CGFloat {
        let ground = rep.colorAt(x: rep.pixelsWide - 1, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB)
        var right: CGFloat = 0
        for x in Int(from)..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), let ground else { continue }
                if abs(color.redComponent - ground.redComponent) + abs(color.greenComponent - ground.greenComponent)
                    + abs(color.blueComponent - ground.blueComponent) > 0.25
                {
                    right = max(right, CGFloat(x))
                }
            }
        }
        return right
    }
}
