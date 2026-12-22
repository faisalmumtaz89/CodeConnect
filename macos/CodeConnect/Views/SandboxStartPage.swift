import CodeConnectKit
import SwiftUI

/// The page of a session begun in a sandbox, in the form's place: the step under way as its heading, the steps with
/// their marks, and at the sign-in step what the person does to approve the agent there (Cancel stops the start from the
/// first step on). When the session opens the page gives way to it; a page coming up on a start already opened or
/// cancelled gives way to the form.
struct SandboxStartPage: View {
    let flow: SandboxFlow
    /// Back to the form.
    let close: () -> Void
    let started: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if case .failed(let words) = flow.outcome {
                failed(words)
            } else {
                starting
            }
        }
        .onChange(of: flow.outcome) { _, outcome in finish(outcome) }
        .task { if !flow.holdsStartPage { close() } }
    }

    private func finish(_ outcome: SandboxFlow.Outcome) {
        switch outcome {
        case .opened(let uid): started(uid)
        case .cancelled: close()
        case .running, .failed: break
        }
    }

    private var starting: some View {
        VStack(alignment: .leading, spacing: Theme.size(14)) {
            Text(flow.headline).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
            VStack(alignment: .leading, spacing: Theme.size(8)) {
                ForEach(flow.lines) { line in
                    step(line)
                    if line.id == .signingIn, line.mark == .needsYou { SandboxSignInView(step: flow, width: 420).padding(.leading, Theme.size(20)) }
                }
            }
        }
        .frame(width: Theme.size(440), alignment: .leading)
        .padding(.vertical, Theme.size(18))
    }

    private func step(_ line: SandboxFlow.Line) -> some View {
        HStack(spacing: Theme.size(6)) {
            mark(line.mark).frame(width: Theme.size(14), height: Theme.size(14))
            Text(line.text).font(Theme.ui(12.5)).foregroundStyle(line.mark == .done ? Theme.text2 : Theme.text)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("start.sandbox.step.\(line.id.rawValue)")
    }

    @ViewBuilder private func mark(_ mark: SandboxFlow.Line.Mark) -> some View {
        switch mark {
        case .done:
            Image(systemName: "checkmark.circle.fill").font(.system(size: Theme.size(12))).foregroundStyle(Theme.text2)
        case .running:
            ProgressView().controlSize(.small).scaleEffect(0.7)
        case .waiting:
            Image(systemName: "circle.dashed").font(.system(size: Theme.size(12))).foregroundStyle(Theme.text3)
        case .needsYou:
            StateIcon(status: .blocked)
        }
    }

    // MARK: Failed

    private func failed(_ words: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.size(10)) {
            Text(SandboxStartWords.failedTitle(flow.provider)).font(Theme.ui(19, .semibold)).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(words).font(Theme.ui(13.5)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack {
                ActionButton(title: SandboxStartWords.close, key: nil, prominent: false, id: "start.sandbox.close", action: close)
            }
            .padding(.top, Theme.size(6))
        }
        .padding(18)
    }
}
