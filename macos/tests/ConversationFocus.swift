import AppKit
@testable import CodeConnect
@testable import CodeConnectKit

// Exercise the key-window focus path without ordering a window onto the screen.
private final class FocusWindow: NSWindow {
    private var key = true
    override var isKeyWindow: Bool { key }

    func setKey(_ value: Bool) {
        key = value
        NotificationCenter.default.post(name: value ? Self.didBecomeKeyNotification : Self.didResignKeyNotification,
                                        object: self)
    }
}

@main
struct ConversationFocus {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let model = AppModel(pairing: PairingStore(ephemeral: true), cache: EventCache(root: root),
                             relayEnrollment: RelayEnrollment(installID: "focus-test"))
        let column = ConversationColumn(model: model, key: "session", tail: Tail(), latest: Latest(),
                                        metricsVersion: 0, agentsShown: true, isDark: true, increasedContrast: false)
        defer { column.detach() }
        let window = FocusWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                                 styleMask: [.titled], backing: .buffered, defer: true)
        let scroll = column.scroll
        let table = scroll.documentView as! NSTableView
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        let content = window.contentView!
        content.addSubview(scroll)
        content.addSubview(field)
        scroll.frame = NSRect(x: 0, y: 30, width: 320, height: 170)
        content.layoutSubtreeIfNeeded()
        window.autorecalculatesKeyViewLoop = false
        field.nextKeyView = table
        table.nextKeyView = field
        precondition(!window.isVisible && field.focusRingType != .none)
        precondition(window.makeFirstResponder(field) && field.currentEditor() === window.firstResponder)
        let unfocused = edge(of: scroll)
        window.selectKeyView(following: field)
        precondition(window.firstResponder === table)
        let focused = edge(of: scroll)
        precondition(window.makeFirstResponder(field))
        window.selectKeyView(preceding: field)
        precondition(window.firstResponder === table)
        window.setKey(false)
        window.setKey(true)
        let restored = edge(of: scroll)

        // Send all six navigation keys to the focused table, with room to scroll.
        table.setFrameSize(NSSize(width: table.frame.width, height: 1000))
        let clip = scroll.contentView
        let line = scroll.verticalLineScroll
        let page = max(clip.bounds.height - scroll.verticalPageScroll, line)
        let bottom = table.frame.height - clip.bounds.height
        for (key, expected): (NSEvent.SpecialKey, CGFloat) in [
            (.end, bottom), (.home, 0), (.downArrow, line), (.upArrow, 0), (.pageDown, page), (.pageUp, 0)
        ] {
            let text = String(UnicodeScalar(key.rawValue)!)
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: text,
                                         charactersIgnoringModifiers: text, isARepeat: false, keyCode: 0)!
            window.sendEvent(event)
            precondition(abs(clip.bounds.origin.y - expected) < 0.5, "Keyboard scroll failed for \(key)")
        }
        guard focused == unfocused, restored == unfocused else {
            print("Taking keyboard focus changed the conversation border")
            exit(EXIT_FAILURE)
        }
        print("Conversation focus and six keyboard scroll commands passed")
    }

    // Sample the middle of the leading edge, clear of cells, corners and the scroller.
    @MainActor private static func edge(of scroll: NSScrollView) -> Data {
        let rect = NSRect(x: 0, y: scroll.bounds.midY, width: 12, height: 4)
        let image = scroll.bitmapImageRepForCachingDisplay(in: rect)!
        scroll.cacheDisplay(in: rect, to: image)
        return image.representation(using: .png, properties: [:])!
    }
}
