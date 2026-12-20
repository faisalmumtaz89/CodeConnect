import CodeConnectKit
import SwiftUI

/// What a session in a sandbox is asked before it moves or ends, in the app's cards: Move (C8 out of a computer, C11 home
/// from a sandbox) and End (C12), each asking once, from what this phone holds of the session and its sandbox; the steps
/// then show in the session's own screen.
private struct SandboxAsk {
    let row: FleetRow
    let words: AskWords
    /// End's card of a start another device began, which only ever gives the start up.
    var start = false
}

extension View {
    /// Asks about moving the session `request` names, once it is set; any answer lets it go. `started` runs once the move
    /// has begun.
    func movesSession(_ request: Binding<FleetRow?>, providers: SandboxProviders, started: @escaping (FleetRow) -> Void) -> some View {
        modifier(MovesSession(request: request, providers: providers, started: started))
    }

    /// Asks about ending the session in a sandbox that `request` names, once it is set.
    func endsSandboxSession(_ request: Binding<FleetRow?>) -> some View { modifier(EndsSandboxSession(request: request)) }
}

private struct MovesSession: ViewModifier {
    @Environment(Machines.self) private var machines
    @Binding var request: FleetRow?
    let providers: SandboxProviders
    let started: (FleetRow) -> Void
    @State private var asking: SandboxAsk?
    @State private var note: String?

    func body(content: Content) -> some View {
        content
            .onChange(of: request?.id) {
                guard let row = request else { return }
                request = nil
                Task {
                    if let words = await machines.moveAsk(for: row, providers: providers) { asking = SandboxAsk(row: row, words: words) }
                }
            }
            .ccConfirmation($asking) { ask in
                CCConfirmation(
                    title: ask.words.title, message: ask.words.message,
                    answers: [
                        .init(title: ask.words.cancel, kind: .cancel, id: "move.cancel"),
                        .init(title: ask.words.confirm, kind: .plain, id: "move.confirm") { begin(ask.row) },
                    ])
            }
            .ccConfirmation($note) { note in
                CCConfirmation(
                    title: SandboxMoveWords.failedTitle, message: note, answers: [.init(title: "OK", kind: .ok, id: "move.ok")])
            }
    }

    private func begin(_ row: FleetRow) {
        do {
            try machines.move(row, providers: providers)
            started(row)
        } catch {
            note = error.localizedDescription
        }
    }
}

private struct EndsSandboxSession: ViewModifier {
    @Environment(Machines.self) private var machines
    @Binding var request: FleetRow?
    @State private var asking: SandboxAsk?
    @State private var note: String?

    func body(content: Content) -> some View {
        content
            .onChange(of: request?.id) {
                guard let row = request else { return }
                request = nil
                Task {
                    let start = machines.canEndStart(row)
                    if let words = await machines.endAsk(for: row) {
                        asking = SandboxAsk(row: row, words: words, start: start)
                    } else {
                        note = "This \(HostDevice.current.name) holds no key to the sandbox the session is in."
                    }
                }
            }
            .ccConfirmation($asking) { ask in
                CCConfirmation(
                    title: ask.words.title, message: ask.words.message,
                    answers: [
                        .init(title: ask.words.cancel, kind: .cancel, id: "endRun.cancel"),
                        .init(title: ask.words.confirm, kind: .destructive, id: "endRun.confirm") { end(ask) },
                    ])
            }
            .ccConfirmation($note) { note in
                CCConfirmation(
                    title: FleetWords.endFailedTitle, message: note, answers: [.init(title: "OK", kind: .ok, id: "endRun.ok")])
            }
    }

    private func end(_ ask: SandboxAsk) {
        Task {
            do { try await machines.end(ask.row, start: ask.start) } catch { note = error.localizedDescription }
        }
    }
}
