import CodeConnectKit
import SwiftUI

/// A message between sessions in its box (Release 4, 54–60): outlined, never filled, since a filled box only ever
/// means your own words. Its header names the other session, and opens it when the app lists it; under it, where that
/// session is, as its own header writes it; then the text, whole.
struct MessageBox: View {
    /// "To “T”" or "From “T”", or its words for a session the app doesn't list.
    let header: String
    /// The session the header names, which a click opens; nil for one the app doesn't list.
    let opens: String?
    /// Where that session is; nil when the header already says it.
    let place: PlaceLine?
    let text: String
    let id: String
    @Environment(\.openSession) private var openSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            headerRow
            if let place { place }
            if !text.isEmpty {
                Text(verbatim: text.displaySafe)
                    .font(Theme.ui(13))
                    .foregroundStyle(Theme.text)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.trailing, CopyButton.slot)
                    .accessibilityIdentifier("\(id).text")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
        // Outside the text, so Copy is a control of its own.
        .overlay(alignment: .bottomTrailing) {
            if !text.isEmpty { CopyButton(text: text, id: "\(id).copy").padding(4) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private var headerRow: some View {
        let label = HStack(spacing: 6) {
            Text(verbatim: header).font(Theme.ui(12.5, .medium)).foregroundStyle(Theme.text).lineLimit(1)
            Spacer(minLength: 8)
            if opens != nil {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.text3).accessibilityHidden(true)
            }
        }
        if let opens {
            Button { openSession(opens) } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(header)
                .accessibilityIdentifier("\(id).opens")
        } else {
            label.accessibilityElement(children: .combine).accessibilityIdentifier("\(id).header")
        }
    }
}

extension PlaceLine {
    /// Where a listed session is, as its own header writes it.
    init(_ row: FleetRow, machines: Machines) {
        self.init(
            project: ProjectList.projectName(row), branch: row.summary.gitBranch?.displaySafe,
            computer: row.machineName ?? "Unknown computer", os: machines.model(for: row.machineID)?.machineOS)
    }
}
