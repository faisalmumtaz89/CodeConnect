import Foundation

/// Signs a sandbox's agents out before the sandbox is deleted (minor 96). Claude revokes within 5 seconds and Codex
/// within 10; the whole sign-out is bounded a little over that and never blocks the delete or the return: what it
/// could not confirm is said in one line.
public enum SandboxSignOut {
    public enum Result: Equatable, Sendable {
        /// Both agents report signed out.
        case confirmed(String)
        /// One line for the person: what could not be confirmed.
        case unconfirmed(String)
    }

    /// One command in the sandbox: each agent's own logout in parallel, bounded, then each one's own status. It always
    /// exits 0, so a provider that reports a failed command's output as an error still hands the text back.
    static let script = """
    c=$(mktemp); x=$(mktemp)
    ( timeout 6 claude auth logout >"$c" 2>&1; echo "claude-logout-exit $?" >>"$c" ) &
    ( timeout 11 codex logout >"$x" 2>&1; echo "codex-logout-exit $?" >>"$x" ) &
    wait
    cat "$c" "$x"
    echo "claude-status: $(timeout 5 claude auth status 2>&1 | head -c 400 | tr '\\n' ' ')"
    echo "codex-status: $(timeout 5 codex login status 2>&1 | head -c 400 | tr '\\n' ' ')"
    rm -f "$c" "$x"
    exit 0
    """

    /// `box`, or the sandbox `id` woken, signed out; at most `limit` in all. Never throws.
    public static func run(client: any SandboxClient, id: String, box: ActiveSandbox?,
                           limit: Duration = .seconds(12)) async -> Result {
        let race = Race()
        return await withCheckedContinuation { (done: CheckedContinuation<Result, Never>) in
            race.arm(done)
            Task {
                do {
                    let active = if let box { box } else { try await client.wake(id) }
                    race.finish(read(try await client.command(script, in: active)))
                } catch {
                    race.finish(.unconfirmed("Signing out did not finish: \(error.localizedDescription)"))
                }
            }
            Task {
                try? await Task.sleep(for: limit)
                race.finish(.unconfirmed("Signing out took too long; the sandbox is deleted anyway."))
            }
        }
    }

    /// The result the command's text says.
    static func read(_ text: String) -> Result {
        if text.contains("didn't confirm") {
            return .unconfirmed("Claude Code signed out here, but Anthropic didn't confirm the login was revoked.")
        }
        if text.contains("logout-exit 124") {
            return .unconfirmed("An agent's sign-out timed out.")
        }
        if text.contains("\"loggedIn\": true") || text.contains("Logged in") {
            return .unconfirmed("An agent still reports it is signed in.")
        }
        // Both agents' own status must say so: no word, or a word of failure, is no confirmation.
        guard text.contains("\"loggedIn\": false"), text.contains("Not logged in") else {
            return .unconfirmed("Could not confirm that both agents are signed out.")
        }
        return .confirmed("Signed out.")
    }

    /// The first of the work and the clock to finish decides; the other is ignored.
    private final class Race: @unchecked Sendable {
        private let lock = NSLock()
        private var done: CheckedContinuation<Result, Never>?

        func arm(_ done: CheckedContinuation<Result, Never>) { lock.withLock { self.done = done } }

        func finish(_ result: Result) {
            lock.withLock { () -> CheckedContinuation<Result, Never>? in
                defer { done = nil }
                return done
            }?.resume(returning: result)
        }
    }
}
