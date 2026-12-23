import Foundation

/// **What to call a run, everywhere it is named.**
///
/// One rule, in one place. Two rules produce two names for one run — a screen
/// that derives its own from `cwd` trims differently from the next screen, and a
/// notification cannot derive anything at all, because the phone may not be
/// running when it is composed. A reader who sees three names has to work out
/// that they are one agent.
///
/// The project is the daemon's, not this app's. `SessionSummary.projectLabel` is
/// resolved on the Mac and is the only authority; deriving a second one here is
/// how the names come apart.
public struct RunLabel: Sendable, Hashable {
    /// The project the run is working in, or the honest admission that nobody
    /// has said. Never a working directory, a tmux counter, or a uid.
    public let project: String
    /// Shown only when it actually tells two runs apart — see `labels(for:)`.
    public let qualifier: String?

    /// The whole label on one line, for the places that have exactly one.
    public var inline: String {
        guard let qualifier else { return project }
        return "\(project) · \(qualifier)"
    }

    /// What a screen reader hears: the same words, without the separator, which
    /// is punctuation for the eye and a stumble for the ear.
    public var spoken: String {
        guard let qualifier else { return project }
        return "\(project), \(qualifier)"
    }
}

extension RunLabel {
    /// When the daemon has not named a project.
    ///
    /// **Said plainly rather than papered over.** The fallbacks all reach for
    /// something that is not a project — the tmux counter is reused by the next
    /// run, the uid is an identifier — and a name that misleads is worse than
    /// one that admits it does not know.
    static let unknown = RunLabel(project: "Unknown project", qualifier: nil)

    /// Labels for a whole fleet, or for the runs one card holds, keyed by
    /// `sessionKey`.
    ///
    /// **The qualifier is earned, not assumed.** Two runs in one project are
    /// ordinary — a second agent on the same checkout — and a bare repetition
    /// is confusing, so a start time is offered to tell them apart. It is
    /// withheld unless it is *true and useful*:
    ///
    ///   * **True**: only a hosted run has a start CodeConnect witnessed. An
    ///     adopted run's `created_at` is when the daemon first saw a hook from
    ///     a conversation that may have been running for an hour, and calling
    ///     that "started" would be a fact invented to fill a gap.
    ///   * **Useful**: two runs started in the same minute render the same
    ///     qualifier, and a discriminator that does not discriminate is worse
    ///     than none, because it looks like it does.
    ///
    /// When it cannot be both, the runs share a label. That is honest: they are
    /// two agents in one project, and nothing this app knows separates them.
    public static func labels(for summaries: [SessionSummary]) -> [String: RunLabel] {
        var labels: [String: RunLabel] = [:]
        // **Grouped by what is rendered, not by what arrived.** A directory may
        // legitimately be called `Unknown project`, and grouping on the raw
        // field would put that run and an unnamed one in separate groups that
        // then draw the same words with nothing to tell them apart.
        //
        // **Unnamed runs collide too.** A daemon below minor 11 names no
        // project for any run, so every row reads `Unknown project` and the
        // list stops being a list. A start time is not a name, so offering one
        // here invents nothing that could be mistaken for one.
        //
        // **Grouped by what is drawn, so `displaySafe` first.** Two labels that
        // differ only by a character the screen draws as U+FFFD draw alike,
        // and in one group they are told apart by when they started.
        let grouped = Dictionary(grouping: summaries) { summary in
            summary.projectLabel.isEmpty ? unknown.project : summary.projectLabel.displaySafe
        }
        for (project, group) in grouped {
            let plain = RunLabel(project: project, qualifier: nil)
            guard group.count > 1, let starts = distinctStarts(in: group) else {
                for summary in group { labels[summary.sessionKey] = plain }
                continue
            }
            for summary in group {
                labels[summary.sessionKey] = RunLabel(
                    project: project, qualifier: "started \(starts[summary.sessionKey] ?? "")")
            }
        }
        return labels
    }

    /// The rendered start time of every run in the group, or nil if they cannot
    /// all be told apart by one.
    private static func distinctStarts(in group: [SessionSummary]) -> [String: String]? {
        var rendered: [String: String] = [:]
        for summary in group {
            guard let started = ISO8601.parse(summary.createdAt) else { return nil }
            rendered[summary.sessionKey] = started.formatted(.dateTime.hour().minute())
        }
        guard Set(rendered.values).count == group.count else { return nil }
        return rendered
    }
}

extension SessionSummary {
    /// The folder the run works in, in the daemon's bytes, for copying. An agent on a computer whose files are in a
    /// sandbox has an empty folder of its own, `remote/<session>/<project>`: the sandbox's folder of that name
    /// (`SandboxFlow`) is the one it works in.
    public var workingFolder: String {
        guard !sessionUID.isEmpty, let own = cwd.range(of: "/remote/\(sessionUID)/") else { return cwd }
        return "/work/" + cwd[own.upperBound...]
    }

    /// `workingFolder` as the screen draws it.
    public var shownCwd: String { workingFolder.displaySafe }

    /// The command that picks an ended run's conversation up at the computer, or nil where there is none
    /// (`resumeSessionID`, and a folder to run it from; an archived run has no folder left). Quoted, because a person copies and runs it: the folder
    /// and the id are whatever the run and a hook reported, and a space would cd or resume the wrong thing while
    /// anything shell-special would run as syntax. `cd` first because Claude Code keeps a session's record under
    /// its project folder, so `--resume` is run from there.
    public var resumeCommand: String? {
        guard !archived, let id = resumeSessionID, !cwd.isEmpty else { return nil }
        return "cd \(Shell.quoted(cwd.displaySafe)) && claude --resume \(Shell.quoted(id))"
    }
}
