#if DEBUG
    import Foundation

    /// **The approved tool-call boards' scenes as the items the apps draw** (`design/tool-calls`, boards 1, 3, 4 and 5),
    /// for the apps' render checks. Each call carries the data the rules turn into the board's words, so a line reads
    /// what the board prints wherever a rule has an exact source: "214 lines" from the result's own count, "+4 −2" from
    /// the patch, "14 calls" from the subagent's own total, a time from the call's duration. Where the rules leave a cost
    /// empty (a search's matches, a listing's items, a web search's results, a fetch's size, a plan's steps) the call
    /// carries nothing for it and its line shows the empty slot. The content is invented.
    public enum ToolCallBoards {
        // MARK: Board 1: call lines

        /// Every kind of call (board 1, "Each kind of call"), settled, in the board's order.
        public static let kinds: [ToolItem] = [
            read("Sources/Sidebar/SidebarView.swift", lines: 214, id: "kind-read"),
            search("ProjectGroup", in: "Sources/", id: "kind-search"),
            list("Sources/Sidebar/", id: "kind-list"),
            command("swift test --filter SidebarTests", ms: 4200, id: "kind-command"),
            edit("Sources/Sidebar/SidebarView.swift", added: 4, removed: 2, id: "kind-edit"),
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
            "Sources/Sidebar/SidebarView.swift", added: 4, removed: 2, id: "interactive-edit")

        /// The two calls of board 1's "Interface size 125%" scene.
        public static let sized: [ToolItem] = [
            edit("Sources/Sidebar/SidebarView.swift", added: 4, removed: 2, id: "sized-edit"),
            command("swift test --filter SidebarTests", ms: 4200, id: "sized-command"),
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

        /// An edit of 538 lines: 412 added and 126 removed (board 3's last scene).
        public static let largeDiff = edit(
            "Sources/Sidebar/SidebarView.swift", added: 412, removed: 126, id: "large-edit")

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
            edit("Sources/Sidebar/SidebarView.swift", added: 4, removed: 2, id: "n-16"),
            command(
                "swift test --filter SidebarTests", ms: 6100, status: .failed,
                output: "SidebarTests.swift:88: error: XCTAssertEqual failed:\n(\"2\") is not equal to (\"3\") \u{2013} groups keep rows in order",
                id: "n-17"),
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

        private static func tool(
            _ name: String, _ argument: String, _ category: ToolItem.Category, input: JSONValue, output: String?,
            status: ToolStatus, ms: Int?, id: String, details: JSONValue? = nil
        ) -> ToolItem {
            ToolItem(
                toolUseID: id, name: name, argument: argument, status: status, durationMS: ms, input: input,
                output: output, isTruncated: false, category: category,
                details: details.flatMap { ToolResultDetails(payload: .object(["result_details": $0])) })
        }

        private static func read(_ path: String, lines: Int, id: String) -> ToolItem {
            tool(
                "Read", path, .read, input: .object(["file_path": .string(path)]),
                output: (1...3).map { "\($0)\t// line \($0)" }.joined(separator: "\n"), status: .succeeded, ms: nil,
                id: id,
                details: .object([
                    "file": .object(["numLines": .int(Int64(lines)), "startLine": .int(1), "totalLines": .int(Int64(lines))])
                ]))
        }

        private static func search(_ pattern: String, in folder: String, id: String) -> ToolItem {
            tool(
                "Grep", "\(pattern)  \(folder)", .search,
                input: .object(["pattern": .string(pattern), "path": .string(folder)]),
                output: "\(folder)Sidebar/SessionRow.swift:12", status: .succeeded, ms: nil, id: id)
        }

        private static func list(_ folder: String, id: String) -> ToolItem {
            tool(
                "List", folder, .list, input: .object(["path": .string(folder)]), output: "SidebarView.swift",
                status: .succeeded, ms: nil, id: id)
        }

        private static func command(
            _ text: String, ms: Int?, status: ToolStatus = .succeeded, output: String = "Build complete",
            id: String
        ) -> ToolItem {
            tool(
                "Bash", text, .command, input: .object(["command": .string(text)]),
                output: status == .unresolved || status == .denied ? nil : output, status: status, ms: ms, id: id)
        }

        private static func edit(_ path: String, added: Int, removed: Int, id: String) -> ToolItem {
            let lines =
                (0..<removed).map { "-    old line \($0)" } + (0..<added).map { "+    new line \($0)" }
            return tool(
                "Edit", path, .edit,
                input: .object([
                    "file_path": .string(path), "old_string": .string("old"), "new_string": .string("new"),
                ]), output: "The file \(path) has been updated.", status: .succeeded, ms: nil, id: id,
                details: .object([
                    "type": .string("update"),
                    "structuredPatch": .array([
                        .object([
                            "oldStart": .int(41), "oldLines": .int(Int64(removed)), "newStart": .int(41),
                            "newLines": .int(Int64(added)), "lines": .array(lines.map(JSONValue.string)),
                        ])
                    ]),
                ]))
        }

        private static func create(_ path: String, lines: Int, id: String) -> ToolItem {
            let content = (1...lines).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n"
            return tool(
                "Write", path, .edit,
                input: .object(["file_path": .string(path), "content": .string(content)]),
                output: "File created successfully at: \(path)", status: .succeeded, ms: nil, id: id,
                details: .object(["type": .string("create")]))
        }

        private static func web(_ query: String, id: String) -> ToolItem {
            tool(
                "WebSearch", query, .web, input: .object(["query": .string(query)]), output: "Results", status: .succeeded,
                ms: nil, id: id)
        }

        private static func fetch(_ url: String, id: String) -> ToolItem {
            tool(
                "WebFetch", url, .web, input: .object(["url": .string(url)]), output: "Summary", status: .succeeded,
                ms: nil, id: id)
        }

        private static func mcp(server: String, tool name: String, ms: Int, id: String) -> ToolItem {
            tool(
                "mcp__\(server)__\(name)", name, .mcp, input: .object(["title": .string("Spacing")]), output: "Created",
                status: .succeeded, ms: ms, id: id)
        }

        private static func subagent(_ description: String, calls: Int, id: String) -> ToolItem {
            tool(
                "Task", description, .agent, input: .object(["description": .string(description)]),
                output: "Done", status: .succeeded, ms: nil, id: id,
                details: .object(["totalToolUseCount": .int(Int64(calls)), "totalDurationMs": .int(14041)]))
        }

        private static func plan(id: String) -> ToolItem {
            tool(
                "TodoWrite", "", .plan, input: .object(["todos": .array([])]), output: "Updated", status: .succeeded,
                ms: nil, id: id)
        }
    }
#endif
