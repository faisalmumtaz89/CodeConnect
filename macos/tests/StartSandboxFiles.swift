import AppKit
import SwiftUI

@testable import CodeConnect
@testable import CodeConnectKit

/// With a sandbox chosen, Start's box takes no files, as for a computer that takes none: no paperclip, and files already
/// in its tray say why under it.
@main
struct StartSandboxFiles {
    @MainActor static func main() {
        if let failure = check() {
            FileHandle.standardError.write(Data("FAIL: \(failure)\n".utf8))
            exit(1)
        }
        print("PASS: with a sandbox chosen the box draws no paperclip, and its tray says why its files can't go")
    }

    @MainActor static func check() -> String? {
        precondition(ProcessInfo.processInfo.arguments.contains("-CC_FIXTURE"))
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
        guard let project = context.projects.first, let agent = context.defaultChoice(for: project)?.agent else {
            return "the fixture computer offers no folder to start in"
        }
        guard context.sandboxes(folder: project, agent: agent, providers: .app()).row(.e2b) != nil else {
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
        func shown(after wait: Double = 0.5) -> [String: NSObject] {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: wait))
            return ToolCallMeasure.elements(in: host)
        }

        guard shown(after: 2)["start.attach"] != nil else { return "at home the box draws no paperclip" }
        draft.sandbox = .e2b
        if shown()["start.attach"] != nil { return "with E2B chosen the box still draws its paperclip" }

        draft.sandbox = nil
        draft.attach(name: "notes.md", size: 5) { Data("notes".utf8) }
        _ = shown()
        draft.sandbox = .e2b
        // The line is static text: its words are its label or its value.
        let reason = shown()["session.composer.files.reason"].flatMap { line in
            ["accessibilityLabel", "accessibilityValue"].lazy.compactMap { ToolCallMeasure.attribute(line, $0) as? String }
                .first { !$0.isEmpty }
        }
        if reason != StartSandboxWords.noFiles {
            return "a file attached at home says nothing under the tray once E2B is chosen (\(reason ?? "no line"))"
        }
        return nil
    }
}
