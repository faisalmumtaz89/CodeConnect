import XCTest

@testable import CodeConnectKit

/// What is typed in a run's reply box and not sent is kept on this device, per run, as text: a restart finds it, a send
/// clears it, and a run that is gone takes it.
@MainActor
final class KeptReplyTests: XCTestCase {
    private var defaults: UserDefaults!
    private var store: KeptReplies { KeptReplies(defaults: defaults) }

    override func setUp() {
        let suite = "kept-reply-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    }

    /// A launch reads what the last one kept: a new `RunDrafts` for the same run.
    func testWhatWasTypedIsThereAfterARelaunch() {
        let before = RunDrafts(keptAs: "run-1", in: store)
        before.reply = "fix the flaky test, then"
        XCTAssertEqual(RunDrafts(keptAs: "run-1", in: store).reply, "fix the flaky test, then")
    }

    func testEachRunKeepsItsOwnWords() {
        RunDrafts(keptAs: "run-1", in: store).reply = "one"
        RunDrafts(keptAs: "run-2", in: store).reply = "two"
        XCTAssertEqual(RunDrafts(keptAs: "run-1", in: store).reply, "one")
        XCTAssertEqual(RunDrafts(keptAs: "run-2", in: store).reply, "two")
        XCTAssertEqual(RunDrafts(keptAs: "run-3", in: store).reply, "")
    }

    /// A send that landed empties the box; the empty box is kept as nothing, so nothing accumulates.
    func testASentReplyLeavesNothingKept() {
        let drafts = RunDrafts(keptAs: "run-1", in: store)
        drafts.reply = "go"
        drafts.reply = ""
        XCTAssertEqual(RunDrafts(keptAs: "run-1", in: store).reply, "")
        XCTAssertTrue(defaults.dictionaryRepresentation().values.allSatisfy { ($0 as? [String: String])?.isEmpty != false })
    }

    func testARunThatIsGoneTakesItsWordsAndNoOthers() {
        RunDrafts(keptAs: "gone", in: store).reply = "mine"
        RunDrafts(keptAs: "here", in: store).reply = "theirs"
        store.forget(sessionKey: "gone")
        XCTAssertEqual(RunDrafts(keptAs: "gone", in: store).reply, "")
        XCTAssertEqual(RunDrafts(keptAs: "here", in: store).reply, "theirs")
    }

    /// Only the newest runs are kept, as for the review marks, so the map cannot grow without end.
    func testOnlyTheNewestRunsAreKept() {
        for index in 0...KeptReplies.maxEntries {
            RunDrafts(keptAs: String(format: "run-%04d", index), in: store).reply = "words \(index)"
        }
        XCTAssertEqual(RunDrafts(keptAs: "run-0000", in: store).reply, "")
        XCTAssertEqual(RunDrafts(keptAs: String(format: "run-%04d", KeptReplies.maxEntries), in: store).reply, "words 200")
    }

    /// Drafts of a run that is not real (a sample fleet) are not written.
    func testADraftWithNoKeyIsNotKept() {
        RunDrafts().reply = "sample"
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.contains("keptReplies") })
    }
}
