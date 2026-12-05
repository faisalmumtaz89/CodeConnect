import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct SessionsMenuLayout {
    @MainActor static func main() {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let products = URL(fileURLWithPath: CommandLine.arguments[1])
        let font = products.appendingPathComponent("CodeConnect.app/Contents/Resources/InterVariable.ttf")
        CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil)
        for scale in [1.0, 1.25] {
            AppearanceStore.shared.configure(defaults: nil, override: AppearancePreferences(interfaceScale: scale))
            for (hidden, archive, height) in [(true, 9, 302), (false, 9, 274), (true, 0, 274), (false, 0, 235)] {
                let panel = SessionsMenuPanel(grouping: .constant(.project), sort: .constant(.latestActivity),
                                              hidden: .constant(hidden ? ["sample": "Sample"] : [:]),
                                              archive: archive, archiveEnded: {}, close: {})
                let renderer = ImageRenderer(content: panel.fixedSize().menuCard())
                renderer.scale = 2
                guard let image = renderer.cgImage else { fatalError("Menu rendering failed") }
                // Both sections keep a 1 pt divider at every scale. The actions add a second one.
                let dividers: CGFloat = hidden || archive > 0 ? 2 : 1
                let scaledHeight = (CGFloat(height) - dividers) * scale + dividers
                precondition(image.width == Int(232 * scale * 2) && image.height == Int(ceil(scaledHeight * 2)),
                             "Unexpected menu dimensions \(image.width) × \(image.height) at scale \(scale)")
                if scale == 1, hidden, archive > 0 {
                    let bitmap = NSBitmapImageRep(cgImage: image)
                    for y in [145, 234] {
                        let line = bitmap.colorAt(x: 20, y: 2 * y)
                        precondition(line != bitmap.colorAt(x: 19, y: 2 * y))
                        precondition(line == bitmap.colorAt(x: 443, y: 2 * y + 1))
                        precondition(line != bitmap.colorAt(x: 444, y: 2 * y + 1))
                        precondition(line != bitmap.colorAt(x: 20, y: 2 * y + 2))
                    }
                }
            }
        }
        print("Sessions menu dimensions passed for all four action combinations at 100% and 125%")
    }
}
