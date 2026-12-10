/// The words of the confirmation a run's mode asks for before it works without asking (decisions 214/215).
///
/// Claude's "Bypass permissions", Codex's "Full Access" and an ACP agent's own such mode each let the agent run
/// commands or edit files without asking first; Antigravity's "Auto" lets it do so for what its own review clears.
/// Each holds for this run until the mode is changed back. The confirmation is shown from a live run's mode list for the entry the daemon marks `confirm`, and
/// nothing is sent until the confirm button — Escape and cancel send nothing.
///
/// Read by both apps so the words are identical. Only what is true is stated (97): no claim about safety, and the mode
/// only turns off the agent's prompts, for this run until the mode is changed back.
public enum ModeConfirmation {
    /// The ask for the agent whose mode is being confirmed.
    public static func words(for agent: AgentKind) -> AskWords {
        let withoutAsking = AskWords.Item(mark: "apple.terminal", words: "Runs commands and edits files without asking")
        // The mode is the run's own: the note says so, and until when (decision 221).
        let inThisRun = "In this session, until you change the mode back."
        switch agent {
        case .codex:
            // The folder and network lines are true: the confirmed mode is Codex's own full-access preset — sandbox
            // `danger-full-access` and approval `never` — set through X6.
            return AskWords(
                title: "Give Codex full access?",
                items: [
                    withoutAsking,
                    .init(mark: "folder", words: "Works outside this project’s folder"),
                    .init(mark: "globe", words: "Uses the network"),
                ],
                note: inThisRun, cancel: "Keep Asking", confirm: "Give Full Access")
        case .antigravity:
            // Its one mode that needs this ask is Auto, which approves edits and safe commands on its own and
            // still asks about what its review leaves open (measured on agy 1.5.27).
            return AskWords(
                title: "Let Antigravity decide what to ask?",
                items: [
                    .init(mark: "apple.terminal", words: "Carries out safe commands and edits files without asking"),
                    .init(mark: "exclamationmark.triangle", words: "Still asks before risky or irreversible actions"),
                ],
                note: inThisRun, cancel: "Keep Asking", confirm: "Switch Mode")
        case .opencode, .omp, .grok:
            // Their no-asking mode is how the agent is launched, so it holds for the whole session: it is chosen at a
            // start, and no mode switch undoes it.
            return AskWords(
                title: "Let \(agent.displayName) work without asking?",
                items: [.init(mark: "apple.terminal", words: "May run commands or edit files without asking")],
                note: "For this whole session. To be asked again, start another.", cancel: "Keep Asking",
                confirm: "Switch Mode")
        case .claude, .acp, .unsupported:
            // Promise nothing about a sandbox: the mode only turns off the agent's permission prompts. "May … or":
            // some such modes stop asking only about edits (Qwen Code's Auto Edit, Hermes' session). The button
            // names the switch, never one agent's mode.
            return AskWords(
                title: "Let \(agent.displayName) work without asking?",
                items: [.init(mark: "apple.terminal", words: "May run commands or edit files without asking")],
                note: inThisRun, cancel: "Keep Asking", confirm: "Switch Mode")
        }
    }
}
