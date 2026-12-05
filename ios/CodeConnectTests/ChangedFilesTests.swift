import XCTest

@testable import CodeConnectKit

/// A run's changed files as the Changes panel lists them (`ChangedFile.rows`): the computer's own list (minor 53) by
/// folder and then name, each joined to its part of the captured diff by its path (a deleted file's by its old one),
/// and from an older computer the files the diff holds.
final class ChangedFilesTests: XCTestCase {
    private let unified = """
        diff --git a/macos/Views/Reply.swift b/macos/Views/Reply.swift
        index 1111111..2222222 100644
        --- a/macos/Views/Reply.swift
        +++ b/macos/Views/Reply.swift
        @@ -1,2 +1,2 @@
        -old line
        +new line
         kept
        diff --git a/README.md b/README.md
        deleted file mode 100644
        index 3333333..0000000
        --- a/README.md
        +++ /dev/null
        @@ -1 +0,0 @@
        -gone
        diff --git a/kit/Old.swift b/kit/New.swift
        similarity index 100%
        rename from kit/Old.swift
        rename to kit/New.swift

        """

    private func diff(files: String?) throws -> SessionDiff {
        let list = files.map { #","files":\#($0)"# } ?? ""
        let json = #"{"session_id":"s","unified":"","captured_at":"2026-11-26T10:00:00Z"\#(list)}"#
        return try JSONDecoder().decode(SessionDiff.self, from: Data(json.utf8))
    }

    func testTheComputersListIsSortedByFolderThenNameAndJoinedToItsDiff() throws {
        let raw = try diff(files: """
            [{"path":"macos/Views/Reply.swift","status":"modified","added":1,"removed":1},
             {"path":"notes/todo.txt","status":"untracked","added":3,"removed":0},
             {"path":"README.md","status":"deleted","added":0,"removed":1},
             {"path":"kit/New.swift","old_path":"kit/Old.swift","status":"renamed","added":0,"removed":0},
             {"path":"assets/logo.png","status":"added","binary":true}]
            """)
        let rows = ChangedFile.rows(raw, UnifiedDiff.parse(unified))

        XCTAssertEqual(
            rows.map(\.path),
            ["README.md", "assets/logo.png", "kit/New.swift", "macos/Views/Reply.swift", "notes/todo.txt"],
            "by folder, the top folder first, then by name")
        XCTAssertEqual(rows.map(\.folder), ["", "assets/", "kit/", "macos/Views/", "notes/"])
        XCTAssertEqual(rows.map(\.name), ["README.md", "logo.png", "New.swift", "Reply.swift", "todo.txt"])

        let byPath = Dictionary(uniqueKeysWithValues: rows.map { ($0.path, $0) })
        XCTAssertEqual(byPath["macos/Views/Reply.swift"]?.diff?.newPath, "macos/Views/Reply.swift")
        XCTAssertEqual(byPath["README.md"]?.diff?.oldPath, "README.md", "a deleted file joins by its old path")
        XCTAssertEqual(byPath["kit/New.swift"]?.diff?.status, .renamed, "a renamed file joins by its new path")
        XCTAssertNil(byPath["notes/todo.txt"]?.diff, "an untracked file has no part of the captured diff")
        XCTAssertEqual(byPath["notes/todo.txt"]?.added, 3, "its lines are the computer's count")
        XCTAssertNil(byPath["assets/logo.png"]?.added, "a binary file's lines are not counted")
        XCTAssertNil(byPath["assets/logo.png"]?.diff)
    }

    /// A file git prints with a quoted path (its default for a name outside ASCII) is in the computer's list but joins
    /// no parsed file: its row has no diff to open, and its diff is still drawn among the blocks.
    func testEveryParsedFileIsABlockEvenWhenItsRowCannotJoinIt() throws {
        let quoted = #"""
            diff --git "a/caf\303\251.txt" "b/caf\303\251.txt"
            index 1111111..2222222 100644
            --- "a/caf\303\251.txt"
            +++ "b/caf\303\251.txt"
            @@ -1 +1 @@
            -a
            +b

            """#
        let raw = try diff(files: #"[{"path":"café.txt","status":"modified","added":1,"removed":1}]"#)
        let parsed = UnifiedDiff.parse(quoted)

        XCTAssertNil(ChangedFile.rows(raw, parsed).first?.diff, "the quoted header names no file the list names")
        XCTAssertEqual(ChangedFile.blocks(parsed).count, 1, "its diff is still a block")
        XCTAssertNotNil(ChangedFile.blocks(parsed).first?.diff)
    }

    func testAnOlderComputersRowsAreTheFilesItsDiffHolds() throws {
        let rows = ChangedFile.rows(try diff(files: nil), UnifiedDiff.parse(unified))

        XCTAssertEqual(rows.map(\.path), ["README.md", "kit/New.swift", "macos/Views/Reply.swift"])
        XCTAssertEqual(rows.map(\.added), [0, 0, 1])
        XCTAssertEqual(rows.map(\.removed), [1, 0, 1])
        XCTAssertEqual(rows.map { $0.diff?.status }, [.deleted, .renamed, .modified])
    }

    func testDuplicateLegacyPathsCannotSelectOrCommentButExactUTF8SiblingsCan() throws {
        let names = ["note-�", "note-�", "café", "cafe\u{301}"]
        for order in [Array(names.indices), Array(names.indices.reversed())] {
            let text = order.map { i in
                "diff --git a/\(names[i]) b/\(names[i])\n--- a/\(names[i])\n+++ b/\(names[i])\n@@ -0,0 +1 @@\n+marker-\(i)\n"
            }.joined()
            let raw = SessionDiff(sessionID: "s", unified: text, truncated: false, capturedAt: "", note: nil,
                                  files: try diff(files: "[" + names.map { #"{"path":"\#($0)","status":"modified"}"# }.joined(separator: ",") + "]").files)
            let parsed = raw.parsed
            let rows = ChangedFile.rows(raw, parsed)
            XCTAssertEqual(Set(rows.map(\.id)).count, 4)
            XCTAssertEqual(Set(parsed.files.map(\.id)).count, 4)
            XCTAssertEqual(rows.filter { $0.path == "note-�" && $0.diff == nil }.count, 2)
            XCTAssertEqual(parsed.files.filter(\.pathIsAmbiguous).count, 2)
            for i in 2..<4 {
                let row = try XCTUnwrap(rows.first { $0.path.utf8.elementsEqual(names[i].utf8) })
                XCTAssertEqual(row.diff?.hunks.first?.lines.first?.text, "marker-\(i)")
            }
        }
    }

    func testAPartialLegacyCaptureCannotProveWhichReplacementNameItContains() throws {
        let paths = ["plain.txt", "note-�"]
        let text = paths.map { "diff --git a/\($0) b/\($0)\n" }.joined()
        for cut in ["truncated", "files_truncated"] {
            for acknowledgement: Bool? in [nil, true, nil, false] {
                var frame: [String: Any] = [
                    "session_id": "test", "unified": text, cut: true,
                    "files": paths.map { ["path": $0, "status": "modified"] },
                ]
                if let acknowledgement { frame["byte_paths"] = acknowledgement }
                let data = try JSONSerialization.data(withJSONObject: frame)
                let raw = try JSONDecoder().decode(SessionDiff.self, from: data)
                let parsed = raw.parsed
                let rows = ChangedFile.rows(raw, parsed)
                XCTAssertNotNil(rows.first { $0.path == "plain.txt" }?.diff)
                let literal = try XCTUnwrap(rows.first { $0.path == "note-�" })
                XCTAssertEqual(literal.diff != nil, acknowledgement == true)
                XCTAssertEqual(parsed.files.first { $0.newPath == "note-�" }?.pathIsAmbiguous, acknowledgement != true)
            }
        }
    }

    func testBytePathBlocksUseTheirOwnKeysAndKeepLabelsInComments() throws {
        let names = [Data([0x78, 0xfe]), Data([0x78, 0xff])]
        let labels = ["./$'x\\376'", "./$'x\\377'"]
        for order in [[0, 1], [1, 0]] {
            let entries = order.map { i -> [String: Any] in
                let patch = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -0,0 +1 @@\n+marker-\(i)\n"
                return ["status": "modified", "path": labels[i], "added": 1, "removed": 0,
                        "byte_path": ["key": names[i].base64EncodedString(), "patch": patch]]
            }
            let data = try JSONSerialization.data(withJSONObject: ["session_id": "s", "files": entries])
            let raw = try JSONDecoder().decode(SessionDiff.self, from: data)
            var parsed = raw.parsed
            parsed.files.reverse()
            let rows = ChangedFile.rows(raw, parsed)
            XCTAssertEqual(Set(rows.map(\.id)).count, 2)
            for i in names.indices {
                let block = try XCTUnwrap(rows.first { $0.path == labels[i] }?.diff)
                let hunk = try XCTUnwrap(block.hunks.first)
                XCTAssertEqual(block.displayPath, labels[i])
                XCTAssertEqual(block.shortName, labels[i])
                XCTAssertEqual(hunk.lines.first?.text, "marker-\(i)")
                XCTAssertEqual(ChangesWords.commentAnchor(file: block, hunk: hunk), "In `\(labels[i])` line 1")
            }
        }
    }

    func testOneTypeChangeKeepsItsDeletionAndAdditionAsOneSelectableFile() throws {
        let deleted = """
            diff --git a/café.txt b/café.txt
            deleted file mode 100644
            index 7c7b33b..0000000
            --- a/café.txt
            +++ /dev/null
            @@ -1 +0,0 @@
            -old marker

            """
        let added = """
            diff --git a/café.txt b/café.txt
            new file mode 120000
            index 0000000..988bb7c
            --- /dev/null
            +++ b/café.txt
            @@ -0,0 +1 @@
            +nonexistent-test-owned-target

            """
        let typeChange = #"{"path":"café.txt","status":"type_changed"}"#
        let modified = #"{"path":"café.txt","status":"modified"}"#
        for (text, records, selectable) in [
            (deleted + added, [typeChange], true), (added + deleted, [typeChange], true),
            (deleted + added, [typeChange, typeChange], false), (deleted + added, [modified], false),
            (deleted + deleted, [typeChange], false),
        ] {
            let listed = try diff(files: "[" + records.joined(separator: ",") + "]")
            let raw = SessionDiff(sessionID: "s", unified: text, truncated: false, capturedAt: "", note: nil, files: listed.files)
            let parsed = raw.parsed
            let rows = ChangedFile.rows(raw, parsed)
            if selectable {
                XCTAssertEqual(parsed.files.count, 1)
                let block = try XCTUnwrap(rows.first?.diff)
                XCTAssertFalse(block.pathIsAmbiguous)
                XCTAssertEqual(block.displayPath, "café.txt")
                XCTAssertEqual(block.hunks.flatMap(\.lines).map(\.text), ["old marker", "nonexistent-test-owned-target"])
                XCTAssertEqual(block.additions, 1)
                XCTAssertEqual(block.deletions, 1)
            } else {
                XCTAssertEqual(parsed.files.count, 2)
                XCTAssertTrue(parsed.files.allSatisfy(\.pathIsAmbiguous))
                XCTAssertTrue(rows.allSatisfy { $0.diff == nil })
            }
        }
    }
}
