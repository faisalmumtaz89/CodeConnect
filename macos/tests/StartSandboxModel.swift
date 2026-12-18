import AppKit
import SwiftUI

@testable import CodeConnect
@testable import CodeConnectKit

/// Start's model menu says what Default runs only where the computer said it: at home, home's own description and
/// efforts; with a sandbox chosen, neither, since the sandbox's agent picks its own default. The menu is searched for
/// "Opus" (`-CC_PICKER_QUERY`), which home's Default matches by its description and a sandbox's Default does not.
/// With a sandbox chosen the form says nothing of home's agents that can't start (the fixture's Grok Build and Qwen
/// Code are signed out at home). In a window 700 pt tall the menu stands inside the pane, its card's top 8 pt in.
@main
struct StartSandboxModel {
    @MainActor static func main() {
        if let failure = check() {
            FileHandle.standardError.write(Data("FAIL: \(failure)\n".utf8))
            exit(1)
        }
        print("PASS: with a sandbox chosen, Start's Default carries none of home's model: no description, search or efforts; nor does the form speak of home's agents; the menu stands inside the pane")
    }

    @MainActor static func check() -> String? {
        precondition(RenderWindow.opensModelMenu && RenderWindow.pickerQuery == "Opus")
        RenderWindow.isolateTestLaunch()
        defer { RenderWindow.removeThrowawayData() }
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "fixture.invalid", port: 1, credential: .token("fixture"), useTLS: false), id: "mac")
        let machines = Machines(pairing: pairing, cache: EventCache(root: RenderWindow.appData),
                                relayEnrollment: RelayEnrollment(installID: "fixture"))
        let model = machines.model(for: "mac")!
        model.applyFixtures()
        let context = StartContext(model: model)
        context.load()
        guard let project = context.projects.first else { return "the fixture computer offers no folder to start in" }
        guard let home = context.modelChoices.first(where: { $0.agent == .claude && $0.isDefault })?.detail,
            home.hasPrefix("Opus 5.5")
        else { return "home's Claude Code describes no model for Default" }
        guard context.sandboxes(folder: project, agent: .claude, providers: .app()).row(.e2b) != nil else {
            return "the fixture computer offers no E2B for \(project.name)"
        }
        let draft = StartDraft()
        draft.computerID = context.id
        draft.chooseFolder(project.path, on: context.id)
        let pane = StartPane(draft: draft, addComputer: {}, openSandboxSettings: {}, started: { _ in })
            .confirmationHost().environment(machines).environment(model)
            .environment(Setup(installer: nil, pairing: pairing)).environment(AppearanceStore.shared)
            .environment(\.colorScheme, .dark)
            .frame(width: 1100, height: 700)
        let host = NSHostingView(rootView: ThemeRoot(content: pane))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        /// The menu's elements by identifier, once it is open and searched.
        func menu(after wait: Double) -> [String: NSObject] {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: wait))
            return ToolCallMeasure.elements(in: host)
        }
        /// Every word an element shows.
        func words(_ row: NSObject) -> String {
            var words: [String] = []
            func read(_ element: NSObject) {
                for name in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
                    if let text = ToolCallMeasure.attribute(element, name) as? String, !text.isEmpty { words.append(text) }
                }
                (ToolCallMeasure.attribute(element, "accessibilityChildren") as? [NSObject] ?? []).forEach(read)
            }
            read(row)
            return words.joined(separator: " | ")
        }

        /// Where the menu's card starts in the form's space: the field is centred in its 32 pt box, the card's inset
        /// inside the card, and the form's space starts inside the window's card.
        func cardTop(_ shown: [String: NSObject]) -> CGFloat? {
            guard let field = shown["picker.search"] as? NSAccessibilityProtocol else { return nil }
            return 700 - field.accessibilityFrame().midY - Theme.size(16) - MenuMetrics.inset - Theme.mainCardInset
        }

        let atHome = menu(after: 3)
        guard let found = atHome["start.model.claude.default"], words(found).contains("Opus 5.5") else {
            return "at home, searching Opus does not find Default by home's description"
        }
        guard atHome["effort.level.xhigh"] != nil else { return "at home, Default does not offer home's efforts" }
        guard let notice = atHome["agent.notice.sentence"] else {
            return "at home, the form says nothing of home's agents that can't start"
        }
        draft.sandbox = .e2b
        let inSandbox = menu(after: 0.5)
        if inSandbox["agent.notice.sentence"] != nil {
            return "with E2B chosen, the form still says why home's agents can't start: \(words(notice))"
        }
        if let found = inSandbox["start.model.claude.default"] {
            return "with E2B chosen, searching Opus still finds Default: \(words(found))"
        }
        if inSandbox["effort.level.xhigh"] != nil { return "with E2B chosen, Default still offers home's efforts" }
        guard inSandbox["start.model.claude.opus"] != nil else { return "with E2B chosen, searching Opus finds no Opus" }
        guard let top = cardTop(inSandbox) else { return "the model menu has no search field" }
        if top < PanelPlace.margin - 0.5 { return "the model menu's card starts \(top) pt into the pane, not \(PanelPlace.margin)" }
        return nil
    }
}
