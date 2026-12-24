// Run against a Debug build of the Mac app, with its signed-in account fixture.
import AppKit
import SwiftUI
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
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: true)
        let host = NSHostingView(
            rootView: AccountsPage(model: model, book: book)
                .mainCard().confirmationHost().environment(menu).frame(width: bounds.width, height: bounds.height))
        window.contentView = host
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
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
        func pressed(_ id: String) -> Bool { press(host, id) || press(window, id) }

        // A secondary click on a row opens its menu: Use for New Sessions, then Remove, in red.
        let work = "settings.accounts.claude.work"
        var menuOpened = false
        for view in descendants(host) where String(reflecting: type(of: view)).contains("RightClick.Catcher") {
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            view.rightMouseDown(with: event)
            if let shown = menu.shown, shown.owner == work + ".more" {
                precondition(shown.items.map(\.title) == ["Use for New Sessions", "Remove Work subscriptions"], "\(shown.items.map(\.title))")
                precondition(shown.items.map(\.destructive) == [false, true])
                // With Spread usage on, Work is enabled: checked, and offered so it can be turned off.
                precondition(shown.items.map(\.symbol) == ["checkmark", PanelSymbol.remove])
                precondition(shown.items.map(\.enabled) == [true, true])
                menuOpened = true
            }
            menu.close()
        }
        precondition(menuOpened, "A secondary click on Work must open Work's menu.")

        // Its ⋯ opens the same menu; a provider's only account, not in use, is offered Use for New Sessions unchecked.
        let onlyCodex = "settings.accounts.codex.work-codex"
        precondition(pressed(onlyCodex + ".more"), "The ⋯ of a row must open its menu.")
        guard let shown = menu.shown, shown.owner == onlyCodex + ".more" else { fatalError("The ⋯ must open its row's menu") }
        precondition(shown.items.map(\.symbol) == ["", PanelSymbol.remove])
        precondition(shown.items.map(\.enabled) == [true, true])
        guard let remove = shown.items.first(where: { $0.id == onlyCodex + ".remove" }) else {
            fatalError("A provider’s last account must be removable")
        }
        menu.close()

        // A Claude account's menu allows it in sandboxes: the sign-in window for that account, which takes the computer's
        // word that it is allowed. No other agent's account has it.
        model.connection.simulateCapabilitiesForTesting(Capabilities(canApproveReliably: true, sendText: true),
                                                        minor: Wire.sandboxStartMinor)
        var allowing: String?
        model.connection.sendStub = { message in
            if case .signInAccount(let id, "work", true, "sandboxes") = message { allowing = id }
        }
        func workMenu() -> RowMenu.Item {
            precondition(pressed(work + ".more"), "The ⋯ of a row must open its menu.")
            guard let shown = menu.shown, shown.items.map(\.id) == [".use", ".sandboxes", ".remove"].map({ work + $0 })
            else { fatalError("Allow in Sandboxes stands between Use for New Sessions and Remove: \(menu.shown?.items.map(\.title) ?? [])") }
            menu.close()
            return shown.items[1]
        }
        let allow = workMenu()
        precondition(allow.title == "Allow in Sandboxes" && allow.symbol == "cloud" && allow.enabled)
        precondition(pressed(onlyCodex + ".more") && menu.shown?.items.count == 2, "Codex needs no approval for sandboxes.")
        menu.close()
        allow.perform()
        try await Task.sleep(for: .milliseconds(300))
        // The window is hidden, so its sheet is made and never attached.
        guard let allowing, let sheet = NSApp.windows.first(where: { $0 !== window }) else { fatalError("Allow in Sandboxes must open the sign-in window.") }
        model.connection.injectForTesting(.accountLoginStarted(
            requestID: allowing, link: URL(string: "https://example.test/sign-in")!, needsCode: true,
            hint: "Paste the code from Claude here.", userCode: nil))
        try await Task.sleep(for: .milliseconds(100))
        func says(_ words: String) -> Bool {
            func holds(_ object: NSObject, _ depth: Int = 0) -> Bool {
                func attr(_ name: String) -> AnyObject? {
                    let sel = NSSelectorFromString(name)
                    return object.responds(to: sel) ? object.perform(sel)?.takeUnretainedValue() : nil
                }
                if attr("accessibilityLabel") as? String == words || attr("accessibilityValue") as? String == words { return true }
                return depth < 50 && (attr("accessibilityChildren") as? [NSObject] ?? []).contains { holds($0, depth + 1) }
            }
            return holds(sheet)
        }
        for words in ["Allow Claude in sandboxes", "Claude Code · Work subscriptions",
                      "Approve with this account. It lasts a year on \(model.machineName ?? "your computer")."] {
            precondition(says(words), "The window must say: \(words)")
        }
        let allowed = AccountBook(
            accounts: try book.accounts.map { row in
                guard row.id == "work" else { return row }
                return try JSONDecoder().decode(AgentAccount.self, from: Data(
                    #"{"id":"work","agent":"claude","label":"Work subscriptions","signed_in":true,"sandboxes":true}"#.utf8))
            }, active: book.active, settings: book.settings, signedInAccountID: "work")
        model.connection.injectForTesting(.accounts(requestID: nil, book: allowed))
        model.connection.injectForTesting(.accounts(requestID: allowing, book: allowed))
        try await Task.sleep(for: .milliseconds(500))
        precondition(!says("Couldn’t allow Claude in sandboxes"), "An account the computer lists allowed must not be refused.")
        host.layoutSubtreeIfNeeded()

        // A sign-in that no longer matches is asked for again by pressing its row.
        model.connection.simulateCapabilitiesForTesting(Capabilities(canApproveReliably: true, sendText: true),
                                                        minor: Wire.accountLoginMinor)
        var removed: String?
        var reconnected: String?
        var activated: String?
        var activatedForNewSessionsOnly: Bool?
        model.connection.sendStub = { message in
            if case .removeAccount(_, let id) = message { removed = id }
            if case .activateAccount(_, _, let id, let only) = message { activated = id; activatedForNewSessionsOnly = only }
            if case .signInAccount(_, let id, true, nil) = message { reconnected = id }
            throw ConnectionError.notConnected
        }
        precondition(pressed("settings.accounts.claude.changed"), "A changed sign-in must be asked for again from its row.")
        try? await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        if let sheet = window.attachedSheet {
            precondition(press(sheet, "accounts.login.ok"), "The refusal must offer OK.")
            try await Task.sleep(for: .milliseconds(200))
        }
        precondition(reconnected == "changed", "Sign in again must reconnect the row that was pressed.")

        precondition(pressed(onlyCodex), "A row not in use must be pressable.")
        try await Task.sleep(for: .milliseconds(100))
        precondition(activated == "work-codex", "Pressing an account that is not in use must move the agent's sessions to it.")
        precondition(activatedForNewSessionsOnly == false, "Pressing the row must move the sessions, not only new ones.")

        // The Active row moves the agent's sessions still on another account to it; the computer moves none already on it.
        activated = nil
        precondition(book.accounts(for: .grok).map { book.showsActive($0, for: .grok) } == [true], "Grok's only account is Active.")
        precondition(pressed("settings.accounts.grok.work-grok"), "The Active row must be pressable.")
        try await Task.sleep(for: .milliseconds(100))
        precondition(activated == "work-grok" && activatedForNewSessionsOnly == false,
                     "Pressing the Active row must move the agent's sessions on other accounts to it.")

        // Use for New Sessions in its ⋯ makes the account the one new sessions use and moves no running session.
        activated = nil
        model.connection.simulateCapabilitiesForTesting(Capabilities(canApproveReliably: true, sendText: true),
                                                        minor: Wire.newSessionsOnlyMinor)
        precondition(pressed(onlyCodex + ".more"), "The ⋯ of a row must open its menu.")
        guard let use = menu.shown?.items.first(where: { $0.id == onlyCodex + ".use" }) else { fatalError("Missing Use for New Sessions") }
        use.perform()
        try await Task.sleep(for: .milliseconds(100))
        precondition(activated == "work-codex" && activatedForNewSessionsOnly == true,
                     "Use for New Sessions must choose the account for new sessions only.")
        menu.close()
        model.connection.simulateCapabilitiesForTesting(Capabilities(canApproveReliably: true, sendText: true),
                                                        minor: Wire.accountLoginMinor)

        remove.perform()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        precondition(removed == nil)
        precondition(pressed("settings.accounts.remove.confirm"))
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
        precondition(!(field is NSSecureTextField))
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
        guard let openCodeID else { fatalError("OpenCode must start the selected ChatGPT method.") }
        model.connection.injectForTesting(.accountLoginStarted(requestID: openCodeID, link: pageURL, needsCode: false,
                                                              hint: "Finish signing in on the website.", userCode: nil))
        try await Task.sleep(for: .milliseconds(150))
        precondition(opened == [pageURL], "OpenCode's sign-in page opens only when the person asks.")
        precondition(!window.isVisible)
        print("OpenCode started its only method and left its sign-in page for the person to open.")
        print("Choosing the OMP device method sent the matching provider route.")
        print("The browser button, paste field and correlated email completed in the hidden window.")
        print("Removing the last Codex account required confirmation and sent only its ID.")
        precondition(!window.isVisible)
        print("The sign-in sheet requested the changed account.")
        print("Allow in Sandboxes opened the sign-in window for that Claude account alone and took the computer's word.")
        print("Work's secondary click and an account's ⋯ both open its menu: Use for New Sessions and Remove.")
    }
}
