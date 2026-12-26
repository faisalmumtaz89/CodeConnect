import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

/// Draws the approved tool-call boards 1 to 5 from the real views, headless, dark and light, and measures what a
/// picture cannot show: line heights, the right edge the costs share, no ellipsis in any drawn string, the 2 pt focus ring
/// on a focused line, an identifier on every control. Arguments: the Inter font file, the folder the PNGs go to, and
/// `-CC_HOVER`/`-CC_FORCE` naming the interactive scene's lines (`session.tool.hover`, `session.tool.press`,
/// `session.tool.focus`).
@main struct ToolCallRender {
    static var failures: [String] = []

    @MainActor static func main() throws {
        RenderWindow.isolateTestLaunch()
        defer { RenderWindow.removeThrowawayData() }
        Theme.configureTextRendering()
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        CTFontManagerRegisterFontsForURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL, .process, nil)
        let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let model = AppModel(
            pairing: PairingStore(ephemeral: true), cache: EventCache(root: RenderWindow.appData ?? out),
            relayEnrollment: RelayEnrollment(installID: "tool-call-render"))
        for scale in [1.0, 1.25] {
            for dark in [true, false] {
                let name = dark ? "dark" : "light"
                AppearanceStore.shared.configure(
                    defaults: nil, override: .init(mode: dark ? .dark : .light, interfaceScale: scale), systemIsDark: dark)
                let scene = BoardScenes(dark: dark, model: model)
                if scale == 1.25 {
                    try scene.write(scene.lines(sized: true), width: 760, to: out, "tc-mac-\(name)-1-lines-125")
                    continue
                }
                try scene.write(scene.lines(sized: false), width: 760, to: out, "tc-mac-\(name)-1-lines")
                try scene.write(scene.opened(), width: 1240, to: out, "tc-mac-\(name)-2-opened")
                try scene.write(scene.runs(), width: 760, to: out, "tc-mac-\(name)-3-runs")
                try scene.write(try scene.conversation(settled: true), width: 840, to: out, "tc-mac-\(name)-4-settled")
                try scene.write(try scene.conversation(settled: false), width: 840, to: out, "tc-mac-\(name)-5-live")
                scene.measure()
            }
        }
        guard failures.isEmpty else {
            failures.forEach { print("FAIL \($0)") }
            exit(EXIT_FAILURE)
        }
        print("Tool call boards drawn and measured")
    }

    /// No drawn name, label or value holds an ellipsis, and every button has an identifier.
    @MainActor static func checkNames(_ scene: String, in root: NSView) {
        let found = ToolCallMeasure.problems(in: root)
        check("\(scene): no ellipsis in any name, label or value \(found.ellipses)", found.ellipses.isEmpty)
        check("\(scene): every button has an identifier (\(found.unnamed) without)", found.unnamed == 0)
    }

    static func check(_ what: String, _ ok: Bool) {
        print("\(ok ? "ok  " : "FAIL") \(what)")
        if !ok { failures.append(what) }
    }
}

// MARK: The board's frame

private struct Board<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(Theme.ui(15, .semibold)).foregroundStyle(Theme.text)
            content
        }
        .padding(.top, 28).padding(.bottom, 36).padding(.horizontal, 32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.palette.sidebar)
    }
}

private struct BoardSection<Content: View>: View {
    let label: String
    var width: CGFloat = 680
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).font(Theme.ui(12, .medium)).foregroundStyle(Theme.text3).padding(.top, 22).padding(.bottom, 8)
            VStack(alignment: .leading, spacing: 0) { content }
                .padding(.vertical, 18).padding(.horizontal, 22)
                .frame(width: width, alignment: .leading)
                .background(Theme.window, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.cardBorder))
        }
    }
}

/// A line with the label the board puts before it.
private struct Labelled<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 12) {
            Text(label).font(Theme.ui(11.5)).foregroundStyle(Theme.text3).frame(width: 120, alignment: .leading)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The rows a fold gives, drawn as the conversation table draws them.
private struct Rows: View {
    let rows: [ConversationRows.Row]
    let runOf: [String: String]
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                switch row {
                case .run(let run): GroupLine(group: run) {}
                case .window(let window): WindowLine(window: window) {}.modifier(GroupGuide())
                case .item(let item, let place):
                    if runOf[place] != nil {
                        ConversationRow(item: item, model: model, key: "board").modifier(GroupGuide())
                    } else {
                        ConversationRow(item: item, model: model, key: "board")
                    }
                }
            }
        }
    }
}

// MARK: Scenes

@MainActor private struct BoardScenes {
    let dark: Bool
    let model: AppModel
    let now = Date.now
    /// Pixels to the point in the pictures: 1, as the boards' own pictures; `TOOL_CALL_SCALE=2` for a finer comparison.
    static let pictureScale = CGFloat(Double(ProcessInfo.processInfo.environment["TOOL_CALL_SCALE"] ?? "1") ?? 1)

    private func call(_ tool: ToolItem) -> some View {
        CallLine(tool: tool, id: tool.toolUseID ?? "call")
    }

    private func rows(
        _ items: [TimelineItem], open: Bool = false, all: Bool = false, live: Bool = false
    ) -> some View {
        var folding = ConversationRows.Folding()
        let places = TimelineItem.places(items)
        var folded = folding.fold(items, places: places, turnRunning: live, latest: 5)
        if open, case .run(let run)? = folded.rows.first {
            folding.toggle(run.place)
            if all { folding.toggleAll(run.place) }
            folded = folding.fold(items, places: places, turnRunning: live, latest: 5)
        }
        return Rows(rows: folded.rows, runOf: folding.runOf, model: model)
    }

    // Board 1

    func lines(sized: Bool) -> some View {
        Board(title: "Mac \u{00B7} Call lines \u{00B7} \(dark ? "dark" : "light")") {
            if sized {
                BoardSection(label: "Interface size 125%: every size scales with the app") {
                    ForEach(ToolCallBoards.sized, id: \.toolUseID) { call($0) }
                }
            } else {
                BoardSection(label: "Each kind of call: verb, target, cost") {
                    ForEach(ToolCallBoards.kinds, id: \.toolUseID) { call($0) }
                }
                BoardSection(label: "States (a command shown in each)") {
                    ForEach(Array(ToolCallBoards.states(now: now).enumerated()), id: \.offset) { _, state in
                        Labelled(label: state.label) { call(state.tool) }
                    }
                }
                BoardSection(label: "Interactive states (pointing-hand cursor on the whole line)") {
                    ForEach(["Rest", "Hover", "Pressed", "Keyboard focus"], id: \.self) { state in
                        Labelled(label: state) {
                            var tool = ToolCallBoards.edited
                            tool.toolUseID = state == "Rest" ? "rest" : state == "Hover" ? "hover" : state == "Pressed" ? "press" : "focus"
                            return call(tool)
                        }
                    }
                }
            }
        }
        .environment(AppearanceStore.shared)
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    /// A call drawn open, as a reader left it: its raw input showing when `raw`.
    private func opened(_ tool: ToolItem, raw: Bool = false) -> some View {
        let openings = RowOpenings()
        openings.tool = true
        openings.raw = raw
        return call(tool).environment(openings)
    }

    // Board 2

    func opened() -> some View {
        Board(title: "Mac \u{00B7} Opened calls \u{00B7} \(dark ? "dark" : "light")") {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 0) {
                    BoardSection(label: "Opened: edit, create, command, read, search, web search", width: 560) {
                        ForEach(ToolCallBoards.opened, id: \.toolUseID) { opened($0) }
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    BoardSection(label: "Opened: fetch, MCP, subagent, plan, failure", width: 560) {
                        ForEach(ToolCallBoards.openedOthers, id: \.toolUseID) { opened($0) }
                    }
                    BoardSection(label: "Raw input (from Raw input \u{203A})", width: 560) {
                        opened(ToolCallBoards.openedOthers[1], raw: true)
                    }
                }
            }
        }
        .environment(AppearanceStore.shared)
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    // Board 3

    func runs() -> some View {
        Board(title: "Mac \u{00B7} Runs and edge cases \u{00B7} \(dark ? "dark" : "light")") {
            BoardSection(label: "Closed (the default); this run has a failure") { rows(ToolCallBoards.nineteen) }
            BoardSection(label: "Open: the latest 5, \u{201C}Show all 19 calls\u{201D} above") {
                rows(ToolCallBoards.nineteen, open: true)
            }
            BoardSection(label: "Open, all 19: \u{201C}Show fewer\u{201D} in the same place") {
                rows(ToolCallBoards.nineteen, open: true, all: true)
            }
            BoardSection(label: "Live: present tense, the newest call shimmers, a working timer") {
                rows(ToolCallBoards.eightCalls(now: now, live: true), open: true, live: true)
            }
            BoardSection(label: "An approval ends a run and waits between runs") {
                rows(ToolCallBoards.approvalBetween(now: now))
            }
            BoardSection(label: "Long paths keep the file name; long commands trim the end; right-to-left and other scripts") {
                ForEach(ToolCallBoards.edgeCases, id: \.toolUseID) { call($0) }
            }
            BoardSection(label: "A run of 103 calls") { rows(ToolCallBoards.hundredAndThree) }
            BoardSection(label: "A 538-line diff: inline it stops at 40 lines, then \u{201C}Show 498 more lines\u{201D}") {
                opened(ToolCallBoards.largeDiff)
            }
        }
        .environment(AppearanceStore.shared)
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    // Boards 4 and 5

    /// The conversation column itself, in a window of the board's width, drawn once its rows are measured.
    func conversation(settled: Bool) throws -> some View {
        let items = settled ? ToolCallBoards.settled : ToolCallBoards.liveConversation(now: now)
        let column = ConversationColumn(
            model: model, key: "session", tail: Tail(), latest: Latest(), metricsVersion: 0, agentsShown: true,
            isDark: dark, increasedContrast: false)
        defer { column.detach() }
        let width: CGFloat = 776
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: width, height: 1600), styleMask: .borderless, backing: .buffered,
            defer: true)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = column.scroll
        column.scroll.layoutSubtreeIfNeeded()
        column.show(
            items, drawnThrough: UInt64(items.count + 10), gap: nil,
            working: settled ? nil : WorkingLine(since: now), model: model, machines: Machines(holding: model),
            folder: nil, openSession: OpenSession { _ in }, rowMenu: RowMenu(), edit: nil)
        let table = column.scroll.documentView as! NSTableView
        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            table.layoutSubtreeIfNeeded()
        }
        func press(_ id: String) {
            table.scrollToEndOfDocument(nil)
            settle()
            guard let element = ToolCallMeasure.elements(in: table)[id] else {
                ToolCallRender.check("a control \(id) to press", false)
                return
            }
            _ = element.perform(NSSelectorFromString("accessibilityPerformPress"))
        }
        settle()
        if settled {
            press("session.group.fold.tool.n-1")
            press("session.tool.n-17")
            press("session.tool.n-16")
        }
        settle()
        // The column fits its rows: the first row only takes the room a short conversation leaves above it.
        let content = (1..<table.numberOfRows).reduce(CGFloat(0)) { $0 + table.rect(ofRow: $1).height }
        window.setContentSize(NSSize(width: width, height: ceil(content)))
        settle()
        table.scrollToEndOfDocument(nil)
        settle()
        let rep = ToolCallMeasure.snapshot(column.scroll, scale: Self.pictureScale)
        let image = NSImage(size: NSSize(width: width, height: column.scroll.bounds.height))
        image.addRepresentation(rep)
        ToolCallRender.checkNames("conversation \(settled ? "4" : "5")", in: table)
        let title = "Mac \u{00B7} Example, \(settled ? "settled (22 calls, an edit and a failure opened)" : "live (8 calls)") \u{00B7} \(dark ? "dark" : "light")"
        return Board(title: title) {
            Image(nsImage: image).padding(.top, 22)
        }
        .padding(.horizontal, 0)
        .environment(AppearanceStore.shared)
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    // MARK: Output

    func write<V: View>(_ view: V, width: CGFloat, to folder: URL, _ name: String) throws {
        let host = NSHostingView(rootView: ThemeRoot(content: view.environment(model)))
        let height = NSHostingController(rootView: ThemeRoot(content: view.environment(model)))
            .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        host.frame = CGRect(x: 0, y: 0, width: width, height: ceil(height))
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        let rep = ToolCallMeasure.snapshot(host, scale: Self.pictureScale)
        try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("\(name).png"))
        ToolCallRender.checkNames(name, in: host)
        print("wrote \(name).png \(Int(width))x\(Int(height))")
    }

    // MARK: Measures a picture cannot show

    func measure() {
        let wide = 760.0
        let scale = AppearanceStore.shared.interfaceScale
        for tool in ToolCallBoards.kinds + ToolCallBoards.states(now: now).map(\.tool) {
            let host = NSHostingView(rootView: ThemeRoot(content: CallLine(tool: tool, id: "m").frame(width: wide).environment(model)))
            let height = host.fittingSize.height
            ToolCallRender.check("\(ToolLine(tool).verb) line is \(24 * scale) pt tall (\(height))", abs(height - 24 * scale) < 0.51)
        }
        // The costs of the first board's kinds stand on one right edge.
        let kinds = ToolCallBoards.kinds.filter { ToolLine($0).cost != nil }
        let edges = kinds.map { tool -> CGFloat in
            let host = NSHostingView(rootView: ThemeRoot(content: CallLine(tool: tool, id: "e").frame(width: wide).environment(model)))
            host.frame = CGRect(x: 0, y: 0, width: wide, height: host.fittingSize.height)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let rep = ToolCallMeasure.snapshot(host)
            return ToolCallMeasure.rightmostInk(rep, from: wide - 40)
        }
        let spread = (edges.max() ?? 0) - (edges.min() ?? 0)
        ToolCallRender.check("costs share one right edge, spread \(spread) pt over \(edges.count) lines", spread <= 1.5)
        // A focused line draws a 2 pt ring in the link colour.
        var focused = ToolCallBoards.edited
        focused.toolUseID = "focus"
        let host = NSHostingView(rootView: ThemeRoot(content: CallLine(tool: focused, id: "focus").frame(width: wide).environment(model)))
        host.frame = CGRect(x: 0, y: 0, width: wide, height: host.fittingSize.height)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let rep = ToolCallMeasure.snapshot(host)
        let ring = NSColor(ToolCallTokens.link.color(isDark: dark)).usingColorSpace(.sRGB)!
        let mid = rep.pixelsHigh / 2
        let probe = (0..<4).map { rep.colorAt(x: $0, y: mid)?.usingColorSpace(.sRGB) }
        let inked = probe.map { color in color.map { abs($0.redComponent - ring.redComponent) + abs($0.blueComponent - ring.blueComponent) < 0.12 } ?? false }
        ToolCallRender.check("a forced-focus line draws a 2 pt ring (edge pixels \(inked))", inked[0] && inked[1] && !inked[3])
        measureOverflowingLine(wide: wide)
        measureLinesPastTheFirstForty(wide: wide)
        measureRunningLabel(wide: wide)
        measureLongRunningCommand(wide: wide)
    }

    /// A run at work on a command longer than its line keeps the line's width, so its sentence and its time stay on it.
    private func measureLongRunningCommand(wide: CGFloat) {
        var items = ToolCallBoards.eightCalls(now: now, live: true)
        let last = items.removeLast()
        guard case .tool(var build) = last.content else { return ToolCallRender.check("the eighth call is a tool's", false) }
        build.argument = String(repeating: "swift build ", count: 40)
        items.append(TimelineItem(id: last.id, seq: last.seq, date: last.date, content: .tool(build)))
        let line = NSHostingController(rootView: ThemeRoot(content: rows(items, live: true)))
        let width = line.sizeThatFits(in: CGSize(width: wide, height: 100)).width
        ToolCallRender.check("a run at work on a long command is no wider than its line (\(width) of \(wide) pt)", width <= wide)
    }

    /// What VoiceOver reads for a running line names its time so far as of the reading: read again 2 s later, with nothing
    /// about the call changed, it names a time at least a second later.
    private func measureRunningLabel(wide: CGFloat) {
        let running = ToolCallBoards.states(now: Date()).first { $0.label == "Running" }!.tool
        let host = NSHostingView(rootView: ThemeRoot(content: CallLine(tool: running, id: "running").frame(width: wide).environment(model)))
        host.frame = CGRect(x: 0, y: 0, width: wide, height: host.fittingSize.height)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        func label() -> String {
            ToolCallMeasure.elements(in: host)["session.tool.running"]
                .flatMap { ToolCallMeasure.attribute($0, "accessibilityLabel") as? String } ?? "no label"
        }
        /// The seconds a running line's label names, "4 seconds so far"; nil for any other label.
        func seconds(_ label: String) -> Int? {
            label.firstMatch(of: #/, (\d+) seconds? so far$/#).flatMap { Int($0.1) }
        }
        let first = label()
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let later = label()
        let counted = seconds(first).flatMap { before in seconds(later).map { $0 >= before + 1 } } ?? false
        ToolCallRender.check("a running line's label names the time it is read at (\(first), then \(later))", counted)
    }

    /// The failed command `output` opened in a box `wide` points wide, drawn with all its lines when `all`.
    private func openedFailure(output: String, all: Bool, wide: CGFloat) -> NSBitmapImageRep {
        var failure = ToolCallBoards.openedOthers[4]
        failure.toolUseID = "overflow"
        failure.output = output
        let openings = RowOpenings()
        openings.tool = true
        openings.allLines = all
        let view = ThemeRoot(content: CallLine(tool: failure, id: "overflow").environment(openings).environment(model))
        let host = NSHostingView(rootView: view)
        let height = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: wide, height: .greatestFiniteMagnitude)).height
        host.frame = CGRect(x: 0, y: 0, width: wide, height: ceil(height))
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        return ToolCallMeasure.snapshot(host)
    }

    /// A detail line longer than the box fades out at its end and draws no ellipsis: the line is one word, then blanks past
    /// the box's end, so anything drawn right of the word is the mark of a cut line.
    private func measureOverflowingLine(wide: CGFloat) {
        let rep = openedFailure(output: "start" + String(repeating: " ", count: 200) + "end", all: false, wide: wide)
        let size = Theme.size(1)
        let edge = Int(wide - 12 * size)
        var inked = 0
        for y in Int(36 * size + 1)..<Int(53 * size - 1) {
            for x in Int(70 * size)..<edge where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { inked += 1 }
        }
        ToolCallRender.check("an overflowing detail line fades out and ends in no ellipsis (\(inked) inked pixels right of the line's one word)", inked == 0)
    }

    /// The lines past the first 40 are cut at the box's edge and faded there as the first 40 are: nothing is drawn past
    /// the edge, and the last 12 pt before it keep under 0.6 of the text's strength (the fade leaves at most half there).
    private func measureLinesPastTheFirstForty(wide: CGFloat) {
        let line = String(repeating: "wide output ", count: 80)
        let rep = openedFailure(output: Array(repeating: line, count: 45).joined(separator: "\n"), all: true, wide: wide)
        let size = Theme.size(1)
        let edge = Int(wide - 12 * size)
        var past = 0, end: CGFloat = 0
        for y in Int((36 + 44 * 17) * size + 1)..<Int((36 + 45 * 17) * size - 1) {
            for x in edge..<Int(wide - 2 * size) where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 { past += 1 }
            for x in (edge - Int(12 * size))..<edge { end = max(end, rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) }
        }
        ToolCallRender.check("the 45th line is cut at the box's edge and fades (\(past) pixels past it, strength \(end) at its end)", past == 0 && end < 0.6)
    }
}
