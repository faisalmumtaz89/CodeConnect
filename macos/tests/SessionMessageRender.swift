import AppKit
import CodeConnectKit
import CoreText
import SwiftUI
@testable import CodeConnect

/// Checks the ink on each line of a session message at the default reading size.
@main struct SessionMessageRender {
    @MainActor static func main() throws {
        RenderWindow.isolateTestLaunch()
        defer { RenderWindow.removeThrowawayData() }
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let font = URL(fileURLWithPath: CommandLine.arguments[1])
        CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        let box = MessageBox(header: "From a session", opens: nil, place: nil, text: "Message body",
            id: "mail", outcome: "Finished")
            .frame(width: 320)
            .background(Theme.window)
            .environment(AppearanceStore.shared)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: ThemeRoot(content: box))
        let rect = CGRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard !window.isVisible, let bitmap = host.bitmapImageRepForCachingDisplay(in: rect) else { exit(1) }
        host.cacheDisplay(in: rect, to: bitmap)
        func hasCopyButton(_ object: NSObject) -> Bool {
            func attribute(_ name: String) -> AnyObject? {
                let selector = NSSelectorFromString(name)
                return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
            }
            if attribute("accessibilityIdentifier") as? String == "mail.copy" {
                return attribute("accessibilityRole") as? String == "AXButton" && attribute("accessibilityLabel") as? String == "Copy"
            }
            return (attribute("accessibilityChildren") as? [NSObject] ?? []).contains(where: hasCopyButton)
        }
        guard hasCopyButton(host) else {
            print("Missing Copy button on the message")
            exit(1)
        }
        let scale = CGFloat(bitmap.pixelsWide) / rect.width
        // Ignore the border and the gap between the header and the body.
        func ink(from top: CGFloat, to bottom: CGFloat) -> ClosedRange<Int>? {
            var first = bitmap.pixelsWide, last = 0
            for y in Int(top * scale)..<Int(bottom * scale) {
                for x in Int(3 * scale)..<Int((rect.width - 3) * scale) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                        color.redComponent > 0.36 else { continue }
                    first = min(first, x)
                    last = max(last, x)
                }
            }
            return last >= first ? Int(CGFloat(first) / scale)...Int(CGFloat(last) / scale) : nil
        }
        guard let header = ink(from: 8, to: 26), let body = ink(from: 30, to: rect.height - 4) else {
            print("Expected ink in both lines of the message.")
            exit(1)
        }
        print("Header ink \(header), message body ink \(body) in a 320 pt box")
        guard header.upperBound >= 300, (33...36).contains(body.lowerBound) else { exit(1) }
    }
}
