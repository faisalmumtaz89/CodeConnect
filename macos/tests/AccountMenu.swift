// Run against a Debug build of the Mac app, with its signed-in account fixture.
import AppKit
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main struct AccountMenuTest {
    @MainActor static func main() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        Keychain.service = nil
        let model = AppModel()
        model.applyFixtures()
        await model.loadAccounts()
        guard let book = model.accountBook else { fatalError("Missing Accounts fixture") }
        model.starter.receive(projects: [], agents: StartAgent.allCases.map {
            .init(agent: $0, available: true, detail: nil, models: [], signedIn: true)
        })
        let menu = RowMenu()
        let bounds = NSRect(x: 0, y: 0, width: 1000, height: 680)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: true)
        let view = AccountInspectorPage(model: model, book: book)
            .confirmationHost().environment(menu).frame(width: bounds.width, height: bounds.height)
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let actions = ["Move up", "Move down", "Remove account"]
        let key = "settings.accounts.claude.work"
        var checkedRow = false
        for view in descendants(host) where String(reflecting: type(of: view)).contains("RightClick.Catcher") {
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            view.rightMouseDown(with: event)
            if let shown = menu.shown, shown.owner == key + ".more" {
                precondition(shown.items.map(\.title) == actions)
                precondition(shown.items.map(\.enabled) == [true, false, true])
                checkedRow = true
            }
            menu.close()
        }
        precondition(checkedRow, "A secondary click on Work must open Work's actions.")
        func press(_ object: NSObject, _ wanted: String, _ depth: Int = 0) -> Bool {
            guard depth < 50 else { return false }
            func attr(_ name: String) -> AnyObject? {
                let sel = NSSelectorFromString(name)
                guard object.responds(to: sel) else { return nil }
                return object.perform(sel)?.takeUnretainedValue()
            }
            let id = attr("accessibilityIdentifier") as? String
            if id == wanted {
                let action = NSSelectorFromString("accessibilityPerformPress")
                guard object.responds(to: action) else { return false }
                let invoke = unsafeBitCast(object.method(for: action), to: (@convention(c) (AnyObject, Selector) -> Bool).self)
                return invoke(object, action)
            }
            let children = attr("accessibilityChildren") as? [NSObject] ?? []
            return children.contains { press($0, wanted, depth+1) }
        }
        precondition(press(host, key) || press(window, key), "Work row must be selectable")
        try? await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        precondition(press(host, key + ".more") || press(window, key + ".more"))
        guard let anchor = menu.shown?.rect, host.bounds.contains(anchor) else {
            fatalError("Work's menu must open inside the viewport")
        }
        menu.close()
        let scrolls = descendants(host).compactMap { $0 as? NSScrollView }
        guard scrolls.count == 1, let page = scrolls.first, let document = page.documentView,
              let bar = page.verticalScroller, bar.bounds.width > 0,
              bar.convert(bar.bounds, to: host).maxX == host.bounds.maxX else {
            print("Expected one Accounts scroller at the right edge, found \(scrolls.count) scroll views")
            exit(EXIT_FAILURE)
        }
        let bottom = document.bounds.height - page.contentView.bounds.height
        precondition(bottom > 0)
        page.contentView.scroll(to: CGPoint(x: 0, y: bottom))
        page.reflectScrolledClipView(page.contentView)
        try? await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        precondition(press(host, key + ".more") || press(window, key + ".more"), "Work inspector menu must open")
        precondition(menu.shown?.rect == anchor, "The inspector must stay in place while the accounts scroll")
        precondition(menu.shown?.items.map(\.title) == actions)
        precondition(menu.shown?.items.map(\.enabled) == [true, false, true])
        menu.close()
        model.connection.simulateCapabilitiesForTesting(Capabilities(canApproveReliably: true, sendText: true),
                                                        minor: Wire.accountSettingsMinor)
        var reconnected: String?
        model.connection.sendStub = { message in
            if case .signInAccount(_, let id) = message { reconnected = id }
            throw ConnectionError.notConnected
        }
        let changed = "settings.accounts.claude.changed"
        precondition(press(host, changed + ".reconnect") || press(window, changed + ".reconnect"),
                     "A changed sign-in must offer Sign in again on its row.")
        try? await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        precondition(press(host, changed + ".more") || press(window, changed + ".more"),
                     "Reconnecting must select the changed account.")
        precondition(reconnected == "changed", "Sign in again must reconnect the row that was pressed.")
        precondition(!window.isVisible)
        print("The inline button sent SignInAccount for the changed row.")
        print("Work's secondary click and inspector menu both expose Move up, Move down (disabled), and Remove account.")
    }
}
