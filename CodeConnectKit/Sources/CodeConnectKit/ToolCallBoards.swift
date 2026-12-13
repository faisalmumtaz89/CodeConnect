#if DEBUG
    import Foundation

    /// **The approved tool-call boards' scenes as the items the apps draw** (`design/tool-calls`, boards 1 to 5),
    /// for the apps' render checks. Each call carries the data the rules turn into the board's words, so a line reads
    /// what the board prints wherever a rule has an exact source: "214 lines" from the result's own count, "+4 −2" from
    /// the patch, "14 calls" from the subagent's own total, a time from the call's duration. Where the rules leave a cost
    /// empty (a search's matches, a listing's items, a web search's results, a fetch's size) the call
    /// carries nothing for it and its line shows the empty slot. The content is invented.
    public enum ToolCallBoards {
        // MARK: Board 1: call lines

        /// Every kind of call (board 1, "Each kind of call"), settled, in the board's order.
        public static let kinds: [ToolItem] = [
            read("Sources/Sidebar/SidebarView.swift", lines: 214, id: "kind-read"),
            search("ProjectGroup", in: "Sources/", id: "kind-search"),
            list("Sources/Sidebar/", id: "kind-list"),
            command("swift test --filter SidebarTests", ms: 4200, id: "kind-command"),
            edit("Sources/Sidebar/SidebarView.swift", added: 4, removed: 2, lines: sidebarEdit, id: "kind-edit"),
            create("Sources/Model/ProjectGroup.swift", lines: 48, id: "kind-create"),
            web("SwiftUI List section spacing", id: "kind-web"),
            fetch("developer.apple.com/documentation/swiftui/list", id: "kind-fetch"),
            mcp(server: "Linear", tool: "create_issue", ms: 1100, id: "kind-mcp"),
            subagent("Audit the settings panes", calls: 14, id: "kind-subagent"),
            plan(id: "kind-plan"),
        ]

        /// A command in each state (board 1, "States"), by the word the board labels it with. `now` dates the running one.
        public static func states(now: Date) -> [(label: String, tool: ToolItem)] {
            let build = "npm test -- --watch=false"
            var running = command(build, ms: nil, status: .running, id: "state-running")
            running.startedAt = now.addingTimeInterval(-4.4)
            let denied = command("rm -rf build/ .cache/", ms: nil, status: .denied, id: "state-denied")
            return [
                ("Running", running),
                ("Done", command(build, ms: 2300, id: "state-done")),
                ("Failed", command(build, ms: 2300, status: .failed, id: "state-failed")),
                ("Interrupted", command(build, ms: 4100, status: .interrupted, id: "state-interrupted")),
                ("Denied", denied),
                ("No result", command(build, ms: nil, status: .unresolved, id: "state-none")),
            ]
        }

        /// The call the interactive states (rest, hover, pressed, keyboard focus) and the 125% scene draw.
        public static let edited = edit(
            "Sources/Sidebar/SidebarView.swift", added: 4, removed: 2, lines: sidebarEdit, id: "interactive-edit")

        /// The two calls of board 1's "Interface size 125%" scene.
        public static let sized: [ToolItem] = [
            edit("Sources/Sidebar/SidebarView.swift", added: 4, removed: 2, lines: sidebarEdit, id: "sized-edit"),
            command("swift test --filter SidebarTests", ms: 4200, id: "sized-command"),
        ]

        // MARK: Board 2: opened calls

        /// The calls of board 2's first card, in its order: an edit, a created file, a command, a read, a search and a web
        /// search, each carrying what its opened detail shows.
        public static let opened: [ToolItem] = [
            edited,
            create("Sources/Model/ProjectGroup.swift", lines: 48, id: "opened-create"),
            command(
                "swift test --filter SidebarTests", ms: 4200,
                output: "Test Suite 'SidebarTests' passed.\n  Executed 18 tests, with 0 failures in 3.912s", exitCode: 0,
                id: "opened-command"),
            read(
                "Sources/Sidebar/SidebarView.swift", lines: 214,
                first: [
                    "import SwiftUI", "", "struct SidebarView: View {", "    @Environment(Store.self) var store",
                    "    var groups: [ProjectGroup]",
                ], id: "opened-read"),
            search(
                "ProjectGroup", in: "Sources/",
                matches: [
                    "Sidebar/SidebarView.swift:5:    var groups: [ProjectGroup]",
                    "Model/ProjectGroup.swift:3:struct ProjectGroup: Identifiable, Equatable {",
                    "Model/Store.swift:88:    func groups() -> [ProjectGroup]",
                ], id: "opened-search"),
            web(
                "SwiftUI List section spacing",
                results: [
                    ("List section spacing \u{00B7} Apple Developer", "developer.apple.com/documentation/swiftui/list"),
                    ("Tighter List rows in iOS 18", "swiftbysundell.com/articles/swiftui-list-styling"),
                ], id: "opened-web"),
        ]

        /// The calls of board 2's second card, in its order: a fetch, an MCP call, a subagent, a plan and a failed
        /// command. The MCP call's raw input is the board's last scene.
        public static let openedOthers: [ToolItem] = [
            tool(
                "WebFetch", "developer.apple.com/documentation/swiftui/list", .web,
                input: .object(["url": .string("developer.apple.com/documentation/swiftui/list")]),
                output:
                    "List | Apple Developer Documentation\nA container that presents rows of data arranged in a single column, optionally providing the ability to select one or more members.",
                status: .succeeded, ms: nil, id: "opened-fetch"),
            mcp(
                server: "Linear", tool: "create_issue", ms: 1100,
                input: .object(["team": .string("MAC"), "title": .string("Sidebar groups jump on reorder")]),
                output: "Created MAC-412 \u{00B7} Sidebar groups jump on reorder", id: "opened-mcp"),
            subagent(
                "Audit the settings panes", calls: 14, ms: 72_000,
                answer:
                    "All six panes match screens 37\u{2013}41 except Folders: its empty state is missing. I listed the three strings it needs.",
                id: "opened-subagent"),
            plan(id: "opened-plan"),
            command(
                "npm test -- --watch=false", ms: 2300, status: .failed,
                output: "FAIL  src/sidebar.test.ts\n  \u{25CF} groups \u{203A} keeps rows in order\n    Expected: 3, Received: 2",
                exitCode: 1, id: "opened-failure"),
        ]

        // MARK: Board 3: runs and edge cases

        /// The run of nineteen calls (board 3: closed, open on its latest five, open on all nineteen), one of which
        /// failed; its sentence is "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files".
        public static let nineteen: [TimelineItem] = timeline(nineteenCalls)

        /// Eight calls (boards 3 and 5): five files read, one search, one command (the build, running while `live`), one
        /// edit. The first began 1:12 before `now`, the last 0:07 before it.
        public static func eightCalls(now: Date, live: Bool) -> [TimelineItem] {
            var calls = [
                read("Sources/Sidebar/SidebarView.swift", lines: 214, id: "live-1"),
                read("Sources/Model/Store.swift", lines: 412, id: "live-2"),
                search("rowSpacing", in: "Sources/", id: "live-3"),
                edit("Sources/Sidebar/SessionRow.swift", added: 6, removed: 3, id: "live-4"),
                read("Sources/Sidebar/GroupHeader.swift", lines: 40, id: "live-5"),
                read("Sources/Theme/Tokens.swift", lines: 52, id: "live-6"),
                read("Sources/Theme/Theme.swift", lines: 88, id: "live-7"),
                command("swift build", ms: nil, status: live ? .running : .succeeded, id: "live-8"),
            ]
            for index in calls.indices {
                calls[index].startedAt = now.addingTimeInterval(-72.4 + 65 * Double(index) / 7)
            }
            return timeline(calls)
        }

        /// Three files read, then a command waiting for the person's answer (board 3, "An approval ends a run").
        public static func approvalBetween(now: Date) -> [TimelineItem] {
            let reads = timeline(
                [
                    read("Sources/Sidebar/SidebarView.swift", lines: 214, id: "wait-1"),
                    read("Sources/Sidebar/SessionRow.swift", lines: 96, id: "wait-2"),
                    read("Sources/Theme/Theme.swift", lines: 88, id: "wait-3"),
                ], from: now)
            let card = try! JSONDecoder().decode(
                ApprovalCard.self,
                from: Data(
                    """
                    {"request_id":"wait-card","payload_hash":"hash","tool_name":"Bash",
                     "tool_input":{"command":"rm -rf .build/sidebar-cache"},
                     "display_text":"rm -rf .build/sidebar-cache"}
                    """.utf8))
            let item = ApprovalItem(
                card: card, requestedAt: now, sessionKey: "board", outcome: nil, codexResolution: nil, risk: nil)
            return reads + [TimelineItem(id: "wait-card", seq: 10, date: now, content: .approval(item))]
        }

        /// Five calls, each at an edge of what a line must hold: a long path, a long command, a right-to-left folder, a
        /// path in another script, an emoji (board 3, "Long paths keep the file name").
        public static let edgeCases: [ToolItem] = [
            read(
                "Packages/CodeConnectKit/Sources/CodeConnectKit/Sessions/Sidebar/Grouping/ProjectGroupingStrategy.swift",
                lines: 388, id: "edge-long"),
            command(
                "xcodebuild -scheme CodeConnect -destination \"platform=macOS,arch=arm64\" -configuration Release "
                    + "-derivedDataPath .build/dd test", ms: 184_000, id: "edge-command"),
            edit("docs/\u{0645}\u{0633}\u{062A}\u{0646}\u{062F}\u{0627}\u{062A}/\u{062F}\u{0644}\u{064A}\u{0644}-\u{0627}\u{0644}\u{0645}\u{0633}\u{062A}\u{062E}\u{062F}\u{0645}.md",
                added: 3, removed: 1, id: "edge-rtl"),
            read("Resources/Localizable/\u{65E5}\u{672C}\u{8A9E}/\u{30B5}\u{30A4}\u{30C9}\u{30D0}\u{30FC}.strings", lines: 62, id: "edge-cjk"),
            read("Sources/Emoji/\u{1F3A8} Palette.swift", lines: 40, id: "edge-emoji"),
        ]

        /// A run of 103 calls: 64 files read, 18 searches, 12 commands, 9 edits (board 3, "A run of 103 calls").
        public static let hundredAndThree: [TimelineItem] = timeline(
            (0..<64).map { read("Sources/Module\($0 / 8)/File\($0).swift", lines: 20 + $0, id: "many-r\($0)") }
                + (0..<18).map { search("symbol\($0)", in: "Sources/", id: "many-s\($0)") }
                + (0..<12).map { command("swift build --target T\($0)", ms: 3000 + $0, id: "many-c\($0)") }
                + (0..<9).map { edit("Sources/Module0/File\($0).swift", added: 2, removed: 1, id: "many-e\($0)") })

        /// An edit of 538 lines: 412 added and 126 removed (board 3's last scene). It opens to its first 40 lines and
        /// "Show 498 more lines".
        public static let largeDiff = edit(
            "Sources/Sidebar/SidebarView.swift", added: 412, removed: 126, lines: sidebarEdit.filter { $0.first != " " }
                + (0..<124).flatMap { ["-    old line \($0)"] + (0..<3).map { "+    new line \($0)" } }
                + (0..<36).map { "+    new line \($0)" },
            id: "large-edit")

        // MARK: Board 4: settled example

        /// The settled conversation (board 4): a request, an opening line, two calls that read and searched, the one
        /// call that was approved, the nineteen calls and the closing words: 22 calls.
        public static let settled: [TimelineItem] = {
            var approved = command(
                "rm -rf .build/sidebar-cache", ms: 200, id: "settled-approved")
            approved.approval = ToolApproval(
                verdict: .allowed, requestedAt: base.addingTimeInterval(5), answeredAt: base.addingTimeInterval(5.1))
            let before = [
                prompt("settled-prompt", 1, "Group the sidebar by project and keep rows 2pt apart; test the sidebar when you\u{2019}re done."),
                reply("settled-start", 2, "I\u{2019}ll start by reading how the sidebar builds its rows."),
            ]
            let early = [
                read("Sources/Sidebar/SidebarView.swift", lines: 214, id: "settled-a"),
                search("rowSpacing", in: "Sources/", id: "settled-b"),
            ]
            return before + items(early, from: 3) + items([approved], from: 6)
                + [reply("settled-middle", 7, "Now grouping by project and tightening the row gap.")]
                + items(nineteenCalls, from: 8)
                + [
                    reply(
                        "settled-end", 40,
                        "One test failed because the old fixture expected three rows; I fixed the fixture and the suite passes. The sidebar now groups by project with rows 2pt apart.")
                ]
        }()

        // MARK: Board 5: live example

        /// The live conversation (board 5): the request, an opening line, and eight calls, the last one running.
        public static func liveConversation(now: Date) -> [TimelineItem] {
            let calls = eightCalls(now: now, live: true)
            return [
                prompt("live-prompt", 1, "Group the sidebar by project and keep rows 2pt apart; test the sidebar when you\u{2019}re done."),
                reply("live-start", 2, "I\u{2019}ll read the sidebar and its tokens, then tighten the rows."),
            ] + calls.map {
                TimelineItem(id: $0.id, seq: $0.seq + 2, date: $0.date, content: $0.content)
            }
        }

        // MARK: The nineteen calls

        private static let nineteenCalls: [ToolItem] = [
            read("Sources/Sidebar/SessionRow.swift", lines: 96, id: "n-1"),
            read("Sources/Sidebar/GroupHeader.swift", lines: 40, id: "n-2"),
            read("Sources/Sidebar/SidebarFooter.swift", lines: 61, id: "n-3"),
            read("Sources/Model/Store.swift", lines: 412, id: "n-4"),
            read("Sources/Model/ProjectGroup.swift", lines: 48, id: "n-5"),
            read("Tests/SidebarTests.swift", lines: 130, id: "n-6"),
            read("Sources/Theme/Theme.swift", lines: 88, id: "n-7"),
            read("Sources/Theme/Tokens.swift", lines: 52, id: "n-8"),
            search("rowSpacing", in: "Sources/", id: "n-9"),
            search("ProjectGroup", in: "Tests/", id: "n-10"),
            edit("Sources/Sidebar/SessionRow.swift", added: 6, removed: 3, id: "n-11"),
            edit("Sources/Model/Store.swift", added: 12, removed: 1, id: "n-12"),
            command("swift build", ms: 11800, id: "n-13"),
            edit("Sources/Sidebar/GroupHeader.swift", added: 2, removed: 2, id: "n-14"),
            read("Sources/Sidebar/SidebarView.swift", lines: 214, id: "n-15"),
            edit("Sources/Sidebar/SidebarView.swift", added: 4, removed: 2, lines: sidebarEdit, id: "n-16"),
            command(
                "swift test --filter SidebarTests", ms: 6100, status: .failed,
                output: "SidebarTests.swift:88: error: XCTAssertEqual failed:\n(\"2\") is not equal to (\"3\") \u{2013} groups keep rows in order",
                exitCode: 1, id: "n-17"),
            edit("Tests/SidebarTests.swift", added: 3, removed: 1, id: "n-18"),
            command("swift test --filter SidebarTests", ms: 5700, id: "n-19"),
        ]

        // MARK: Building

        private static let base = Date(timeIntervalSince1970: 1_800_000_000)

        private static func timeline(_ calls: [ToolItem], from now: Date? = nil) -> [TimelineItem] {
            items(calls, from: 1, at: now ?? base)
        }

        private static func items(_ calls: [ToolItem], from seq: UInt64, at date: Date? = nil) -> [TimelineItem] {
            calls.enumerated().map { index, call in
                TimelineItem(
                    id: call.toolUseID ?? "board-\(seq)-\(index)", seq: seq + UInt64(index),
                    date: (date ?? base).addingTimeInterval(Double(seq) + Double(index)), content: .tool(call))
            }
        }

        private static func prompt(_ id: String, _ seq: UInt64, _ text: String) -> TimelineItem {
            TimelineItem(id: id, seq: seq, date: base.addingTimeInterval(Double(seq)), content: .userMessage(text))
        }

        private static func reply(_ id: String, _ seq: UInt64, _ text: String) -> TimelineItem {
            TimelineItem(id: id, seq: seq, date: base.addingTimeInterval(Double(seq)), content: .agentMessage(text))
        }

        /// The diff board 2 prints for the sidebar's edit: unchanged lines have one leading space, as a patch holds them.
        private static let sidebarEdit = [
            "     var body: some View {", "-        List(sessions) { row in", "+        List(groups) { group in",
            "+            Section { rows(group) }", "                 .listRowInsets(.init())",
            "-        }.padding(.top, 4)", "+        }.padding(.top, 2)", "+        .animation(.snappy, value: groups)",
        ]

        private static func tool(
            _ name: String, _ argument: String, _ category: ToolItem.Category, input: JSONValue, output: String?,
            status: ToolStatus, ms: Int?, id: String, details: JSONValue? = nil, exitCode: Int? = nil
        ) -> ToolItem {
            var payload: [String: JSONValue] = [:]
            if let details { payload["result_details"] = details }
            if let exitCode { payload["exit_code"] = .int(Int64(exitCode)) }
            return ToolItem(
                toolUseID: id, name: name, argument: argument, status: status, durationMS: ms, input: input,
                output: output, isTruncated: false, category: category,
                details: payload.isEmpty ? nil : ToolResultDetails(payload: .object(payload)))
        }

        private static func read(_ path: String, lines: Int, first: [String]? = nil, id: String) -> ToolItem {
            let shown = first.map { $0.enumerated().map { "\($0.offset + 1)\t\($0.element)" } }
                ?? (1...3).map { "\($0)\t// line \($0)" }
            return tool(
                "Read", path, .read, input: .object(["file_path": .string(path)]),
                output: shown.joined(separator: "\n"), status: .succeeded, ms: nil, id: id,
                details: .object([
                    "file": .object(["numLines": .int(Int64(lines)), "startLine": .int(1), "totalLines": .int(Int64(lines))])
                ]))
        }

        private static func search(_ pattern: String, in folder: String, matches: [String]? = nil, id: String) -> ToolItem {
            tool(
                "Grep", "\(pattern)  \(folder)", .search,
                input: .object(["pattern": .string(pattern), "path": .string(folder)]),
                output: (matches ?? ["\(folder)Sidebar/SessionRow.swift:12"]).joined(separator: "\n"), status: .succeeded,
                ms: nil, id: id)
        }

        private static func list(_ folder: String, id: String) -> ToolItem {
            tool(
                "List", folder, .list, input: .object(["path": .string(folder)]), output: "SidebarView.swift",
                status: .succeeded, ms: nil, id: id)
        }

        private static func command(
            _ text: String, ms: Int?, status: ToolStatus = .succeeded, output: String = "Build complete",
            exitCode: Int? = nil, id: String
        ) -> ToolItem {
            tool(
                "Bash", text, .command, input: .object(["command": .string(text)]),
                output: status == .unresolved || status == .denied ? nil : output, status: status, ms: ms, id: id,
                exitCode: exitCode)
        }

        /// An edit whose patch is `lines` (a patch's own lines: " ", "-" or "+" first) when given, else `removed` then
        /// `added` invented lines. Its hunk starts at line 41.
        private static func edit(
            _ path: String, added: Int, removed: Int, lines: [String]? = nil, id: String
        ) -> ToolItem {
            let lines = lines ?? (0..<removed).map { "-    old line \($0)" } + (0..<added).map { "+    new line \($0)" }
            let context = lines.filter { $0.first == " " }.count
            return tool(
                "Edit", path, .edit,
                input: .object([
                    "file_path": .string(path), "old_string": .string("old"), "new_string": .string("new"),
                ]), output: "The file \(path) has been updated.", status: .succeeded, ms: nil, id: id,
                details: .object([
                    "type": .string("update"),
                    "structuredPatch": .array([
                        .object([
                            "oldStart": .int(41), "oldLines": .int(Int64(removed + context)), "newStart": .int(41),
                            "newLines": .int(Int64(added + context)), "lines": .array(lines.map(JSONValue.string)),
                        ])
                    ]),
                ]))
        }

        /// A created file of `lines` lines, the first four those of board 2's `ProjectGroup.swift`.
        private static func create(_ path: String, lines: Int, id: String) -> ToolItem {
            let first = ["import Foundation", "", "struct ProjectGroup: Identifiable, Equatable {", "    let id: String"]
            let rest = (first.count + 1..<lines).map { "    let value\($0) = \($0)" } + ["}"]
            let content = (first + rest).joined(separator: "\n") + "\n"
            return tool(
                "Write", path, .edit,
                input: .object(["file_path": .string(path), "content": .string(content)]),
                output: "File created successfully at: \(path)", status: .succeeded, ms: nil, id: id,
                details: .object(["type": .string("create")]))
        }

        private static func web(_ query: String, results: [(title: String, url: String)]? = nil, id: String) -> ToolItem {
            var input: [String: JSONValue] = ["query": .string(query)]
            if let results {
                input["results"] = .array(
                    results.map { .object(["title": .string($0.title), "url": .string($0.url)]) })
            }
            return tool(
                "WebSearch", query, .web, input: .object(input), output: "Results", status: .succeeded, ms: nil, id: id)
        }

        private static func fetch(_ url: String, id: String) -> ToolItem {
            tool(
                "WebFetch", url, .web, input: .object(["url": .string(url)]), output: "Summary", status: .succeeded,
                ms: nil, id: id)
        }

        private static func mcp(
            server: String, tool name: String, ms: Int, input: JSONValue = .object(["title": .string("Spacing")]),
            output: String = "Created", id: String
        ) -> ToolItem {
            tool(
                "mcp__\(server)__\(name)", name, .mcp, input: input, output: output, status: .succeeded, ms: ms, id: id)
        }

        private static func subagent(
            _ description: String, calls: Int, ms: Int = 14041, answer: String = "Done", id: String
        ) -> ToolItem {
            tool(
                "Task", description, .agent, input: .object(["description": .string(description)]),
                output: answer, status: .succeeded, ms: nil, id: id,
                details: .object(["totalToolUseCount": .int(Int64(calls)), "totalDurationMs": .int(Int64(ms))]))
        }

        private static func plan(id: String) -> ToolItem {
            let steps = [
                ("Read the sidebar and its model", "completed"), ("Group sessions by project", "completed"),
                ("Keep rows 2pt apart", "completed"), ("Test the sidebar", "in_progress"),
                ("Update the screenshots", "pending"),
            ]
            let todos = steps.map { JSONValue.object(["content": .string($0.0), "status": .string($0.1)]) }
            return tool(
                "TodoWrite", "", .plan, input: .object(["todos": .array(todos)]), output: "Updated", status: .succeeded,
                ms: nil, id: id)
        }
    }
#endif
