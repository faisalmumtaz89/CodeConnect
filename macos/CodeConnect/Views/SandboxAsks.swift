import CodeConnectKit
import SwiftUI

/// Moving a session between a computer and a sandbox (C8 out of a computer, C11 home from a sandbox), asked once in the
/// window's cards from what this Mac holds of the session and its sandbox; the steps then show in the session's own timeline.
private struct SandboxAsk {
    let row: FleetRow
    let words: AskWords
}

extension View {
    /// Asks about moving the session `request` names, once it is set; any answer lets it go. `started` runs once the move
    /// has begun.
    func movesSession(_ request: Binding<FleetRow?>, providers: SandboxProviders, started: @escaping (FleetRow) -> Void) -> some View {
        modifier(MovesSession(request: request, providers: providers, started: started))
    }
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
            .confirmation($asking) { ask in
                Confirmation(
                    title: ask.words.title, items: ask.words.items, message: ask.words.note,
                    answers: [
                        .init(title: ask.words.cancel, kind: .cancel, id: "move.cancel"),
                        .init(title: ask.words.confirm, kind: .plain, id: "move.confirm", takesReturn: true) { begin(ask.row) },
                    ])
            }
            .confirmation($note) { note in
                Confirmation(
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
