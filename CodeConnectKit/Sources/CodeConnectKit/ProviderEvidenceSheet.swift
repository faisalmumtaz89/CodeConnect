import SwiftUI

@MainActor
public struct ProviderEvidenceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let source: SessionSummary
    let onInsert: (String) -> Void

    public init(source: SessionSummary, onInsert: @escaping (String) -> Void) {
        self.source = source
        self.onInsert = onInsert
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Find earlier context").font(.title2.bold()).padding().accessibilityAddTraits(.isHeader)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Find an excerpt from this session or its earlier runs. Adding one to your reply does not send it.")
                        .foregroundStyle(.secondary)
                    HandoffEvidenceSearch(
                        sessionKey: source.sessionKey, enabled: model.canLookupHandoff(sessionKey: source.sessionKey),
                        insertLabel: "Add excerpt to reply", insertionIssue: { _ in nil }
                    ) { text in
                        guard model.shownSummary(for: source.sessionKey)?.handoffTo == nil else { return }
                        onInsert(text)
                        dismiss()
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Button("Close") { dismiss() }.padding()
        }
        #if os(macOS)
            .frame(width: 500, height: 480)
        #endif
    }
}

@MainActor
struct HandoffEvidenceSearch: View {
    @Environment(AppModel.self) private var model
    let sessionKey: String
    let enabled: Bool
    let insertLabel: String
    let insertionIssue: (String) -> String?
    let onInsert: (String) -> Void
    @State private var query = ""
    @State private var request: UUID?
    @State private var excerpt: String?
    @State private var omitted = false
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Phrase, #sequence or run#sequence", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("handoff-query")
                .onChange(of: query) { reset() }
            if query.utf8.count > HandoffDraft.queryLimit {
                Text("Use at most \(HandoffDraft.queryLimit) bytes for a search.").font(.caption)
            }
            HStack {
                Button("Search history") {
                    reset()
                    request = UUID()
                }
                .disabled(!enabled || !HandoffDraft.fits(query, limit: HandoffDraft.queryLimit) || request != nil)
                if request != nil { ProgressView().controlSize(.small) }
            }
            if !enabled { Text("Search needs a paired private connection.").font(.caption) }
            if let notice { Text(notice).font(.callout).textSelection(.enabled) }
            if let excerpt {
                Text(verbatim: excerpt.isEmpty ? "No matching excerpt." : excerpt)
                    .font(.callout).textSelection(.enabled)
                if omitted { Text("Some evidence was omitted.").font(.caption) }
                if !excerpt.isEmpty {
                    let issue = insertionIssue(excerpt)
                    Button(insertLabel) {
                        guard enabled, issue == nil else { return }
                        onInsert(excerpt)
                        reset()
                    }
                    .disabled(!enabled || issue != nil)
                    if let issue { Text(issue).font(.caption) }
                }
            }
        }
        .onChange(of: enabled) { reset() }
        .onChange(of: model.connection.generation) { reset() }
        .onChange(of: model.shownSummary(for: sessionKey)?.rewindEpoch) { reset() }
        .task(id: request) {
            guard let id = request else { return }
            defer { if request == id { request = nil } }
            do {
                let result = try await model.lookupHandoff(sessionKey: sessionKey, query: query)
                guard !Task.isCancelled, request == id, enabled else { return }
                switch result {
                case .evidence(let text, let truncated):
                    excerpt = text
                    omitted = truncated
                case .refused(let detail): notice = "The computer refused: \(detail)"
                default: notice = "The computer did not return an excerpt."
                }
            } catch {
                guard !Task.isCancelled, request == id else { return }
                notice = "Couldn’t read the response from the computer. Check the connection and try again."
            }
        }
    }

    private func reset() {
        request = nil
        excerpt = nil
        omitted = false
        notice = nil
    }
}
