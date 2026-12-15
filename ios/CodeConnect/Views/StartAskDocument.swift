import CodeConnectKit
import SwiftUI

/// A session's ask to start sessions, read whole in the Decision sheet (board 49, pick 1 A): its heading, its trail (or,
/// once closed, why nothing started), this session, then each session it would start with its agent, model, effort and
/// mode, its whole brief and its branch. Read-only: the phone answers the ask as raised.
struct StartAskDocument: View {
    let ask: StartAsk
    /// The session that asked, for each row's chips.
    let session: SessionSummary?
    /// What the session that asked is called, as its list row names it: its title, else its folder.
    let title: String
    /// In the trail's place once the ask is closed with nothing started.
    var closedLine: String?
    /// The computer the session that asked runs on, which a row without a sandbox runs on too.
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: CC.rhythm.textSurface) {
            VStack(alignment: .leading, spacing: CC.space.xxs) {
                Text(StartAskWords.heading(ask.rows.count))
                    .ccType(CC.type.title)
                    .foregroundStyle(CC.text.primary)
                    .accessibilityAddTraits(.isHeader)
                Text(closedLine ?? StartAskWords.trail(ask.trail))
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline, spacing: CC.space.xs) {
                Text(verbatim: title)
                    .ccType(CC.type.callout)
                    .foregroundStyle(CC.text.secondary)
                    .ccFade()
                Text(StartAskWords.thisSession)
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .layoutPriority(1)
            }
            .accessibilityElement(children: .combine)
            ForEach(Array(ask.rows.enumerated()), id: \.offset) { _, row in
                rowView(row)
            }
        }
    }

    private func rowView(_ row: StartAsk.Row) -> some View {
        let chips = session.map { StartAsk.chips(row, session: $0) }
        let words = [row.agent.displayName, chips?.model, chips?.effort, chips?.mode].compactMap { $0 }.joined(separator: " · ")
        let place = chips?.place ?? model.machineName
        let keyless = StartAsk.provider(of: row).flatMap { SandboxRecords.key(for: $0) == nil ? $0 : nil }
        return VStack(alignment: .leading, spacing: CC.space.xs) {
            Text(verbatim: row.title.displaySafe)
                .ccType(CC.type.rowTitle)
                .foregroundStyle(CC.text.primary)
            // The place chip is white once changed to a sandbox, grey on the session's own computer.
            let wordsColor = chips?.danger == true ? CC.color.danger : CC.text.secondary
            let placeColor = chips?.place != nil ? CC.text.primary : CC.text.secondary
            Text("\(Text(verbatim: words + " · ").foregroundStyle(wordsColor))\(Text(verbatim: place ?? "").foregroundStyle(placeColor))")
            .ccType(CC.type.footnote)
            .accessibilityIdentifier("start-ask-row-place")
            if let keyless {
                Text(StartAskWords.keyMissing(keyless))
                    .ccType(CC.type.footnote)
                    .foregroundStyle(CC.text.tertiary)
                    .accessibilityIdentifier("start-ask-row-key")
            }
            Text(verbatim: row.brief.displaySafe)
                .ccType(CC.type.reading)
                .foregroundStyle(CC.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: row.branch.displaySafe)
                .ccType(CC.type.monoSmall)
                .foregroundStyle(CC.text.tertiary)
        }
        .padding(.leading, CC.space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
