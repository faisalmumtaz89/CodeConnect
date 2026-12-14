import Foundation

@testable import CodeConnect
@testable import CodeConnectKit

/// A Restart on 0.19.45 to 0.19.68 hands the next copy the open session and each run's unsent reply. This copy's launch
/// keeps those replies for their runs, never over a reply this device already keeps, and removes the handoff.
@main
struct HandoffReplies {
    /// The handoff as 0.19.68 writes it.
    struct OlderHandoff: Codable {
        var opened: String?
        var replies: [String: String]
    }

    @MainActor static func main() {
        let suite = "test.codeconnect.handoff-replies"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let failure = check(defaults)
        defaults.removePersistentDomain(forName: suite)
        if let failure {
            FileHandle.standardError.write(Data("FAIL: \(failure)\n".utf8))
            exit(1)
        }
        print("PASS: the replies an older copy handed over are kept for their runs")
    }

    @MainActor static func check(_ defaults: UserDefaults) -> String? {
        let kept = KeptReplies(defaults: defaults)
        kept.keep("typed on this copy", for: "run-kept")
        let older = OlderHandoff(
            opened: "run-open", replies: ["run-open": "please also update the README", "run-kept": "typed before"])
        defaults.set(try! JSONEncoder().encode(older), forKey: "updates.handoff")

        let handoff = UpdateHandoff.take(defaults: defaults)
        if handoff?.opened != "run-open" { return "the open session was not handed over" }
        if defaults.object(forKey: "updates.handoff") != nil { return "the handoff was not removed" }
        let reply = RunDrafts(keptAs: "run-open", in: kept).reply
        if reply != "please also update the README" {
            return "the reply typed before the update is gone: the run's box reads \(String(reflecting: reply))"
        }
        let own = RunDrafts(keptAs: "run-kept", in: kept).reply
        if own != "typed on this copy" { return "a reply this device kept was replaced: \(String(reflecting: own))" }
        return nil
    }
}
