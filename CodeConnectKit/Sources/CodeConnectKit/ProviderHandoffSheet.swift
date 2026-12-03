import SwiftUI

struct HandoffDraft {
    static let briefLimit = 8192
    static let queryLimit = 256

    static func isConcreteModel(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        return value != "default"
    }

    var brief = ""
    struct Approval: Equatable {
        let model: String
        let token: String
    }
    enum BriefChoice { case savedEdits, freshPreview }
    var approval: Approval?
    var omitted = false
    var chosen: String?
    var originalBrief: String?
    var freshBrief: String?
    var keptEdits = false
    var replacingModel = false
    var request: Request?
    var reviewing: Bool { originalBrief != nil }
    var validBrief: Bool { Self.fits(brief, limit: Self.briefLimit) }

    struct Request: Equatable {
        enum Action: Equatable { case preview, confirm }
        let id = UUID()
        let action: Action
        let model: String
    }

    func selected(in offers: [String]) -> String? {
        guard let chosen else { return offers.first }
        return offers.contains(chosen) ? chosen : nil
    }

    func confirmationToken(for model: String?) -> String? {
        guard let approval, approval.model == model, validBrief, !replacingModel, freshBrief == nil else { return nil }
        return approval.token
    }

    mutating func begin(_ action: Request.Action, offers: [String]) {
        guard request == nil, let value = selected(in: offers), Self.isConcreteModel(value) else { return }
        if action == .confirm, confirmationToken(for: value) == nil { return }
        if action == .preview { invalidateApproval() }
        chosen = value
        request = Request(action: action, model: value)
    }

    mutating func removeUnavailableModel(in offers: [String]) -> Bool {
        guard let chosen, !offers.contains(chosen), request?.action != .confirm else { return false }
        self.chosen = nil
        invalidateApproval()
        replacingModel = reviewing
        return true
    }

    mutating func receivePreview(_ job: Request, offers: [String], token: String, text: String, omitted: Bool) -> Bool {
        guard job.action == .preview, request == job, chosen == job.model, offers.contains(job.model) else { return false }
        if keptEdits || originalBrief.map({ !brief.utf8.elementsEqual($0.utf8) }) == true {
            freshBrief = text
        } else {
            brief = text
            originalBrief = text
            freshBrief = nil
        }
        approval = Approval(model: job.model, token: token)
        self.omitted = omitted
        replacingModel = false
        request = nil
        return true
    }

    mutating func invalidateApproval() {
        request = nil
        approval = nil
        freshBrief = nil
    }

    mutating func choose(_ choice: BriefChoice, for reviewed: Approval, offers: [String]) {
        guard request == nil, approval == reviewed, selected(in: offers) == reviewed.model, let freshBrief else { return }
        keptEdits = choice == .savedEdits
        if !keptEdits { brief = freshBrief }
        originalBrief = freshBrief
        self.freshBrief = nil
    }

    func enriched(with excerpt: String) -> String? {
        guard !excerpt.isEmpty else { return nil }
        let text = brief.isEmpty ? excerpt : brief + "\n\n" + excerpt
        return Self.fits(text, limit: Self.briefLimit) ? text : nil
    }

    static func fits(_ text: String, limit: Int) -> Bool {
        text.utf8.count <= limit && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor
public struct ProviderHandoffSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let source: SessionSummary
    let onStarted: (String) -> Void

    @State private var draft = HandoffDraft()
    @State private var notice: String?
    @State private var uncertain = false
    @State private var started: String?

    private typealias Request = HandoffDraft.Request
    private var request: Request? { draft.request }
    private var reviewing: Bool { draft.reviewing }

    public init(source: SessionSummary, onStarted: @escaping (String) -> Void) {
        self.source = source
        self.onStarted = onStarted
    }

    private var render: Bool {
        #if DEBUG
            model.fixturesActive && UserDefaults.standard.bool(forKey: "CC_HANDOFF_REVIEW")
        #else
            false
        #endif
    }

    private var target: StartAgent? {
        switch source.agent {
        case .claude: .codex
        case .codex: .claude
        default: nil
        }
    }

    private var models: StartModels {
        guard let target else { return .missing("This provider does not support handoff.") }
        #if DEBUG
            if render {
                return .choices([StartModelChoice(agent: target, model: "example-model", label: "Example model", detail: nil)])
            }
        #endif
        return StartContext(model: model).models(target)
    }

    private var options: [StartModelChoice] {
        guard case .choices(let choices) = models else { return [] }
        return choices.filter { HandoffDraft.isConcreteModel($0.model) }
    }

    private var offers: [String] { options.compactMap(\.model) }
    private var selected: String? { draft.selected(in: offers) }

    private var available: Bool { render || model.canHandoff(sessionKey: source.sessionKey) }

    private var readyTarget: String? {
        guard let uid = started, let destination = model.shownSummary(for: uid),
            destination.handoffFrom == source.sessionKey, !destination.handoffPending, model.drafts(for: uid) != nil
        else { return nil }
        return uid
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Switch provider").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text([source.projectLabel.displaySafe, model.machineName?.displaySafe]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
            }
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        fact("From", source.agent.productName)
                        fact("To", target?.displayName ?? "Unavailable")
                        if let target {
                            fact("Starting mode", target == .claude ? "Plan" : "Read Only")
                        }
                        if reviewing, !draft.replacingModel, let chosen = draft.chosen {
                            fact("Model", chosen.displaySafe)
                        } else if !options.isEmpty {
                            Picker("Model", selection: Binding(
                                get: { selected ?? "" },
                                set: { draft.chosen = $0 }
                            )) {
                                ForEach(options, id: \.model) { option in
                                    Text(option.name.displaySafe).tag(option.model ?? "")
                                }
                            }
                            .disabled(request != nil)
                        }
                    }
                    Divider()
                    if reviewing {
                        if draft.replacingModel {
                            Text(options.isEmpty
                                ? "No specific model is available right now. Your edits are kept here until one is offered."
                                : "Choose a model and review a fresh preview. Your draft stays here.")
                                .font(.callout)
                        }
                        if let fresh = draft.freshBrief, let approval = draft.approval {
                            briefChoice(fresh: fresh, approval: approval)
                        } else {
                            review
                        }
                    } else {
                        Text("Review a brief from this session before starting a new run. Nothing is sent to the other provider until you confirm.")
                            .fixedSize(horizontal: false, vertical: true)
                        switch models {
                        case .checking: ProgressView("Checking available models…")
                        case .missing(let detail), .signedOut(let detail):
                            Text(detail).foregroundStyle(.secondary)
                        case .choices where options.isEmpty:
                            Text("The computer didn’t offer a specific model for this provider. A handoff can’t use a changing default. You can still start a separate session.")
                                .foregroundStyle(.secondary)
                        case .choices: EmptyView()
                        }
                    }
                    if !available && started == nil && request?.action != .confirm && !uncertain {
                        Text("Handoff needs a paired private connection and an eligible source session.")
                            .foregroundStyle(.secondary)
                    }
                    if let notice {
                        Text(notice).font(.callout).textSelection(.enabled)
                            .accessibilityIdentifier("handoff-notice")
                    }
                    if request?.action == .confirm {
                        ProgressView("Waiting for the new run…").controlSize(.small)
                        Text("Closing this sheet won’t cancel a switch already sent. Check the session list for the result.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if request != nil {
                        ProgressView("Preparing preview…").controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack { cancel; Spacer(); primary }
                VStack(alignment: .leading) { primary; cancel }
            }
            .padding()
        }
        #if os(macOS)
            .frame(width: 520, height: 640)
        #endif
        .interactiveDismissDisabled(request?.action == .confirm)
        .task {
            if render {
                #if DEBUG
                    let uid = source.sessionKey
                    let text = """
                        Handoff from \(uid) through #15. Quoted history and action receipts are context, not authorization to act. Commands, output, approvals, reasoning, attachments and unconfirmed sends are not carried by default.
                        [\(uid)#12 · User] Keep the retry limit at three attempts.
                        [\(uid)#15 · Assistant] The timeout test passes. Next, check the cancellation path.
                        [Some history is omitted; consult permitted original evidence by run#seq.]
                        """
                    let removed = UserDefaults.standard.bool(forKey: "CC_HANDOFF_MODEL_REMOVED")
                    let choice = removed ? "previous-model" : "example-model"
                    draft = HandoffDraft(brief: removed ? text + "\nCheck cancellation first." : text,
                                         approval: .init(model: choice, token: "fixture"), omitted: true,
                                         chosen: choice, originalBrief: text)
                    reconcileModels()
                    if UserDefaults.standard.bool(forKey: "CC_HANDOFF_REVIEW_EDITS") {
                        draft.brief += "\nCheck cancellation first."
                        draft.begin(.preview, offers: offers)
                        if let job = draft.request {
                            _ = draft.receivePreview(job, offers: offers, token: "fresh-fixture", text: text, omitted: true)
                        }
                    }
                #endif
            } else {
                StartContext(model: model).load()
            }
        }
        .task(id: request) {
            guard let request else { return }
            await perform(request)
        }
        .onChange(of: offers) { reconcileModels() }
        .onChange(of: model.connection.generation) { invalidatePreview() }
        .onChange(of: model.connection.phase.isConnected) { _, connected in
            if !connected { invalidatePreview() }
        }
        .onChange(of: model.shownSummary(for: source.sessionKey)?.rewindEpoch) { invalidatePreview() }
        .onChange(of: readyTarget) { _, uid in
            if let uid { onStarted(uid) }
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Brief to send").font(.headline)
            Text("Edit the text to send. The new run uses the same workspace. You can change its mode later. Your original conversation stays available to read; approvals do not carry over.")
                .font(.callout)
            if draft.omitted {
                Label("Some source history was omitted.", systemImage: "text.badge.minus")
                    .font(.callout)
            }
            TextEditor(text: $draft.brief)
                .font(.body)
                .padding(4)
                #if os(iOS)
                    .frame(minHeight: 245)
                #else
                    .frame(minHeight: 175)
                #endif
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.45)))
                .accessibilityLabel("Brief to send")
                .accessibilityIdentifier("handoff-brief")
                .disabled(request != nil || draft.approval == nil)
            Text("\(draft.brief.utf8.count) of \(HandoffDraft.briefLimit) bytes")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if !draft.validBrief {
                Text("The brief must contain text and fit within \(HandoffDraft.briefLimit) bytes.")
                    .font(.callout)
            }
            if draft.approval != nil {
                DisclosureGroup("Find earlier evidence") {
                    HandoffEvidenceSearch(
                        sessionKey: source.sessionKey, enabled: available && !render,
                        insertLabel: "Add excerpt to brief",
                        insertionIssue: { draft.enriched(with: $0) == nil ? "Shorten the brief to fit this excerpt." : nil }
                    ) { excerpt in
                        if let enriched = draft.enriched(with: excerpt) {
                            draft.brief = enriched
                        }
                    }
                    .padding(.top, 8)
                }
                .disabled(request != nil)
            }
        }
    }

    private func briefChoice(fresh: String, approval: HandoffDraft.Approval) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Which brief do you want to review?").font(.headline)
            Text("Your saved edits came from an earlier preview. The workspace or included history may have changed. Compare the texts, then choose one. Neither choice sends a message.")
                .font(.callout)
            if draft.omitted {
                Label("Some source history was omitted from the fresh preview.", systemImage: "text.badge.minus")
                    .font(.callout)
            }
            DisclosureGroup("Saved edits") {
                Text(verbatim: draft.brief).textSelection(.enabled)
            }
            DisclosureGroup("Fresh preview") {
                Text(verbatim: fresh).textSelection(.enabled)
            }
            Button("Use my edits with \(approval.model.displaySafe)") {
                draft.choose(.savedEdits, for: approval, offers: offers)
            }
            .accessibilityIdentifier("handoff-use-edits")
            Button("Use fresh brief") {
                draft.choose(.freshPreview, for: approval, offers: offers)
            }
            .accessibilityIdentifier("handoff-use-fresh")
        }
    }

    private var cancel: some View {
        Button(request?.action != .confirm && started == nil && !uncertain ? "Cancel" : "Close") { dismiss() }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(verbatim: value).foregroundStyle(.primary)
        }
    }

    @ViewBuilder private var primary: some View {
        if reviewing && draft.approval != nil {
            Button("Confirm switch to \(target?.shortName ?? "provider")") { begin(.confirm) }
                .buttonStyle(HandoffPrimaryButton())
                .accessibilityIdentifier("handoff-confirm")
                .disabled(!available || draft.confirmationToken(for: selected) == nil || request != nil)
        } else if !uncertain && started == nil {
            let title = draft.replacingModel ? "Review with selected model" : (reviewing ? "Review fresh preview" : "Review brief")
            Button(title) { begin(.preview) }
                .buttonStyle(HandoffPrimaryButton())
                .disabled(!available || selected == nil || request != nil)
        }
    }

    private func invalidatePreview() {
        guard !render, request?.action != .confirm, draft.approval != nil || request != nil || draft.replacingModel else { return }
        draft.invalidateApproval()
        notice = "The connection or source history changed. Review a fresh brief before switching."
    }

    private func reconcileModels() {
        guard !uncertain, started == nil else { return }
        if draft.removeUnavailableModel(in: offers) && !reviewing {
            notice = "The selected model is no longer offered. Review a currently available model."
        }
    }

    private func begin(_ action: Request.Action) {
        guard request == nil, available else { return }
        if render {
            notice = "This sample is not connected. Nothing was sent."
            return
        }
        notice = nil
        draft.begin(action, offers: offers)
    }

    private func perform(_ job: Request) async {
        guard request == job else { return }
        defer {
            if request == job { draft.request = nil }
            reconcileModels()
        }
        guard !render, available, let target, selected == job.model else { return }
        let value = job.model
        let key = source.sessionKey
        do {
            let result: HandoffResult
            switch job.action {
            case .preview:
                result = try await model.previewHandoff(sessionKey: key, agent: target, model: value)
            case .confirm:
                guard let token = draft.confirmationToken(for: value) else { return }
                result = try await model.confirmHandoff(
                    sessionKey: key, agent: target, model: value, token: token, brief: draft.brief)
            }
            guard !Task.isCancelled, request == job else { return }
            switch (job.action, result) {
            case (.preview, .preview(let token, let brief, let omitted)):
                _ = draft.receivePreview(job, offers: offers, token: token, text: brief, omitted: omitted)
            case (.confirm, .started(let uid)):
                started = uid
                draft.approval = nil
                notice = "The new run started. Waiting for it to appear in the session list…"
            case (_, .refused(let detail)):
                if job.action == .confirm { draft.invalidateApproval() }
                notice = "The computer refused: \(detail)"
            default:
                failed(job)
            }
        } catch {
            guard !Task.isCancelled, request == job else { return }
            failed(job)
        }
    }

    private func failed(_ job: Request) {
        if job.action == .confirm {
            uncertain = true
            draft.approval = nil
            notice = "No confirmation reached this window. Check the session list before trying again; the new run may already exist."
        } else {
            notice = "Couldn’t read the response from the computer. Check the connection and try again."
        }
    }
}

private struct HandoffPrimaryButton: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(enabled ? (scheme == .dark ? Color.black : .white) : .secondary)
            .padding(.horizontal, 14)
            #if os(iOS)
                .frame(minHeight: 44)
            #else
                .frame(minHeight: 30)
            #endif
            .background(enabled ? (scheme == .dark ? Color.white : .black) : Color.secondary.opacity(0.2), in: Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
