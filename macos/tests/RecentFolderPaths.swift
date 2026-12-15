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
        if let failure = checkLateStart(machines, model) { return failure }
        let moment = NumericField.moment(at: Date(timeIntervalSinceReferenceDate: 0), still: true, hover: nil, ripples: [])
        let pane = StartPane(draft: StartDraft(), addComputer: {}, openSandboxSettings: {}, started: { _ in })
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

    @MainActor @Observable final class Selection {
        var opened: String?
    }

    @MainActor private static func checkLateStart(_ machines: Machines, _ model: AppModel) -> String? {
        let context = StartContext(model: model)
        context.load()
        guard let project = context.projects.first, let pick = context.defaultChoice(for: project),
              let row = machines.fleet.first, let elsewhere = machines.fleet.dropFirst().first?.id
        else { return "Missing start fixture" }
        let draft = StartDraft()
        draft.computerID = context.id
        draft.chooseFolder(project.path, on: context.id)
        let selection = Selection()
        let root = MainWindow(
            layout: .constant(ListLayout()), filter: .constant(nil), opened: Bindable(selection).opened,
            pendingAdd: .constant(nil), settings: .constant(nil), startDraft: draft)
            .confirmationHost().environment(machines).environment(model)
            .environment(Setup(installer: nil, pairing: model.pairing)).environment(AppearanceStore.shared)
            .frame(width: 1100, height: 700)
        let host = NSHostingView(rootView: ThemeRoot(content: root))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        }
        settle()
        for (withdrawn, edited) in [(false, false), (true, false), (true, true)] {
            draft.message = "Review tests"
            let ask = StartDraft.Ask(computerID: context.id, folderPath: project.path, place: nil,
                                     agent: pick.agent, model: pick.model, message: draft.message)
            let id = model.starter.start(project: project, agent: pick.agent, prompt: draft.message, machineName: "Mac")
            draft.didSend(id, asking: ask)
            if withdrawn {
                model.starter.stopRetrying(id)
                draft.withdraw()
                // Another session is open, so no form is up when the withdrawn start begins after all.
                selection.opened = elsewhere
                settle()
            }
            if edited {
                draft.message = "Document the migration"
                draft.attach(name: "notes.md", size: 5) { Data("hello".utf8) }
            }
            let files = draft.files
            model.starter.resolve(id, .started(sessionUID: row.id))
            selection.opened = row.id
            settle()
            if !withdrawn && draft.sent != nil { return "Ordinary start was not consumed" }
            selection.opened = nil
            settle()
            if selection.opened != nil { return "New Session opened the withdrawn start's session again" }
            if edited {
                guard draft.message == "Document the migration", draft.files == files else {
                    return "Opening the withdrawn session erased the edited message or file"
                }
            } else if draft.sent != nil || !draft.message.isEmpty {
                return "The unchanged start was not consumed on returning to the form"
            }
            print("PASS start withdrawn=\(withdrawn) edited=\(edited)")
        }
        return checkNewSessionInAnotherFolder(model: model, draft: draft, context: context, project: project, pick: pick,
                                              row: row, elsewhere: elsewhere, selection: selection, settle: settle)
    }

    /// An unedited withdrawn start whose session was opened from the list leaves nothing in the next form, whichever
    /// folder New Session is asked for.
    @MainActor private static func checkNewSessionInAnotherFolder(
        model: AppModel, draft: StartDraft, context: StartContext, project: StartProject, pick: StartModelChoice,
        row: FleetRow, elsewhere: String, selection: Selection, settle: () -> Void
    ) -> String? {
        guard let other = context.projects.first(where: { $0.path != project.path }) else { return "Missing second folder" }
        draft.message = "Review tests"
        draft.attach(name: "notes.md", size: 5) { Data("hello".utf8) }
        let ask = StartDraft.Ask(computerID: context.id, folderPath: project.path, place: nil,
                                 agent: pick.agent, model: pick.model, message: draft.message)
        let id = model.starter.start(project: project, agent: pick.agent, prompt: draft.message, machineName: "Mac")
        draft.didSend(id, asking: ask)
        model.starter.stopRetrying(id)
        draft.withdraw()
        selection.opened = elsewhere
        settle()
        model.starter.resolve(id, .started(sessionUID: row.id))
        selection.opened = row.id
        settle()
        draft.chooseFolder(other.path, on: context.id)
        selection.opened = nil
        settle()
        if selection.opened != nil { return "New Session in another folder opened the withdrawn start's session again" }
        guard draft.message.isEmpty, draft.files.isEmpty else {
            return "The started session's message or file stayed in the next form"
        }
        print("PASS new session in another folder after a withdrawn start")
        return nil
    }
}
