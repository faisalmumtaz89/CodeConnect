// Run against a Debug build of the Mac app, with its signed-in account fixture.
import AppKit
import SwiftUI
import Vision
@testable import CodeConnect
@testable import CodeConnectKit

@main struct AccountMenuTest {
    @MainActor static func main() async throws {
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
        // The page beside the 256 pt sidebar in a 960 × 620 window.
        let narrow = NSRect(x: 0, y: 0, width: 704, height: 620)
        let window = NSWindow(contentRect: narrow, styleMask: .borderless, backing: .buffered, defer: true)
        func view(in rect: NSRect) -> some View {
            AccountInspectorPage(model: model, book: book)
                .mainCard().confirmationHost().environment(menu).frame(width: rect.width, height: rect.height)
        }
        let host = NSHostingView(rootView: view(in: narrow))
        window.contentView = host
        host.frame = narrow
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let actions = ["Move up", "Move down", "Remove account"]
        let key = "settings.accounts.claude.work"
        var checkedRow = false
        var failures: [String] = []
        for view in descendants(host) where String(reflecting: type(of: view)).contains("RightClick.Catcher") {
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            view.rightMouseDown(with: event)
            if let shown = menu.shown, shown.owner == key + ".more" {
                precondition(shown.items.map(\.title) == actions)
                precondition(shown.items.map(\.enabled) == [true, false, true])
                let rowWidth = narrow.width - 2 * (Theme.mainCardInset + Theme.size(32 + 7))
                if abs(view.bounds.width - rowWidth) > 0.5 {
                    failures.append("Narrow account row spans \(view.bounds.width) pt, expected \(rowWidth) pt")
                }
                let row = host.convert(view.bounds, from: view)
                let bitmap = host.bitmapImageRepForCachingDisplay(in: row)!
                host.cacheDisplay(in: row, to: bitmap)
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = false
                try VNImageRequestHandler(cgImage: bitmap.cgImage!).perform([request])
                let words = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined()
                let letters = words.filter(\.isLetter)
                if !letters.contains("Worksubscriptions") || letters.contains("Usageunavailableusesyourorder") {
                    failures.append("Narrow account row rendered: \(words)")
                }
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
        precondition(press(host, key) || press(window, key), "Work row must be selectable in the stacked layout")
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        precondition(press(host, key + ".more") || press(window, key + ".more"))
        guard let narrowAnchor = menu.shown?.rect, host.bounds.contains(narrowAnchor) else {
            fatalError("Selecting a narrow account row must bring its inspector into view")
        }
        menu.close()
        if let page = descendants(host).compactMap({ $0 as? NSScrollView }).first {
            page.contentView.scroll(to: .zero)
            page.reflectScrolledClipView(page.contentView)
        }

        window.setContentSize(bounds.size)
        host.rootView = view(in: bounds)
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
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
              bar.convert(bar.bounds, to: host).maxX == host.bounds.maxX - Theme.mainCardInset else {
            print("Expected one Accounts scroller at the card’s right edge, found \(scrolls.count) scroll views")
            exit(EXIT_FAILURE)
        }
        let bottom = document.bounds.height - page.contentView.bounds.height
        precondition(bottom > 0)
        let visibleTop = page.convert(page.bounds, to: host).minY
        // The menu is centered in the inspector's 72 pt heading.
        for offset in [24, bottom / 2, bottom] {
            page.contentView.scroll(to: CGPoint(x: 0, y: offset))
            page.reflectScrolledClipView(page.contentView)
            try? await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            precondition(press(host, key + ".more") || press(window, key + ".more"), "Work inspector menu must open")
            let expected = max(anchor.midY - page.contentView.bounds.minY, visibleTop + Theme.size(10 + 36))
            if let shown = menu.shown, abs(shown.rect.midY - expected) > 0.5 {
                failures.append("Menu center at \(shown.rect.midY), expected \(expected) after scrolling \(offset) pt")
            }
            precondition(menu.shown?.items.map(\.title) == actions)
            precondition(menu.shown?.items.map(\.enabled) == [true, false, true])
            menu.close()
        }
        if !failures.isEmpty { failures.forEach { print($0) }; exit(EXIT_FAILURE) }
        page.contentView.scroll(to: .zero)
        page.reflectScrolledClipView(page.contentView)
        host.layoutSubtreeIfNeeded()
        model.connection.simulateCapabilitiesForTesting(Capabilities(canApproveReliably: true, sendText: true),
                                                        minor: Wire.accountLoginMinor)
        var removed: String?
        var reconnected: String?
        model.connection.sendStub = { message in
            if case .removeAccount(_, let id) = message { removed = id }
            if case .signInAccount(_, let id, true, nil) = message { reconnected = id }
            throw ConnectionError.notConnected
        }
        let changed = "settings.accounts.claude.changed"
        precondition(press(host, changed + ".reconnect") || press(window, changed + ".reconnect"),
                     "A changed sign-in must offer Sign in again on its row.")
        try? await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        if let sheet = window.attachedSheet {
            precondition(press(sheet, "accounts.login.ok"), "The refusal must offer OK.")
            try await Task.sleep(for: .milliseconds(200))
        }
        precondition(press(host, changed + ".more") || press(window, changed + ".more"),
                     "Reconnecting must select the changed account.")
        precondition(reconnected == "changed", "Sign in again must reconnect the row that was pressed.")
        menu.close()
        let onlyCodex = "settings.accounts.codex.work-codex"
        precondition(press(host, onlyCodex) || press(window, onlyCodex))
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        precondition(press(host, onlyCodex + ".more") || press(window, onlyCodex + ".more"))
        guard let remove = menu.shown?.items.first(where: { $0.id == onlyCodex + ".remove" }) else {
            fatalError("A provider’s last account must be removable")
        }
        menu.close()
        remove.perform()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        precondition(removed == nil)
        precondition(press(host, "settings.accounts.remove.confirm") || press(window, "settings.accounts.remove.confirm"))
        try await Task.sleep(for: .milliseconds(100))
        precondition(removed == "work-codex")
        let pageURL = URL(string: "https://example.test/sign-in")!
        var opened = [URL]()
        var loginID: String?
        var submitted: String?
        var committed: AgentAccount?
        model.connection.sendStub = { message in
            switch message {
            case .addAccount(let id, "qwen-code", "", true, nil): loginID = id
            case .submitAccountLoginCode(let id, let code) where id == loginID: submitted = code
            default: break
            }
        }
        let sheetHost = NSHostingView(rootView: AddAccountSheet(model: model, agent: .qwenCode) { committed = $0 }
            .environment(\.openURL, OpenURLAction { url in opened.append(url); return .handled }))
        window.contentView = sheetHost
        try await Task.sleep(for: .milliseconds(100))
        guard let loginID else { fatalError("A browser add must start when the sheet appears.") }
        model.connection.injectForTesting(.accountLoginStarted(requestID: loginID, link: pageURL, needsCode: true,
                                                             hint: "Paste the code.", userCode: nil))
        try await Task.sleep(for: .milliseconds(100))
        sheetHost.layoutSubtreeIfNeeded()
        precondition(opened.isEmpty && press(sheetHost, "accounts.login.open"))
        precondition(opened == [pageURL], "The user's button must open the supplied page on this Mac.")
        let fields = descendants(sheetHost).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        precondition(fields.count == 1)
        let field = fields[0]
        field.stringValue = "example"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await Task.sleep(for: .milliseconds(100))
        precondition(press(sheetHost, "accounts.add.submit"))
        try await Task.sleep(for: .milliseconds(100))
        precondition(submitted == "example" && committed == nil)
        let row = try JSONDecoder().decode(AgentAccount.self, from: Data(
            #"{"id":"verified","agent":"qwen-code","label":"","provider_id":"person-id","email":"person@example.test","signed_in":true}"#.utf8))
        let reply = AccountBook(accounts: [row], active: [], signedInAccountID: row.id)
        model.connection.injectForTesting(.accounts(requestID: nil, book: reply))
        try await Task.sleep(for: .milliseconds(50))
        precondition(committed == nil)
        model.connection.injectForTesting(.accounts(requestID: loginID, book: reply))
        try await Task.sleep(for: .milliseconds(50))
        precondition(committed == row && !window.isVisible)
        var chosenMethod: String?
        model.connection.sendStub = { message in
            if case .addAccount(_, "omp", "", true, let method) = message { chosenMethod = method }
        }
        let ompSheet = NSHostingView(rootView: AddAccountSheet(model: model, agent: .omp))
        window.contentView = ompSheet
        try await Task.sleep(for: .milliseconds(100))
        precondition(chosenMethod == nil)
        precondition(press(ompSheet, "accounts.omp.openai-codex-device"))
        try await Task.sleep(for: .milliseconds(100))
        precondition(chosenMethod == "openai-codex-device" && !window.isVisible)
        var openCodeID: String?
        model.connection.sendStub = { message in
            if case .addAccount(let id, "opencode", "", true, "openai-codex") = message { openCodeID = id }
        }
        let openCode = NSHostingView(rootView: AddAccountSheet(model: model, agent: .opencode)
            .environment(\.openURL, OpenURLAction { url in opened.append(url); return .handled }))
        window.contentView = openCode
        try await Task.sleep(for: .milliseconds(100))
        precondition(openCodeID == nil && press(openCode, "accounts.opencode.openai-codex"))
        guard let openCodeID else { fatalError("OpenCode must start the selected ChatGPT method.") }
        model.connection.injectForTesting(.accountLoginStarted(requestID: openCodeID, link: pageURL, needsCode: false,
                                                              hint: "Finish signing in on the website.", userCode: nil))
        try await Task.sleep(for: .milliseconds(150))
        precondition(opened == [pageURL, pageURL], "The local ChatGPT handoff must open once automatically.")
        precondition(!window.isVisible)
        print("The local OpenCode handoff opened the URL automatically after the upstream choice.")
        print("Choosing the OMP device method sent the matching provider route.")
        print("The browser button, paste field and correlated email completed in the hidden window.")
        print("Removing the last Codex account required confirmation and sent only its ID.")
        precondition(!window.isVisible)
        print("The sign-in sheet requested the changed account.")
        print("Work's secondary click and inspector menu both expose Move up, Move down (disabled), and Remove account.")
    }
}
