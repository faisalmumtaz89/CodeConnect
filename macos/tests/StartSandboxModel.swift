import AppKit
import SwiftUI

@testable import CodeConnect
@testable import CodeConnectKit

/// Start's model menu names the model Default runs only where the computer said it: at home, home's own description;
/// with a sandbox chosen, none, since the sandbox's agent picks its own default.
@main
struct StartSandboxModel {
    @MainActor static func main() {
        if let failure = check() {
            FileHandle.standardError.write(Data("FAIL: \(failure)\n".utf8))
            exit(1)
        }
        print("PASS: with a sandbox chosen, Default in Start's model menu names no model of home's")
    }

    @MainActor static func check() -> String? {
        precondition(ProcessInfo.processInfo.arguments.contains("-CC_MODEL_MENU"))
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
        /// Every word the menu's Claude Code Default row shows, once the menu is open.
        func defaultRow(after wait: Double) -> String? {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: wait))
            guard let row = ToolCallMeasure.elements(in: host)["start.model.claude.default"] else { return nil }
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

        guard let atHome = defaultRow(after: 3) else { return "Start's model menu did not open on Claude Code's Default" }
        guard atHome.contains("Opus 5.5") else { return "at home, Default does not say home's model: \(atHome)" }
        draft.sandbox = .e2b
        guard let inSandbox = defaultRow(after: 0.5) else { return "with E2B chosen the menu lost its Default row" }
        if inSandbox.contains("Opus 5.5") { return "with E2B chosen, Default still names home's model: \(inSandbox)" }
        return nil
    }
}
