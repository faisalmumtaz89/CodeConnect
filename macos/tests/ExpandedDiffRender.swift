import AppKit
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct ExpandedDiffRender {
    @MainActor static func render(middle: String) throws -> NSBitmapImageRep {
        let patch = ["diff --git a/example b/example", "--- a/example", "+++ b/example",
                     "@@ -1234,4 +5678,4 @@", " first context line", middle, "-old text", "+new text",
                     " last context line"].joined(separator: "\n")
        let file = UnifiedDiff.parse(patch).files[0]
        let view = ThemeRoot(content: FileDiffView(file: file, expanded: .constant(true)))
            .environment(\.colorScheme, .dark)
            .padding(8).frame(width: 480, alignment: .leading).background(Theme.window)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.cgImage else { throw CocoaError(.fileReadUnknown) }
        return NSBitmapImageRep(cgImage: image)
    }

    @MainActor static func main() throws {
        Keychain.service = nil
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        let blank = try render(middle: " ")
        var failures: [String] = []
        let statusVisible = (24..<72).contains { y in
            (180..<269).contains { x in
                let c = blank.colorAt(x: x, y: y)!
                return min(c.redComponent, c.greenComponent, c.blueComponent) > 0.25
            }
        }
        if !statusVisible { failures.append("Modified file heading has no visible status") }
        let space = try render(middle: "  ")
        if blank.pixelsHigh != space.pixelsHigh {
            failures.append("Empty context line changed the patch height from \(space.pixelsHigh) to \(blank.pixelsHigh)")
        }
        // The sign and code use the change color. Only the gutter has neutral text on the tinted row.
        for deletion in [true, false] {
            let rows = (0..<blank.pixelsHigh).filter { y in
                let c = blank.colorAt(x: 800, y: y)!
                let difference = c.redComponent - c.greenComponent
                return deletion ? difference > 0.02 : difference < -0.02
            }
            func hasNumber(_ range: Range<Int>) -> Bool {
                rows.contains { y in range.contains { x in
                    let c = blank.colorAt(x: x, y: y)!
                    let rgb = [c.redComponent, c.greenComponent, c.blueComponent]
                    return rgb.min()! > 0.25 && rgb.max()! - rgb.min()! < 0.06
                } }
            }
            if hasNumber(42..<95) != deletion || hasNumber(110..<162) == deletion {
                failures.append("Incorrect old/new gutter on the " + (deletion ? "deletion" : "addition"))
            }
        }
        if !failures.isEmpty { failures.forEach { print($0) }; exit(EXIT_FAILURE) }
        print("Expanded diff render passed")
    }
}
