#if DEBUG
    import CodeConnectKit
    import SwiftUI

    /// **The approved tool-call boards, drawn by the product's own views** (`design/tool-calls`, boards 1 to 5, and
    /// board 3's full-screen sheet as `sheet`), for the render harness: `CC_TOOL_BOARD=<board>-<dark|light>` boots the app into one board instead of the product,
    /// `CC_TOOL_BOARD_PAGE=<n>` shows its n-th screenful from the top, and `-CC_REDUCE_MOTION` stills its moving marks. The
    /// product is dark; the light boards draw the same views in the light tokens on the board's own white ground. The
    /// board's prose rows and its band are the scene's own, small stand-ins: the conversation's rows are not under test.
    struct ToolCallBoardScreen: View {
        enum Board: String { case lines, opened, groups, sheet, settled, live }

        let board: Board
        let dark: Bool
        let page: Int
        private let now = Date.now

        init(board: Board, dark: Bool, page: Int = 0) {
            self.board = board
            self.dark = dark
            self.page = page
        }

        /// The board named by the launch environment, or nil when the app is not asked to draw one.
        init?() {
            let environment = ProcessInfo.processInfo.environment
            guard let name = environment["CC_TOOL_BOARD"] else { return nil }
            let parts = name.split(separator: "-")
            guard parts.count == 2, let board = Board(rawValue: String(parts[0])) else { return nil }
            self.board = board
            dark = parts[1] == "dark"
            page = environment["CC_TOOL_BOARD_PAGE"].flatMap(Int.init) ?? 0
        }

        private var ink: (t1: Color, t2: Color, t3: Color) {
            (
                ToolCallTokens.iphoneText1.color(isDark: dark), ToolCallTokens.iphoneText2.color(isDark: dark),
                ToolCallTokens.iphoneText3.color(isDark: dark)
            )
        }

        var body: some View {
            GeometryReader { screen in
                content
                    .frame(width: screen.size.width, alignment: .topLeading)
                    .fixedSize(horizontal: false, vertical: true)
                    .offset(y: -CGFloat(page) * screen.size.height)
                    .frame(
                        width: screen.size.width, height: screen.size.height,
                        alignment: board == .sheet ? .bottomLeading : .topLeading)
                    .clipped()
            }
            .background((dark ? Color.black : Color.white).ignoresSafeArea())
            .environment(\.colorScheme, dark ? .dark : .light)
            .preferredColorScheme(dark ? .dark : .light)
            .accessibilityIdentifier("tool-board")
        }

        @ViewBuilder private var content: some View {
            VStack(alignment: .leading, spacing: 0) {
                switch board {
                case .lines: lines
                case .opened: opened
                case .groups: groups
                case .sheet: largeDiff
                case .settled: conversation(ToolCallBoards.settled, open: ["tool.n-16", "tool.n-17"], settled: true)
                case .live: conversation(ToolCallBoards.liveConversation(now: now), open: [], settled: false)
                }
            }
            .padding(.horizontal, 16)
        }

        // MARK: Boards

        private func section(_ label: String, @ViewBuilder _ rows: () -> some View) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                Text(label).font(.system(size: 13)).foregroundStyle(ink.t3).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 18).padding(.bottom, 4).padding(.horizontal, 4)
                rows()
            }
        }

        private func call(_ tool: ToolItem, open: Bool = false) -> some View {
            CallLine(tool: tool, id: tool.toolUseID ?? "call").environment(\.callOpening, CallOpening(isOpen: open))
        }

        private var lines: some View {
            VStack(alignment: .leading, spacing: 0) {
                section("Each kind of call") { ForEach(ToolCallBoards.kinds, id: \.toolUseID) { call($0) } }
                section("States: running, done, failed, interrupted, denied, no result") {
                    ForEach(ToolCallBoards.states(now: now), id: \.label) { call($0.tool) }
                }
                section("Pressed") {
                    call(ToolCallBoards.edited)
                        .background(
                            ToolCallTokens.pressed.color(isDark: dark), in: RoundedRectangle(cornerRadius: 10))
                }
                section("Reduce Motion: a still half ring, no shimmer") { call(ToolCallBoards.states(now: now)[0].tool) }
                section("VoiceOver reads each line once, with its state") {
                    let states = ToolCallBoards.states(now: now)
                    ForEach(
                        [
                            spoken(ToolLine(states[2].tool), opens: true),
                            spoken(ToolLine(ToolCallBoards.edited), opens: true),
                            spoken(ToolLine(states[0].tool), opens: false), groupSpoken,
                        ], id: \.self
                    ) { text in
                        Text("\u{201C}\(text)\u{201D}").font(.system(size: 14)).foregroundStyle(ink.t2).padding(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }

        private var opened: some View {
            var raw = ToolCallBoards.openedOthers[1]
            raw.toolUseID = "opened-mcp-raw"
            return VStack(alignment: .leading, spacing: 0) {
                section("Opened: an edit, a created file, a command, a read, a search and a web search") {
                    ForEach(ToolCallBoards.opened, id: \.toolUseID) { call($0, open: true) }
                }
                section("Opened: a fetch, an MCP call, a subagent, a plan and a failed command") {
                    ForEach(ToolCallBoards.openedOthers, id: \.toolUseID) { call($0, open: true) }
                }
                section("Raw input, from Raw input \u{203A}") { call(raw, open: true) }
            }
        }

        /// A 538-line diff opened: its first 40 lines and \u{201C}Show 498 more lines\u{201D}, which opens the sheet.
        private var largeDiff: some View {
            section("A 538-line diff: inline it stops at 40 lines, then \u{201C}Show 498 more lines\u{201D}") {
                call(ToolCallBoards.largeDiff, open: true)
            }
        }

        private func spoken(_ line: ToolLine, opens: Bool) -> String {
            let words = line.spoken(now: now)
            return opens ? "\(words). \(SessionWords.disclosure(open: false))." : "\(words)."
        }

        private var groupSpoken: String {
            var folding = ConversationRows.Folding()
            let folded = folding.fold(
                ToolCallBoards.nineteen, places: TimelineItem.places(ToolCallBoards.nineteen), latest: 5)
            guard case .run(let run)? = folded.rows.first else { return "" }
            return "\(run.spoken). \(SessionWords.disclosure(open: false))."
        }

        private var groups: some View {
            VStack(alignment: .leading, spacing: 0) {
                section("Closed (the default); this group has a failure") { rows(ToolCallBoards.nineteen) }
                section("Open: the latest 5, \u{201C}Show all 19 calls\u{201D} above") {
                    rows(ToolCallBoards.nineteen, opening: true)
                }
                section("Open, all 19: \u{201C}Show fewer\u{201D} in the same place") {
                    rows(ToolCallBoards.nineteen, opening: true, all: true)
                }
                section("Live: present tense, the newest call shimmers, a working timer") {
                    rows(ToolCallBoards.eightCalls(now: now, live: true), opening: true, live: true)
                }
                section("An approval ends a group and waits between groups") { rows(ToolCallBoards.approvalBetween(now: now)) }
                section("Long paths keep the file name; long commands trim the end; right-to-left and other scripts") {
                    ForEach(ToolCallBoards.edgeCases, id: \.toolUseID) { call($0) }
                }
                section("A group of 103 calls") { rows(ToolCallBoards.hundredAndThree) }
                largeDiff
            }
        }

        private func conversation(_ items: [TimelineItem], open calls: Set<String>, settled: Bool) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                rows(items, opening: settled, openCalls: calls, live: !settled).padding(.top, 70)
            }
        }

        // MARK: Rows

        /// `items` folded as the list folds them; `opening`: the runs of more than five calls are open, `all`: they list
        /// every call.
        private func rows(
            _ items: [TimelineItem], opening: Bool = false, all: Bool = false, openCalls: Set<String> = [],
            live: Bool = false
        ) -> some View {
            var folding = ConversationRows.Folding()
            let places = TimelineItem.places(items)
            var folded = folding.fold(items, places: places, turnRunning: live, latest: PhoneRows.latestCalls)
            if opening {
                for case .run(let run) in folded.rows where run.calls > PhoneRows.latestCalls {
                    folding.toggle(run.place)
                    if all { folding.toggleAll(run.place) }
                }
                folded = folding.fold(items, places: places, turnRunning: live, latest: PhoneRows.latestCalls)
            }
            return BoardRows(rows: folded.rows, openCalls: openCalls, dark: dark)
        }
    }

    /// The rows of a board: groups, window rows and calls as the list draws them, prose as the board's own stand-ins.
    private struct BoardRows: View {
        let rows: [ConversationRows.Row]
        let openCalls: Set<String>
        let dark: Bool

        private var inOpenRun: Set<String> {
            Set(rows.flatMap { row -> [String] in
                if case .run(let run) = row, run.isOpen { return run.memberPlaces }
                return []
            })
        }

        var body: some View {
            let ink = ToolCallTokens.iphoneText1.color(isDark: dark)
            let grouped = inOpenRun
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    switch row {
                    case .run(let run): GroupLine(group: run) {}
                    case .window(let window): WindowLine(window: window) {}.modifier(GroupGuide(applies: true))
                    case .item(let item, let place):
                        switch item.content {
                        case .tool(let tool):
                            CallLine(tool: tool, id: item.id)
                                .environment(\.callOpening, CallOpening(isOpen: openCalls.contains(place)))
                                .modifier(GroupGuide(applies: grouped.contains(place)))
                        case .userMessage(let text, _):
                            Text(text).font(.system(size: 15)).foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
                                .padding(14)
                                .background(
                                    ToolCallTokens.detailGround.color(isDark: dark), in: RoundedRectangle(cornerRadius: 18)
                                )
                                .frame(maxWidth: .infinity, alignment: .trailing).padding(.vertical, 8)
                        case .agentMessage(let text, _):
                            Text(text).font(.system(size: 15)).foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
                                .padding(.vertical, 12)
                        case .approval(let approval):
                            ApprovalRow(
                                approval: approval, risk: .medium, agent: .claude,
                                answering: ApprovalRow.Answering(blockedReason: nil, failure: nil, allowForSession: true, send: { _ in })
                            ) {}
                        case .notice:
                            EmptyView()
                        }
                    }
                }
            }
        }
    }
#endif
