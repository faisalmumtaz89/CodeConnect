import CodeConnectKit
import SwiftUI

/// A session's move between a computer and a sandbox, as rows in its own pane (C9, C11): where it is going and when the
/// person asked, the steps ticking off, the agent's sign-in there waiting on the person, and Cancel until home has the
/// code. Once the session is there the rows fold into one line; a move that failed says so in the step's words. Each line
/// stands as the timeline's notices do: its mark at the column's side, its words where theirs are.
struct SandboxMoveRows: View {
    let flow: SandboxFlow
    /// The notice of a failed move was read.
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch flow.outcome {
            case .cancelled:
                EmptyView()
            case .failed(let words):
                line(mark: AnyView(StateIcon(status: .failed)), text: SandboxMoveWords.failed(flow, words), id: "failed")
                HStack {
                    Spacer()
                    ActionButton(title: "OK", key: nil, prominent: false, id: "session.move.ok", action: dismiss)
                }
                .padding(.top, Theme.size(8))
            case .opened:
                line(mark: AnyView(check), text: SandboxMoveWords.folded(flow), id: "folded")
            case .running:
                running
            }
        }
        .padding(.horizontal, Theme.size(28))
        .padding(.bottom, Theme.panelGap)
        .onConversationColumn()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.move")
    }

    private var running: some View {
        VStack(alignment: .leading, spacing: Theme.size(14)) {
            HStack(spacing: Theme.size(8)) {
                Image(systemName: "info.circle").font(.system(size: Theme.size(11))).foregroundStyle(Theme.text3)
                    .frame(width: Theme.size(13))
                Text(SandboxMoveWords.header(flow)).font(Theme.ui(12.5)).foregroundStyle(Theme.text2)
            }
            .frame(height: Theme.size(24))
            .padding(.bottom, -Theme.size(4.5))
            // Rows land as the steps are reached.
            ForEach(flow.lines.filter { $0.mark != .waiting }) { step in
                row(step)
                if step.id == .signingIn, step.mark == .needsYou {
                    // Under the step's words, past its 13 pt mark and the row's 8 pt gap.
                    SandboxSignInView(step: flow, width: 432).padding(.leading, Theme.size(21)).padding(.top, Theme.size(5))
                }
            }
            // One Cancel: the sign-in step's own, once it has one.
            if flow.canCancel, !(flow.needsYou && flow.signIn.map(SandboxSignInView.drawsCancel) == true) {
                HStack {
                    Spacer()
                    ActionButton(title: SandboxStartWords.cancel, key: "Esc", prominent: false, id: "session.move.cancel", action: flow.cancel)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
    }

    private func row(_ step: SandboxFlow.Line) -> some View {
        HStack(spacing: Theme.size(8)) {
            mark(step.mark).frame(width: Theme.size(13), height: Theme.size(13))
            Text(step.text).font(Theme.ui(12.5)).foregroundStyle(step.mark == .done ? Theme.text2 : Theme.text)
            Spacer(minLength: Theme.size(8))
            if let took = step.took {
                Text(took).font(Theme.code(11)).foregroundStyle(Theme.text3)
            }
        }
        .padding(.trailing, Theme.size(25))
        .frame(height: Theme.size(24))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.move.step.\(step.id.rawValue)")
    }

    private func line(mark: AnyView, text: String, id: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.size(8)) {
            mark.frame(width: Theme.size(13), height: Theme.size(13))
            Text(text).font(Theme.ui(12.5)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("session.move.\(id)")
    }

    private var check: some View {
        Image(systemName: "checkmark").font(.system(size: Theme.size(10), weight: .semibold)).foregroundStyle(Theme.text3)
    }

    @ViewBuilder private func mark(_ mark: SandboxFlow.Line.Mark) -> some View {
        switch mark {
        case .done: check
        case .running: ProgressView().controlSize(.small).scaleEffect(0.6)
        case .waiting: EmptyView()
        case .needsYou: StateIcon(status: .blocked)
        }
    }
}
