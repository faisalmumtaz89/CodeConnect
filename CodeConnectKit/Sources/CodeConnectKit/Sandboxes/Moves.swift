import Foundation

/// What a move out, a move home and a child's start say, in the words both apps say them in (C8, C9, C11).
public enum SandboxMoveWords {
    /// The Move card of a session on a computer (C8): what moving it to `provider` does. `working` adds the row that the
    /// move waits for the agent's turn.
    public static func moveOutAsk(
        title: String, provider: String, home: String, agent: StartAgent, working: Bool, device: HostDevice = .current
    ) -> AskWords {
        AskWords(
            title: "Move “\(title)” to \(provider)?",
            items: (working ? [.init(mark: "clock", words: "\(agent.shortName) finishes its turn first")] : []) + [
                .init(mark: "arrow.right", words: "Sends the code, uncommitted changes included"),
                .init(mark: "terminal", words: "\(agent.shortName) carries on there without asking"),
                .init(mark: "person", words: "You approve \(agent.shortName)’s sign-in there once"),
                .init(mark: "cloud", words: "\(StartSandboxWords.size); keeps working with this \(device.name) closed"),
            ],
            note: "Files git ignores, like .env, stay on \(home); anything running in the background stops.",
            cancel: "Cancel", confirm: "Move")
    }

    /// The Move card of a session in a sandbox (C11): what bringing it `home` does, the mode it carries on in there
    /// (`mode`, as its menus name it; nil when the card can't name it, `homeMode`), what the sandbox used (`ran`, its time
    /// and vCPU-hours) and, when one is left in it, the stashes that go with it (`stashes`, nil when it could not be
    /// asked).
    public static func moveHomeAsk(
        title: String, home: String, agent: StartAgent, mode: String?, working: Bool, ran: String?, stashes: Int?
    ) -> AskWords {
        AskWords(
            title: "Move “\(title)” to \(home)?",
            items: (working ? [.init(mark: "clock", words: "\(agent.shortName) finishes its turn first")] : []) + [
                .init(mark: "arrow.right", words: "Brings back all the code and \(agent.shortName)’s conversation"),
                .init(mark: "terminal", words: "\(agent.shortName) carries on there in \(mode ?? "its mode from home")"),
                .init(mark: "trash", words: "Signs \(agent.shortName) out and deletes the sandbox"),
            ],
            note: [ran.map { "It ran \($0)." }, lost(stashes)].compactMap { $0 }.joined(separator: " "),
            cancel: "Cancel", confirm: "Move")
    }

    /// The mode a session in a sandbox carries on in at home, as `modes` name it (home's own, or the sandbox's: one
    /// agent's modes are named alike everywhere), read from home's own listing of it (`listed`), never the sandbox's:
    /// the mode home filed for it, or new sessions' mode for one home lists with none, as one begun in a sandbox. Nil
    /// with no listing, for a mode no list names, and for a mode that asks nothing listed for a session that has been
    /// home from a sandbox before (its epoch past 1), which may be the sandbox's own, brought home with its log.
    static func homeMode(_ listed: SessionSummary?, modes: [MenuMode]) -> String? {
        guard let listed, let plain = StartAsk.plainMode(listed.agent) else { return nil }
        guard let value = listed.permissionMode?.value else { return plain.label }
        let mode = modes.first { $0.value == value }
        if mode?.confirm == true, (listed.place?.epoch ?? 2) > 1 { return nil }
        return mode?.label ?? (value == plain.value ? plain.label : nil)
    }

    /// "Files git ignores that were made there, like results/, are deleted with it", with the stashes left in the sandbox
    /// named when there are any, or as "any stashes" when they could not be counted. Also the end of the End card.
    public static func lost(_ stashes: Int?) -> String {
        let stash = switch stashes {
        case nil: ", and any stashes made there"
        case 0?: ""
        case 1?: ", and 1 stash made there"
        case let count?: ", and \(count) stashes made there"
        }
        return "Files git ignores that were made there, like results/\(stash), are deleted with it."
    }

    /// "45m, 1.5 vCPU-hours in all": what a sandbox used before it goes.
    public static func ranInAll(vcpuMS: UInt64, cpus: Int) -> String {
        "\(SandboxSessionWords.ranTime(vcpuMS: vcpuMS, cpus: cpus)), \(SandboxSessionWords.vcpuHours(vcpuMS)) vCPU-hours in all"
    }

    // MARK: The rows

    public static func bringing(_ agent: StartAgent) -> String { "Bringing back the code and \(agent.shortName)’s conversation" }
    public static func broughtBack(_ agent: StartAgent) -> String { "Brought back the code and \(agent.shortName)’s conversation" }
    public static func signsOut(_ agent: StartAgent) -> String { "Signing \(agent.shortName) out and deleting the sandbox" }
    public static func signedOut(_ agent: StartAgent) -> String { "Signed \(agent.shortName) out and deleted the sandbox" }
    /// Home's copy changed while the session was away: its work came back on `branch` in a new worktree (C11).
    public static func cameBack(on branch: String) -> String { "The work came back on \(branch) in a new worktree" }

    /// The first row, over the steps: where it is going and when the person asked.
    @MainActor public static func header(_ flow: SandboxFlow) -> String {
        switch flow.kind {
        case .moveHome: "Moving to \(flow.home) · you asked at \(time(flow.asked))"
        case .end: "Ending on \(flow.provider.displayName) · you asked at \(time(flow.asked))"
        case .signInAgain: "Signing in to \(flow.agent.shortName) · \(flow.provider.displayName)"
        case .child: "Starting in \(flow.provider.displayName)"
        case .start, .moveOut: "Moving to \(flow.provider.displayName) · you asked at \(time(flow.asked))"
        }
    }

    /// The one line the rows fold into once the session is there.
    @MainActor public static func folded(_ flow: SandboxFlow) -> String {
        switch flow.kind {
        case .moveHome: "Moved to \(flow.home)"
        case .end, .signInAgain: ""
        case .child: "Started in \(flow.provider.displayName)"
        case .start, .moveOut: "Moved to \(flow.provider.displayName)"
        }
    }

    /// The notice of a flow that failed: the step's own words, and where the session stays.
    @MainActor public static func failed(_ flow: SandboxFlow, _ words: String) -> String {
        switch flow.kind {
        case .moveHome: "Couldn’t move to \(flow.home) · \(words) The session is still on \(flow.provider.displayName); nothing was lost."
        case .end:
            // Once home has the session the sandbox is gone; before, it is kept, unless the provider no longer has it.
            "Couldn’t end the session · \(words)"
                + (flow.step == .opening || words.hasSuffix(" no longer has this sandbox.")
                    ? "" : " The session is still on \(flow.provider.displayName); nothing was lost.")
        case .signInAgain: "Couldn’t sign in again · \(words)"
        case .child: "Couldn’t start in \(flow.provider.displayName) · \(words)"
        case .start, .moveOut: "Couldn’t move to \(flow.provider.displayName) · \(words) The session is still on \(flow.home); nothing was lost."
        }
    }

    /// The reply box's words while the session is between places.
    @MainActor public static func replyWait(_ flow: SandboxFlow) -> String? {
        flow.kind == .signInAgain ? nil
            : flow.kind == .end
            ? "Ending the session. You can reply once it’s done."
            : replyWait(movingTo: flow.kind == .moveHome ? flow.home : flow.provider.displayName)
    }

    /// "Moving to E2B. You can reply once it’s there."
    public static func replyWait(movingTo place: String) -> String { "Moving to \(place). You can reply once it’s there." }

    /// The header's place while a move out is under way: "lumen5090 → E2B".
    @MainActor public static func route(_ flow: SandboxFlow) -> String {
        let provider = flow.provider.displayName
        return flow.kind == .moveHome || flow.kind == .end ? route(from: provider, to: flow.home) : route(from: flow.home, to: provider)
    }

    /// "lumen5090 → E2B".
    public static func route(from: String, to: String) -> String { "\(from) → \(to)" }

    public static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// "1.6s", "41s", "2m 3s".
    public static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        let whole = Int(seconds.rounded())
        return whole < 60 ? "\(whole)s" : "\(whole / 60)m \(whole % 60)s"
    }

    public static let failedTitle = "Couldn’t move the session"
}
