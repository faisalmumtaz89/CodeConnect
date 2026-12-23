import CodeConnectKit
import SwiftUI

/// **This session: its model, effort and permission** (B8, minor 39), opened by the reply box's model chip.
///
/// One full-dark sheet, as the Decision sheet: the title with the current choice under it, then the start flow's
/// "Agent and model" sheet (`AgentModelSheet`) over every agent on this computer, this session's agent first, with
/// the Effort row of the model in use and the Permission row (the agent's own names, a mode that lets the agent work
/// without asking in red, confirmed first) at its foot. Choosing another agent's model starts a new session: the
/// Start sheet opens on this computer and folder with that agent and model, ready to send (`onStartNew`); where the
/// conversation has something to carry and the computer can continue it, it opens the summary for the person to read
/// and confirm instead (`ProviderHandoffPage`), and the new session opens when it has taken it. One outcome
/// line — reached from `/model` and `/effort` too, because a run
/// CodeConnect started offers all three as structured menus the daemon validates, not as typed
/// commands. `SessionDetailView` sends every run's `/model` and `/effort` here.
///
/// Everything drawn comes from `AppModel.runSettings(for:)` — the one place both apps read — so the
/// selection, the labels and the in-flight state are the Kit's, never re-derived here. The view
/// switches on its three cases with **no `else`**: a run that is not offering menus (detached, ended,
/// an older daemon) shows its model read-only and no chooser, rather than a static list it cannot act
/// on.
struct HostedSettingsSheet: View {
    let sessionKey: String
    /// The `/model` or `/effort` draft that opened this sheet is consumed when a change is applied.
    var onLanded: () -> Void = {}
    /// Start a new session with another agent's model, from the Start sheet seeded with it.
    var onStartNew: (StartSeed) -> Void = { _ in }
    /// Open another session by its key: the one a conversation went on in.
    var onOpenSession: (String) -> Void = { _ in }

    @Environment(AppModel.self) private var model
    @Environment(Machines.self) private var machines
    @Environment(\.dismiss) private var dismiss

    /// A mode the menu marks `confirm`, tapped and awaiting the person's confirmation before it is sent.
    @State private var confirmingMode: MenuMode?
    /// Another agent's model, picked in a conversation that goes on with it: the summary being read, or what became of it.
    @State private var handoff: ProviderHandoffFlow?

    private var settings: RunSettings { model.runSettings(for: sessionKey) }

    /// The run's agent — the confirmation words are the agent's. Claude for a hosted run, which is all
    /// this sheet is reached for.
    private var agent: AgentKind { model.shownSummary(for: sessionKey)?.agent ?? .claude }

    /// The current choice, under the title: the model, its effort, the mode.
    private var current: String? {
        guard case .hostedLive(let live) = settings else { return nil }
        return [live.modelDisplay.isEmpty ? nil : live.modelDisplay, live.selectedEffort?.label, live.selectedMode?.label]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        let waiting = handoff?.canCancel == true
        CCSheetChrome(
            handoff.map { HandoffWords.title($0.choice.agent.displayName) } ?? "Agent and model",
            subtitle: handoff == nil ? current : nil, onClose: waiting ? nil : { dismiss() }
        ) {
            VStack(spacing: 0) {
                switch settings {
                case .hostedLive(let live):
                    if let handoff {
                        ProviderHandoffPage(
                            flow: handoff, sentence: handoffSentence(for: handoff.choice), back: { self.handoff = nil },
                            openNew: { uid in
                                dismiss()
                                onOpenSession(uid)
                            })
                    } else {
                        picker(live)
                        outcomeBar(live)
                    }
                case .hostedReadOnly(let modelFact):
                    scrolled { readOnly(modelFact) }
                case .deferToOtherPath:
                    // An agent these menus do not speak for: it says so.
                    // Handled, not defaulted, so the picker is never drawn for such a run.
                    scrolled { unavailable }
                }
            }
            .ccConfirmation($confirmingMode) { mode in
                let from: MenuMode? = { if case .hostedLive(let live) = settings { live.selectedMode ?? live.modes.first } else { nil } }()
                let words = ModeConfirmation.words(for: agent, mode: mode.value, from: from)
                return CCConfirmation(
                    title: words.title, message: words.message,
                    answers: [
                        .init(title: words.cancel, kind: .cancel, id: "settings.mode.cancel"),
                        .init(title: words.confirm, kind: .destructive, id: "settings.mode.confirm") {
                            run { await model.setMode(for: sessionKey, modeValue: mode.value, confirmed: true) }
                        },
                    ])
            }
        }
        .interactiveDismissDisabled(waiting)
    }

    // MARK: Model

    /// This session's computer, as a start sees it: its home, where a session that runs in a sandbox starts a new one.
    private var startHere: StartContext {
        StartContext(model: machines.models.first { $0.shownSummary(for: sessionKey) != nil } ?? model)
    }

    /// The sheet over every agent on this computer, this session's first: a model of this session's agent is set
    /// here, another agent's opens the Start sheet with it, on this session's folder.
    @ViewBuilder
    private func picker(_ live: HostedSettings) -> some View {
        if let home = StartAgent(rawValue: agent.rawValue) {
            let continues = model.continuesConversation(sessionKey)
            // A conversation continues only with a model another agent names, so its Default is not offered then.
            let choices = live.models.map { StartModelChoice(running: home, model: $0) }
                + startHere.modelChoices.filter { $0.agent != home && !(continues && $0.isDefault) }
            AgentModelSheet(
                choices: choices,
                chosen: choices.first { $0.agent == home && $0.model == live.selectedModel?.value },
                effort: EffortSetting(
                    levels: live.efforts, marked: live.markedEffort, defaultLabel: live.defaultEffortLabel,
                    chooseDefault: live.canChooseDefault(agent: home, computerResets: startHere.resetsRunEffort)
                        ? { setEffort(EffortScale.defaultLevel) } : nil,
                    choose: { setEffort($0.value) }),
                note: { $0 == home ? "This session" : continues ? HandoffWords.note : "Starts a new session" },
                emptyWords: startHere.noAgent,
                choose: { choice in choose(choice, home: home) },
                permission: live.modes.isEmpty ? nil : PermissionSetting(
                    modes: live.modes, selected: live.selectedMode?.value, choose: { chooseMode($0) },
                    planMark: live.planMark)
            )
            .disabled(live.inFlight)
        }
    }

    /// A mode the daemon marks `confirm` asks first; nothing is sent until the alert's confirm button, which sends it
    /// with `confirmed`.
    private func chooseMode(_ mode: MenuMode) {
        if mode.confirm {
            confirmingMode = mode
        } else {
            run { await model.setMode(for: sessionKey, modeValue: mode.value) }
        }
    }

    private func setEffort(_ value: String) {
        run { await model.setEffort(for: sessionKey, effortValue: value) }
    }

    private func choose(_ choice: StartModelChoice, home: StartAgent) {
        if choice.agent == home, let value = choice.model {
            run { await model.setModel(for: sessionKey, modelValue: value) }
        } else if model.continuesConversation(sessionKey), let flow = model.continueConversation(sessionKey, with: choice) {
            handoff = flow
            Task { await flow.begin() }
        } else if let folder {
            dismiss()
            let start = project.flatMap { machines.model(for: $0.machineID) }.map { StartContext(model: $0) } ?? startHere
            onStartNew(StartSeed(
                context: start, project: start.project(at: folder), place: .folder,
                agent: choice.agent, model: choice.model, effort: nil, trustPath: nil))
        }
    }

    /// What the confirmation says it will do: the agent and model it starts, and the mode the computer starts it in, in
    /// the words a start's own menu has for it.
    private func handoffSentence(for choice: StartModelChoice) -> (ProviderHandoffFlow.Preview) -> String {
        { shown in
            let mode = shown.mode.flatMap { value in startHere.modes(choice.agent).first { $0.value == value }?.label }
            return HandoffWords.sentence(agent: choice.agent.displayName, model: choice.name, mode: mode)
        }
    }

    private var project: ProjectFolder? { machines.fleet.first { $0.id == sessionKey }?.projectFolder }

    /// The folder a new session starts in too: this session's project's, else the one it runs in.
    private var folder: String? { project?.path ?? model.shownSummary(for: sessionKey)?.cwd }

    private func scrolled<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: CC.space.md) { content() }
                .padding(CC.space.md)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func card<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> some View {
        CCCard(padding: 0) { VStack(spacing: 0) { content() } }
    }

    private func run(_ apply: @escaping () async -> SettingResult?) {
        Task {
            // The /model or /effort draft that opened the sheet is consumed only when a change is
            // actually applied; a refusal, an indeterminate answer or a lost link leaves it to retry.
            if case .applied? = await apply() { onLanded() }
        }
    }

    // MARK: Read-only

    @ViewBuilder
    private func readOnly(_ modelFact: RunModelName?) -> some View {
        CCSectionHeader("Model")
        card {
            if let modelFact, !modelFact.text.isEmpty {
                // The model by its menu's name, or as the run reported it: an id, in code type.
                CCRow(modelFact.text, titleIsMono: modelFact.reported, showsChevron: false, separator: false) {
                    CCIcon("check-circle-fill", size: 18, relativeTo: .body)
                        .foregroundStyle(CC.text.primary)
                } trailing: { EmptyView() } meta: { EmptyView() }
            } else {
                CCRow(
                    "Not reported", meta: "This session has not reported a model.",
                    showsChevron: false, separator: false
                ) {
                    CCIcon("circle-dashed", size: 16, weight: .regular, relativeTo: .body)
                        .foregroundStyle(CC.text.tertiary)
                } trailing: { EmptyView() }
            }
        }
        Text("This session isn’t offering model controls right now. Its model is shown as last reported.")
            .ccType(CC.type.footnote)
            .foregroundStyle(CC.text.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var unavailable: some View {
        CCCard {
            Text("This session’s settings aren’t available here.")
                .ccType(CC.type.footnote)
                .foregroundStyle(CC.text.secondary)
        }
    }

    // MARK: Outcome

    /// **Pinned, not scrolled** — the one line the reader has to see, below the sections. While a
    /// call is in flight it says so once (the menus above are disabled); then the Kit's own wording for
    /// what the daemon answered, for as long as the Kit keeps it (`HostedSettings.lastOutcome`).
    @ViewBuilder
    private func outcomeBar(_ live: HostedSettings) -> some View {
        if live.inFlight {
            CCActionBar { statusLine("Applying", tone: .neutral) }
        } else if let outcome = live.lastOutcome {
            CCActionBar { statusLine(outcome.text, tone: Self.ccTone(outcome.tone)) }
        }
    }

    private func statusLine(_ text: String, tone: CCTone) -> some View {
        CCProse(
            text, style: CC.type.footnote,
            color: tone == .neutral ? CC.text.secondary : tone.color
        )
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func ccTone(_ tone: SettingOutcome.Tone) -> CCTone {
        switch tone {
        case .success: return .success
        case .neutral: return .neutral
        case .warning: return .warning
        }
    }
}
