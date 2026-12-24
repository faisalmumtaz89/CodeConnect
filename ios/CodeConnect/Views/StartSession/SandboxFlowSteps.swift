import CodeConnectKit
import SwiftUI

/// The steps of a sandbox flow, ticking off: shown by a start's page and, as a move's rows, in the session itself. Cancel
/// stays until home has the code.
struct SandboxFlowSteps: View {
    let flow: SandboxFlow
    /// A move's rows land as its steps are reached and tick off with the plain check (C9); a start's page lists them all
    /// (C5).
    var asRows = false

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.lg) {
            VStack(alignment: .leading, spacing: CC.space.sm) {
                ForEach(flow.lines.filter { !asRows || $0.mark != .waiting }) { step($0) }
            }
            if flow.canCancel { cancel }
        }
        .allowsInSandboxes(flow)
    }

    private static let markSize = CCProgressRing.Size.sm.rawValue

    private func step(_ line: SandboxFlow.Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
            Group {
                switch line.mark {
                case .done where asRows:
                    CCIcon("check", size: Self.markSize, maxSize: Self.markSize).foregroundStyle(CC.text.tertiary)
                case .done:
                    CCIcon("check-circle-fill", size: Self.markSize, maxSize: Self.markSize).foregroundStyle(CC.color.success)
                case .running:
                    CCProgressRing()
                case .waiting:
                    CCIcon("circle-dashed", size: Self.markSize, maxSize: Self.markSize).foregroundStyle(CC.text.tertiary)
                }
            }
            .ccMark(beside: CC.type.body)
            .ccGutterMark()
            Text(line.text)
                .ccType(CC.type.body)
                .foregroundStyle(line.mark == .done ? CC.text.secondary : CC.text.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("sandbox-start-step-\(line.id.rawValue)")
    }

    private var cancel: some View {
        CCButton(SandboxStartWords.cancel, variant: .secondary) { flow.cancel() }
            .padding(.leading, TimelineSpine.content)
            .accessibilityIdentifier("sandbox-start-cancel")
    }
}

/// A session's move between a computer and a sandbox, as the steps above its reply box (C9, C11): where it is going and
/// when the person asked, and the steps ticking off. Once the session is there the steps fold into one line; a move that
/// failed says so in the step's words. Each line stands as the timeline's notices do, its mark in the gutter and its
/// words on the content column, where the steps' words are.
struct SandboxMoveSteps: View {
    let flow: SandboxFlow
    /// The notice of a failed move was read.
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: CC.space.sm) {
            switch flow.outcome {
            case .cancelled:
                EmptyView()
            case .failed(let words):
                line("warning", CC.color.danger, SandboxMoveWords.failed(flow, words), CC.color.danger)
                CCButton("OK", variant: .secondary, action: dismiss)
                    .padding(.leading, TimelineSpine.content)
                    .accessibilityIdentifier("session-move-ok")
            case .opened:
                line("check-circle", CC.text.tertiary, SandboxMoveWords.folded(flow), CC.text.tertiary)
            case .running:
                line("info", CC.text.tertiary, SandboxMoveWords.header(flow), CC.text.secondary)
                SandboxFlowSteps(flow: flow, asRows: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, CC.space.md)
        .padding(.top, CC.space.sm)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session-move")
    }

    private func line(_ mark: String, _ markColor: Color, _ words: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TimelineSpine.gap) {
            CCIcon(mark, size: TimelineSpine.mark, weight: .medium, maxSize: CCColumn.markMaxSize)
                .foregroundStyle(markColor)
                .ccGutterMark()
                .ccMark(beside: CC.type.footnote)
            Text(words).ccType(CC.type.footnote).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
        }
    }
}
