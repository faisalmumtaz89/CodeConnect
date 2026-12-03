import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// The diff parser and the QR payload — two places where being almost right is
/// indistinguishable from being right until it matters.
final class DiffAndPairingTests: XCTestCase {

    // MARK: Unified diff

    private let sample = """
        diff --git a/Sources/Feature.swift b/Sources/Feature.swift
        index 1a2b3c4..5d6e7f8 100644
        --- a/Sources/Feature.swift
        +++ b/Sources/Feature.swift
        @@ -1,7 +1,8 @@
         import Foundation
        \u{20}
         struct Feature {
        -    let title: String
        +    let title: String?
        +    let subtitle: String?
             let createdAt: Date
         }
        diff --git a/Sources/New.swift b/Sources/New.swift
        new file mode 100644
        index 0000000..abcdefg
        --- /dev/null
        +++ b/Sources/New.swift
        @@ -0,0 +1,2 @@
        +enum New {}
        +// end

        # 1 untracked file(s), not shown as a diff:
        #   Sources/Untracked.swift
        """

    func testParsesFilesHunksAndCounts() {
        let diff = UnifiedDiff.parse(sample)
        XCTAssertEqual(diff.files.count, 2)

        let modified = diff.files[0]
        XCTAssertEqual(modified.newPath, "Sources/Feature.swift")
        XCTAssertEqual(modified.status, .modified)
        XCTAssertEqual(modified.additions, 2)
        XCTAssertEqual(modified.deletions, 1)
        XCTAssertEqual(modified.hunks.count, 1)

        let added = diff.files[1]
        XCTAssertEqual(added.status, .added)
        XCTAssertEqual(added.newPath, "Sources/New.swift")
        XCTAssertEqual(added.additions, 2)
        XCTAssertEqual(added.deletions, 0)

        XCTAssertEqual(diff.additions, 4)
        XCTAssertEqual(diff.deletions, 1)
    }

    /// Untracked names arrive after the last hunk and belong to no file. Losing
    /// them would make the diff claim a completeness it does not have.
    func testTrailingUntrackedNamesAreKept() {
        let diff = UnifiedDiff.parse(sample)
        XCTAssertTrue(diff.trailing.contains("#   Sources/Untracked.swift"))
    }

    /// Line numbers have to be right on both sides or the diff is worse than
    /// useless: it would point at the wrong line of a file you are about to
    /// approve a change to.
    func testLineNumbersTrackBothSides() throws {
        let diff = UnifiedDiff.parse(sample)
        let lines = diff.files[0].hunks[0].lines
        XCTAssertEqual(lines.first?.oldNumber, 1)
        XCTAssertEqual(lines.first?.newNumber, 1)

        let deletion = try XCTUnwrap(lines.first { $0.kind == .deletion })
        XCTAssertEqual(deletion.oldNumber, 4)
        XCTAssertNil(deletion.newNumber, "a removed line has no line number in the new file")

        let additions = lines.filter { $0.kind == .addition }
        XCTAssertEqual(additions.map(\.newNumber), [4, 5])
        XCTAssertTrue(additions.allSatisfy { $0.oldNumber == nil })
    }

    /// The hunk's declared counts decide where the body ends, so trailing text
    /// that happens to start with a space is not eaten as diff content.
    func testHunkBodyEndsAtItsDeclaredCounts() {
        let diff = UnifiedDiff.parse(
            """
            diff --git a/a b/a
            --- a/a
            +++ b/a
            @@ -1,1 +1,1 @@
            -one
            +two
             this line is outside the hunk
            """)
        XCTAssertEqual(diff.files.count, 1)
        XCTAssertEqual(diff.files[0].hunks[0].lines.count, 2)
        XCTAssertTrue(diff.trailing.contains(" this line is outside the hunk"))
    }

    /// Git writes `\ No newline at end of file` after the line it describes, so
    /// the marker for a hunk's last line comes once both counts are spent. It
    /// still belongs to the hunk, and Copy Hunk copies it, here as `git diff HEAD`
    /// printed it for a file whose new side ends without a newline and for one
    /// where neither side does.
    func testNoNewlineMarkerAfterTheLastLineStaysWithItsHunk() {
        let diff = UnifiedDiff.parse(
            """
            diff --git a/both.txt b/both.txt
            index ee2363a..5c80f32 100644
            --- a/both.txt
            +++ b/both.txt
            @@ -1 +1 @@
            -before
            \\ No newline at end of file
            +after
            \\ No newline at end of file
            diff --git a/tail.txt b/tail.txt
            index 55f0bd0..823982e 100644
            --- a/tail.txt
            +++ b/tail.txt
            @@ -1,2 +1,2 @@
             before
            -second
            +after
            \\ No newline at end of file

            """)
        XCTAssertEqual(diff.files.map(\.id), ["both.txt", "tail.txt"])
        XCTAssertEqual(
            diff.files[0].hunks[0].text,
            "@@ -1 +1 @@\n-before\n\\ No newline at end of file\n+after\n\\ No newline at end of file")
        XCTAssertEqual(
            diff.files[1].hunks[0].text,
            "@@ -1,2 +1,2 @@\n before\n-second\n+after\n\\ No newline at end of file")
        XCTAssertEqual(diff.trailing, [""])
    }

    func testEmptyDiffIsEmpty() {
        let diff = UnifiedDiff.parse("")
        XCTAssertTrue(diff.files.isEmpty)
        XCTAssertTrue(diff.isEmpty)
    }

    /// A file with Windows line endings, as `git diff HEAD` printed it: each body
    /// line ends in a carriage return before the newline. Every line is its own
    /// row, the next file is still a file, the drawn text leaves the carriage
    /// return out, and Copy Hunk keeps each line's carriage return.
    func testCRLFLinesAreRowsOfTheirOwn() {
        let diff = UnifiedDiff.parse(
            "diff --git a/crlf.txt b/crlf.txt\n"
                + "index 1b7e4e0..44f6c9e 100644\n"
                + "--- a/crlf.txt\n"
                + "+++ b/crlf.txt\n"
                + "@@ -1,3 +1,3 @@\n"
                + "-before\r\n"
                + "+after\r\n"
                + " second\r\n"
                + " \r\n"
                + "diff --git a/lf.txt b/lf.txt\n"
                + "index a5d8dd3..caa6d94 100644\n"
                + "--- a/lf.txt\n"
                + "+++ b/lf.txt\n"
                + "@@ -1 +1 @@\n"
                + "-before\n"
                + "+after\n")
        XCTAssertEqual(diff.files.map(\.id), ["crlf.txt", "lf.txt"])
        let crlf = diff.files[0]
        XCTAssertEqual(crlf.additions, 1)
        XCTAssertEqual(crlf.deletions, 1)
        let lines = crlf.hunks[0].lines
        XCTAssertEqual(lines.map(\.text), ["before", "after", "second", ""])
        XCTAssertEqual(lines.map(\.oldNumber), [1, nil, 2, 3])
        XCTAssertEqual(lines.map(\.newNumber), [nil, 1, 2, 3])
        XCTAssertEqual(crlf.hunks[0].text, "@@ -1,3 +1,3 @@\n-before\r\n+after\r\n second\r\n \r")
        XCTAssertEqual(diff.files[1].additions, 1)
        XCTAssertEqual(diff.files[1].deletions, 1)
        XCTAssertEqual(diff.trailing, [""])
    }

    /// A line whose content begins with a combining mark: the mark joins git's
    /// `+` into one character, and the row is still an addition.
    func testCombiningMarkAfterTheMarkerIsStillContent() {
        let diff = UnifiedDiff.parse(
            """
            diff --git a/mark.txt b/mark.txt
            index 6fd4b3b..2d0c4bb 100644
            --- a/mark.txt
            +++ b/mark.txt
            @@ -1,3 +1,3 @@
             x
            -mid
            +\u{301}mid
             y

            """)
        let file = diff.files[0]
        XCTAssertEqual(file.additions, 1)
        XCTAssertEqual(file.deletions, 1)
        XCTAssertEqual(file.hunks[0].lines.map(\.kind), [.context, .deletion, .addition, .context])
        XCTAssertEqual(file.hunks[0].lines[2].text, "\u{301}mid")
        XCTAssertEqual(diff.trailing, [""])
    }

    func testBinaryAndRenameAreRecognised() {
        let diff = UnifiedDiff.parse(
            """
            diff --git a/logo.png b/logo.png
            index aaa..bbb 100644
            Binary files a/logo.png and b/logo.png differ
            diff --git a/old.swift b/new.swift
            similarity index 98%
            rename from old.swift
            rename to new.swift
            """)
        XCTAssertEqual(diff.files.count, 2)
        XCTAssertEqual(diff.files[0].status, .binary)
        XCTAssertEqual(diff.files[1].status, .renamed)
        XCTAssertTrue(diff.files[1].displayPath.contains("→"))
    }

    // MARK: Folding

    func testLongContextRunsFoldWithThreeLinesEachSide() {
        var lines: [UnifiedDiff.Line] = []
        lines.append(
            UnifiedDiff.Line(id: 0, kind: .addition, text: "+", oldNumber: nil, newNumber: 1))
        for index in 1...20 {
            lines.append(
                UnifiedDiff.Line(
                    id: index, kind: .context, text: "ctx \(index)", oldNumber: index,
                    newNumber: index))
        }
        lines.append(
            UnifiedDiff.Line(id: 21, kind: .deletion, text: "-", oldNumber: 21, newNumber: nil))

        let segments = UnifiedDiff.fold(lines)
        XCTAssertEqual(segments.count, 5)
        XCTAssertFalse(segments[0].isFolded)
        XCTAssertEqual(segments[1].lines.count, 3, "three lines of context stay after the change")
        XCTAssertTrue(segments[2].isFolded)
        XCTAssertEqual(segments[2].lines.count, 14)
        XCTAssertEqual(segments[3].lines.count, 3, "three lines stay before the next change")
        XCTAssertFalse(segments[4].isFolded)
    }

    func testShortContextRunsAreNotFolded() {
        let lines = (0..<4).map {
            UnifiedDiff.Line(id: $0, kind: .context, text: "c", oldNumber: $0, newNumber: $0)
        }
        let segments = UnifiedDiff.fold(lines)
        XCTAssertEqual(segments.count, 1)
        XCTAssertTrue(segments[0].isFolded, "a whole-context hunk has nothing worth keeping open")
    }

    // MARK: Soft wrap

    func testWrapMarksContinuationsAtTheRightWidth() {
        let text = String(repeating: "x", count: 25)
        let segments = DiffLineWrap.wrap(text, columns: 10)
        // First segment gets the full width; continuations lose a column to `↳`.
        XCTAssertEqual(segments.map(\.count), [10, 9, 6])
        XCTAssertEqual(segments.joined(), text, "wrapping must not lose or add a character")
    }

    func testShortLinesAreNotWrapped() {
        XCTAssertEqual(DiffLineWrap.wrap("short", columns: 40), ["short"])
        XCTAssertEqual(DiffLineWrap.wrap("", columns: 40), [" "])
    }

    /// A tab draws as columns to the next 4-column stop, so the changed words of
    /// a tab-indented line are highlighted where the reader sees them: in
    /// `\t\tdone(ctx, err)` the `, err` starts at column 16, not at character 10.
    func testATabIndentedEditIsHighlightedAtTheColumnsItIsDrawnAt() {
        XCTAssertEqual(DiffLineWrap.expandingTabs("\tif x {"), "    if x {")
        XCTAssertEqual(DiffLineWrap.expandingTabs("ab\tc"), "ab  c")
        let lines: [UnifiedDiff.Line] = [
            .init(id: 0, kind: .deletion, text: "\t\tdone(ctx)", oldNumber: 7, newNumber: nil),
            .init(id: 1, kind: .addition, text: "\t\tdone(ctx, err)", oldNumber: nil, newNumber: 7),
        ]
        XCTAssertEqual(CCDiffWordHighlight.map(for: lines)[1], [16..<21])
    }

    // MARK: QR pairing

    func testValidQRPayloadDecodes() {
        let result = PairingQRPayload.decode(
            #"{"v":1,"host":"mac.tail1234.ts.net","port":8787,"code":"ABCD2345"}"#)
        guard case .success(let payload) = result else { return XCTFail("should decode") }
        XCTAssertEqual(payload.host, "mac.tail1234.ts.net")
        XCTAssertEqual(payload.port, 8787)
        XCTAssertEqual(payload.code, "ABCD2345")
        XCTAssertTrue(payload.endpoint.isPairingCode)
        XCTAssertFalse(payload.endpoint.useTLS, "TLS is a fact the daemon reports, not a guess")
    }

    func testWrongVersionIsRefusedWithAReason() {
        let result = PairingQRPayload.decode(#"{"v":2,"host":"h","port":1,"code":"c"}"#)
        guard case .failure(let failure) = result else { return XCTFail("should refuse") }
        XCTAssertEqual(failure, .unsupportedVersion(2))
        XCTAssertTrue(
            failure.localizedDescription.contains("This code is from a newer version of CodeConnect."),
            failure.localizedDescription)
    }

    func testNonCodeConnectQRIsRefused() {
        guard case .failure(let failure) = PairingQRPayload.decode("https://example.com") else {
            return XCTFail("should refuse")
        }
        XCTAssertEqual(failure, .notJSON)
    }

    func testMissingCodeIsRefused() {
        guard case .failure(let failure) = PairingQRPayload.decode(#"{"v":1,"host":"h"}"#) else {
            return XCTFail("should refuse")
        }
        XCTAssertEqual(failure, .missingField("code"))
    }

    // MARK: Endpoint

    /// A pairing written before per-device credentials existed must survive the
    /// app update that introduced them.
    func testLegacyPairingRecordStillDecodes() throws {
        let legacy = Data(#"{"host":"100.1.2.3","port":8787,"token":"abc","useTLS":false}"#.utf8)
        let endpoint = try JSONDecoder().decode(DaemonEndpoint.self, from: legacy)
        XCTAssertEqual(endpoint.token, "abc")
        XCTAssertFalse(endpoint.isPairingCode)
        XCTAssertTrue(endpoint.hostIsIPLiteral)
    }

    /// A `tailscale cert` certificate has a DNS SAN, so TLS against a literal
    /// address can never validate — the app must know which it has.
    func testIPLiteralDetection() {
        XCTAssertTrue(
            // A real address, because this assertion is about *recognising* one.
            // 100.64.0.0/10 is the CGNAT range a tailnet actually issues from,
            // so this is shaped like the thing it stands for without being
            // anybody's machine.
            DaemonEndpoint.parse(address: "100.64.0.1", token: "t")?.hostIsIPLiteral == true)
        XCTAssertTrue(DaemonEndpoint.parse(address: "[fd7a::1]:8787", token: "t")?.hostIsIPLiteral == true)
        XCTAssertEqual(
            DaemonEndpoint.parse(address: "mac.tail1234.ts.net", token: "t")?.hostIsIPLiteral,
            false)
    }

    func testEndpointURLFollowsTheRequestedScheme() throws {
        let endpoint = try XCTUnwrap(DaemonEndpoint.parse(address: "mac.ts.net:9000", token: "t"))
        XCTAssertEqual(endpoint.url(useTLS: true)?.absoluteString, "wss://mac.ts.net:9000")
        XCTAssertEqual(endpoint.url(useTLS: false)?.absoluteString, "ws://mac.ts.net:9000")
    }

    // MARK: Deep links

    func testDeepLinkRoutes() {
        XCTAssertEqual(DeepLink(url: URL(string: "codeconnect://deck")!), .deck(requestID: nil))
        XCTAssertEqual(
            DeepLink(url: URL(string: "codeconnect://deck?request=toolu_1")!),
            .deck(requestID: "toolu_1"))
        XCTAssertEqual(
            DeepLink(url: URL(string: "codeconnect://session/cc-1")!),
            .session(sessionID: "cc-1", requestID: nil))
        XCTAssertEqual(
            DeepLink(url: URL(string: "codeconnect://session/cc-1?request=toolu_2")!),
            .session(sessionID: "cc-1", requestID: "toolu_2"))
        XCTAssertEqual(
            DeepLink(url: URL(string: "codeconnect://session/cc-1/diff")!),
            .diff(sessionID: "cc-1"))
        XCTAssertNil(DeepLink(url: URL(string: "https://example.com/deck")!))
        XCTAssertNil(DeepLink(url: URL(string: "codeconnect://nowhere")!))
    }

    // MARK: Who said it

    /// **The app must never be able to route its own words into the slot
    /// captioned "the daemon's own reason follows, verbatim".**
    ///
    /// Cold-launching `codeconnect://session/<uid>/diff` beats the socket: the
    /// sheet's `.task` fires `start(force:false)` while the connection is still
    /// being made, `loadDiff` refuses, and what the reader saw was
    /// `The Mac could not read the diff` over `No diff was produced. The
    /// daemon's own reason follows, verbatim.` over **`Connecting to the
    /// daemon…`** — a sentence `LinkHealth` wrote about itself, attributed to
    /// the Mac. The `notConnected` branch that should have drawn instead has
    /// existed all along and was simply unreachable, because the state carried
    /// a `String` and a string does not say who wrote it.
    @MainActor
    func testAFailureWithNoDaemonBehindItIsTaggedAsTheAppsOwn() {
        let model = AppModel()
        // Nothing is connected in a unit test, which is exactly the deep-link
        // race this reproduces.
        model.loadDiff(key: "cc-1")

        guard case .failed(let failure) = model.diffState(for: "cc-1") else {
            return XCTFail("an unconnected diff request has to fail, not hang")
        }
        XCTAssertFalse(
            failure.isFromDaemon,
            "the daemon was never asked, so nothing it said can be quoted")
        XCTAssertTrue(
            model.diffState(for: "cc-1").failedOnTheLink,
            "the screen distinguishes a link failure so it can draw its own state for it")
        if case .daemon = failure { XCTFail("a link failure is never a daemon failure") }
    }

    /// The two origins are distinguishable at the point of use, which is what
    /// the `failed(_:)` branch's caption depends on.
    func testOnlyADaemonFailureMayBeQuoted() {
        XCTAssertTrue(DiffFailure.daemon("session directory is not readable").isFromDaemon)
        XCTAssertFalse(DiffFailure.app("Connecting to the daemon…").isFromDaemon)
        XCTAssertEqual(DiffFailure.app("Connecting to the daemon…").reason, "Connecting to the daemon…")
    }

    func testDeepLinksRoundTripThroughTheirURLs() throws {
        for link in [
            DeepLink.deck(requestID: nil),
            .deck(requestID: "toolu_1"),
            .session(sessionID: "cc-1", requestID: nil),
            .session(sessionID: "cc-1", requestID: "toolu_2"),
            .diff(sessionID: "cc-1"),
        ] {
            let url = try XCTUnwrap(link.url)
            XCTAssertEqual(DeepLink(url: url), link)
        }
    }
}

/// The manual pairing field takes either credential, because `codeconnect pair` tells the
/// user they may type the code by hand — and it prints it hyphenated.
final class CredentialInputTests: XCTestCase {
    func testHyphenatedPairingCodeIsRecognised() {
        XCTAssertEqual(PairingCredentialInput.classify("35AG-AE55"), .pairingCode("35AGAE55"))
        XCTAssertEqual(PairingCredentialInput.classify(" 35agae55 "), .pairingCode("35AGAE55"))
    }

    func testStaticTokenIsRecognised() {
        let token = "8ef368f146c2c387c55310a00cab548a52717a20a40e85ca3f6a515fb70eff39"
        XCTAssertEqual(PairingCredentialInput.classify(token), .token(token))
    }

    /// An 8-character hex string is ambiguous by shape; the code reading wins,
    /// because a token is never that short.
    func testShortHexReadsAsACode() {
        XCTAssertEqual(PairingCredentialInput.classify("deadbeef"), .pairingCode("DEADBEEF"))
    }

    func testNonsenseIsRefusedRatherThanGuessed() {
        XCTAssertNil(PairingCredentialInput.classify(""))
        XCTAssertNil(PairingCredentialInput.classify("abc"))
        XCTAssertNil(PairingCredentialInput.classify("hello world"))
    }
}
