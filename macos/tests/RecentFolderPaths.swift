import AppKit
import SwiftUI

@testable import CodeConnect
@testable import CodeConnectKit

/// At the ordinary picker width, swapping two "service" checkouts must change what the user sees.
@main
struct RecentFolderPaths {
    @MainActor static func main() {
        if let failure = check() {
            FileHandle.standardError.write(Data("FAIL: \(failure)\n".utf8))
            exit(1)
        }
        print("PASS: the parent directories distinguish same-named recent folders")
    }

    @MainActor static func check() -> String? {
        precondition(ProcessInfo.processInfo.arguments.contains("-CC_FIXTURE"))
        RenderWindow.isolateTestLaunch()
        defer { RenderWindow.removeThrowawayData() }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "fixture.invalid", port: 1, credential: .token("fixture"), useTLS: false), id: "mac")
        let machines = Machines(pairing: pairing, cache: EventCache(root: RenderWindow.appData),
                                relayEnrollment: RelayEnrollment(installID: "fixture"))
        let model = machines.model(for: "mac")!
        model.applyFixtures()
        precondition(!machines.startContexts.isEmpty)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        let moment = NumericField.moment(at: Date(timeIntervalSinceReferenceDate: 0), still: true, hover: nil, ripples: [])
        let pane = StartPane(draft: StartDraft(), addComputer: {}, started: { _ in })
            .confirmationHost().environment(machines).environment(model)
            .environment(Setup(installer: nil, pairing: pairing)).environment(AppearanceStore.shared)
            .environment(\.numericFieldMoment, moment).environment(\.colorScheme, .dark)
            .frame(width: 1100, height: 700)
        let host = NSHostingView(rootView: ThemeRoot(content: pane))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host

        func projects(_ parents: [String], name: String = "service") {
            let prefix = "/srv/engineering/long-lived-checkouts/shared-platform/integration-tests"
            model.starter.receive(projects: parents.map {
                StartProject(path: "\(prefix)/\($0)/\(name)", name: name, lastUsed: .distantPast,
                             lastAgent: nil, gitBranch: nil, exists: true)
            }, agents: model.starter.agents)
        }

        func capture() -> Data {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            // The two unselected rows, above the folder chip. Leave the draft and its blinking caret outside.
            let rows = NSRect(x: 340, y: host.isFlipped ? 250 : 380, width: 450, height: 70)
            let bitmap = host.bitmapImageRepForCachingDisplay(in: rows)!
            host.cacheDisplay(in: rows, to: bitmap)
            return bitmap.representation(using: .png, properties: [:])!
        }

        let original = ["common", "billing", "inventory"]
        projects(original)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
        let first = capture()
        projects(original, name: "another-service")
        guard capture() != first else { return "Recent folders did not render in the test window" }
        projects(["common", "inventory", "billing"])
        let swapped = capture()
        projects(original)
        guard capture() == first else { return "Repeated capture of the original folders changed" }
        guard swapped != first else { return "Swapping billing/service and inventory/service left the rows identical" }
        precondition(!window.isVisible)
        return nil
    }
}
