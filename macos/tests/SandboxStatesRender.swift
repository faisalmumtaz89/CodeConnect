// Run against a Debug build of the Mac app: a session in a sandbox that is paused, at its provider's cap or has its agent's
// sign-in refused (boards C10, C13, C14), in the list, in its pane, over its reply box, in its Changes and Terminal, and as the Remove card;
// and one starting in a sandbox, moved to one, coming home, and paused when the app opens again (C5, C9, C11, C10),
// drawn offstage to PNGs (2 pixels to the point) that are compared with the boards.
import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

/// The list in a window of its own.
struct StatesList: View {
    let machines: Machines
    let menu = RowMenu()
    @State private var layout = ListLayout()
    @State private var filter: FleetFilter?
    @State var opened: String? = "load-test"

    var body: some View {
        HStack(spacing: 0) {
            FleetList(
                layout: $layout, filter: $filter, opened: $opened, newRun: {}, newSessionIn: { _, _ in }, addComputer: {},
                openSettings: {})
                .frame(width: FleetList.width + 1)
            Theme.window
        }
        .environment(machines)
        .environment(Setup(installer: nil, pairing: machines.pairing))
        .environment(menu)
        .rowMenuHost(menu)
        .confirmationHost()
        .background(Theme.sidebar)
    }
}

/// The session's pane: its header, its conversation and its reply box.
struct StatesPane: View {
    let machines: Machines
    let row: FleetRow
    var changesOpen = false
    let menu = RowMenu()
    var body: some View {
        Group {
            if let model = machines.screenModel(forSession: row.id) {
                SessionPane(row: row, model: model, changesOpen: .constant(changesOpen))
            }
        }
        .background(Theme.window)
        .environment(machines)
        .environment(Setup(installer: nil, pairing: machines.pairing))
        .environment(menu)
        .rowMenuHost(menu)
        .confirmationHost()
    }
}

/// What stands over the reply box, in the width of the conversation's column.
struct StatesBand: View {
    let machines: Machines
    let row: FleetRow
    var body: some View {
        SandboxStandingBand(row: row, panelOpen: false)
            .frame(width: 696)
            .padding(.vertical, 20)
            .background(Theme.window)
            .environment(machines)
            .environment(Setup(installer: nil, pairing: machines.pairing))
            .environment(RowMenu())
            .confirmationHost()
    }
}

@main
struct SandboxStatesRender {
    @MainActor static func snapshot<V: View>(_ view: V, size: CGSize, wait: Double) -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        let size = size.height == 0 ? CGSize(width: size.width, height: host.fittingSize.height.rounded(.up)) : size
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: wait))
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    @MainActor static func write(_ bitmap: NSBitmapImageRep, _ name: String, in out: URL) throws {
        try bitmap.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name + ".png"))
    }

    /// The home computer, paired and live, listing a session in E2B whose sandbox this device holds a link to, standing as
    /// `standing` says; with `asks`, its turn there asked at that time to run a command and waits on the card.
    @MainActor static func machines(
        paused: Bool = false, waking: Bool = false, atCap: Bool = false, quietAt: Date? = nil, signIn: SandboxSignInState? = nil,
        homeOffline: Bool = false, asks: Date? = nil
    ) throws -> Machines {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "lumen.tail1234.ts.net", port: 8787, credential: .token("t"), useTLS: false))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sandbox-states-\(UUID().uuidString)")
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root), settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let home = machines.models[0]
        pairing.noteMachine(name: "lumen5090", os: "linux", daemonID: "lumen", id: try XCTUnwrapID(home.machineID))
        if !homeOffline {
            home.connection.simulateConnectedForTesting()
            home.connection.simulateCapabilitiesForTesting(
                Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]),
                minor: Wire.sandboxStartMinor)
        }
        func session(_ id: String, _ title: String, place: String?, branch: String = "main") throws -> SessionSummary {
            let placed = place.map { #","place":{"at":"\#($0)","here":false}"# } ?? ""
            return try JSONDecoder().decode(SessionSummary.self, from: Data("""
                {"session_uid":"\(id)","session_id":"\(id)","cwd":"/work/local-ai","project_label":"local-ai","title":"\(title)",
                 "lifecycle":"live","link":"attached","last_seq":4,"created_at":"2026-12-14T10:00:00Z",
                 "updated_at":"2026-12-14T10:00:00Z","blocked_on":[],"agent":"claude","git_branch":"\(branch)"\(placed)}
                """.utf8))
        }
        home.connection.injectForTesting(.sessions([
            try session("retry", "Retry the router on 5xx", place: nil),
            try session("load-test", "Load-test the router", place: "E2B", branch: "router-load-test"),
            try session("fuzz", "Fuzz the request parser", place: nil),
        ]))
        // Each with the turn it had: home's own, and the one in E2B as its sandbox wrote it before its link went down.
        for id in ["retry", "fuzz"] {
            for event in try conversation(id).prefix(4) { home.connection.injectForTesting(event) }
        }
        let held = try XCTUnwrapModel(machines.holdSandbox(session: "load-test"))
        held.connection.simulateConnectedForTesting()
        held.connection.injectForTesting(.sessions([
            try inSandbox("load-test", place: #"{"at":"E2B","here":true}"#, mode: asks == nil ? "bypassPermissions" : "default")
        ]))
        for event in try asks.map({ try asking("load-test", at: $0) }) ?? conversation("load-test") {
            held.connection.injectForTesting(event)
        }
        held.connection.simulateDisconnectForTesting()
        held.connection.simulateSandboxForTesting(paused: paused, waking: waking, atCap: atCap, quietAt: quietAt, signIn: signIn)
        return machines
    }

    /// The home computer listing a session this device is starting in E2B, its start at the sign-in `signIn`.
    @MainActor static func starting(signIn: SandboxSignInState) throws -> Machines {
        let machines = try machines()
        machines.dropSandbox(session: "load-test")
        let listed = try JSONDecoder().decode(SessionSummary.self, from: Data("""
            {"session_uid":"load-test","session_id":"load-test","cwd":"/work/local-ai","project_label":"local-ai",
             "title":"Load-test the router","lifecycle":"starting","link":"attached","last_seq":0,
             "created_at":"2026-12-15T13:31:00Z","updated_at":"2026-12-15T13:31:00Z","blocked_on":[],"agent":"claude",
             "place":{"at":"E2B","here":true,"moving":"out","move_id":"m-start","epoch":0,"going_to":"E2B"}}
            """.utf8))
        machines.models[0].connection.injectForTesting(.sessions([listed]))
        machines.starts = [
            .fixture(step: .signingIn, signIn: signIn, took: [.making: 1.6, .configuring: 2.4], session: "load-test")
        ]
        return machines
    }

    static func XCTUnwrapID(_ id: String?) throws -> String {
        guard let id else { throw CocoaError(.fileReadUnknown) }
        return id
    }

    static func XCTUnwrapModel(_ model: AppModel?) throws -> AppModel {
        guard let model else { throw CocoaError(.fileReadUnknown) }
        return model
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let products = URL(fileURLWithPath: CommandLine.arguments[1])
        let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        CTFontManagerRegisterFontsForURL(
            products.appendingPathComponent("CodeConnect.app/Contents/Resources/InterVariable.ttf") as CFURL, .process, nil)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        UserDefaults.standard.set(true, forKey: "CC_FIXTURE_SANDBOXES")
        // As the app's own renders do: a running title's band held mid-sweep, as the board draws it.
        UserDefaults.standard.set("sandbox-states", forKey: "CC_RENDER_WINDOW")
        var failures: [String] = []
        let listSize = CGSize(width: 260, height: 360)
        let signIn = SandboxSignInState(agent: "claude", step: .expired, message: "The sign-in was refused (401).")
        let quiet = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 17, minute: 2))!

        func row(_ machines: Machines) throws -> FleetRow {
            try XCTUnwrapRow(machines.fleet.first { $0.id == "load-test" })
        }

        // The list: the place word, the age's place, the mark.
        let runs = try machines()
        let plain = snapshot(StatesList(machines: runs), size: listSize, wait: 1)
        try write(plain, "list-running", in: out)
        let paused = snapshot(StatesList(machines: try machines(paused: true, quietAt: quiet)), size: listSize, wait: 1)
        try write(paused, "list-paused", in: out)
        try write(snapshot(StatesList(machines: try machines(paused: true, waking: true)), size: listSize, wait: 1), "list-waking", in: out)
        let cap = snapshot(StatesList(machines: try machines(paused: true, atCap: true)), size: listSize, wait: 1)
        try write(cap, "list-cap", in: out)
        let refused = snapshot(StatesList(machines: try machines(paused: true, signIn: signIn)), size: listSize, wait: 1)
        try write(refused, "list-sign-in", in: out)

        // A paused sandbox is not offline: its row and its header read alike whether its link is down, as it is while
        // the sandbox is paused, or up.
        let pausedUp = try machines(paused: true, quietAt: quiet)
        pausedUp.sandboxes.first?.connection.simulateConnectedForTesting()
        let pausedLinked = snapshot(StatesList(machines: pausedUp), size: listSize, wait: 1)
        let paneSize = CGSize(width: 760, height: 520)
        let pausedPaneMachines = try machines(paused: true, quietAt: quiet)
        let pausedPane = snapshot(StatesPane(machines: pausedPaneMachines, row: try row(pausedPaneMachines)), size: paneSize, wait: 1)
        try write(pausedPane, "pane-paused", in: out)
        let pausedPaneLinked = snapshot(StatesPane(machines: pausedUp, row: try row(pausedUp)), size: paneSize, wait: 1)
        // A card that waited an hour, after which ccd's quiet rule let the sandbox pause, four minutes ago: its link closed,
        // nothing known of its daemon, as a pause leaves it.
        let pausedAt = Date.now.addingTimeInterval(-4 * 60)
        let carded = try machines(paused: true, quietAt: pausedAt, asks: pausedAt.addingTimeInterval(-65 * 60))
        try XCTUnwrapModel(carded.sandboxes.first).connection.setPhaseForTesting(.idle)
        try write(
            snapshot(StatesPane(machines: carded, row: try row(carded)), size: CGSize(width: 760, height: 620), wait: 1),
            "pane-paused-card", in: out)

        // Over the reply box.
        let quietMachines = try machines(paused: true, quietAt: quiet)
        let quietBand = snapshot(StatesBand(machines: quietMachines, row: try row(quietMachines)), size: CGSize(width: 696, height: 0), wait: 1)
        try write(quietBand, "band-paused", in: out)
        let capMachines = try machines(paused: true, atCap: true)
        let capBand = snapshot(StatesBand(machines: capMachines, row: try row(capMachines)), size: CGSize(width: 696, height: 0), wait: 1)
        try write(capBand, "band-cap", in: out)
        let signMachines = try machines(paused: true, signIn: signIn)
        let signBand = snapshot(StatesBand(machines: signMachines, row: try row(signMachines)), size: CGSize(width: 696, height: 0), wait: 1)
        try write(signBand, "band-sign-in", in: out)
        let awayMachines = try machines(paused: true, atCap: true, homeOffline: true)
        let awayBand = snapshot(StatesBand(machines: awayMachines, row: try row(awayMachines)), size: CGSize(width: 696, height: 0), wait: 1)
        try write(awayBand, "band-cap-home-away", in: out)
        // Sign In Again under way: the sign-in step, with its code pasted.
        let again = try machines(paused: true, signIn: signIn)
        let record = SandboxRecord(provider: .e2b, id: "s", size: SandboxSize(), sessionID: "load-test", home: "lumen5090", secret: "x")
        let waiting = SandboxSignInState(
            agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/oauth/authorize?x=1")!, needsCode: true)
        again.flows["load-test"] = .fixture(step: .signingIn, signIn: waiting, job: .signInAgain(record))
        UserDefaults.standard.set("q7N2xR8fLm4k93TwZp6Hc2#c41e9a", forKey: "CC_SANDBOX_CODE")
        let againBand = snapshot(StatesBand(machines: again, row: try row(again)), size: CGSize(width: 696, height: 0), wait: 1)
        try write(againBand, "band-sign-in-again", in: out)
        UserDefaults.standard.removeObject(forKey: "CC_SANDBOX_CODE")

        // A start this device makes, on its session's own page: its steps and the sign-in.
        let startPane = CGSize(width: 760, height: 560)
        let startingMachines = try starting(signIn: waiting)
        let startStep = snapshot(StatesPane(machines: startingMachines, row: try row(startingMachines)), size: startPane, wait: 1)
        try write(startStep, "pane-start-sign-in", in: out)
        // The same start with its sign-in refused: only the step on the page tells the two apart.
        let refusedStart = try starting(signIn: signIn)
        let startRefused = snapshot(StatesPane(machines: refusedStart, row: try row(refusedStart)), size: startPane, wait: 1)

        let running = try machines()
        let none = snapshot(StatesBand(machines: running, row: try row(running)), size: CGSize(width: 696, height: 40), wait: 1)

        // Waking, and at the cap with Resume off; the panels hold the one Resume while they are open.
        let wakingMachines = try machines(paused: true, waking: true, quietAt: quiet)
        let wakingBand = snapshot(StatesBand(machines: wakingMachines, row: try row(wakingMachines)), size: CGSize(width: 696, height: 0), wait: 1)
        try write(wakingBand, "band-waking", in: out)
        let panelSize = CGSize(width: 1100, height: 620)
        let changes = snapshot(
            StatesPane(machines: pausedPaneMachines, row: try row(pausedPaneMachines), changesOpen: true), size: panelSize, wait: 1)
        try write(changes, "pane-paused-changes", in: out)
        let session = try row(pausedPaneMachines).summary.sessionUID
        Shells.shared.toggle(session)
        let terminal = snapshot(
            StatesPane(machines: pausedPaneMachines, row: try row(pausedPaneMachines), changesOpen: true), size: panelSize, wait: 1)
        try write(terminal, "pane-paused-terminal", in: out)
        Shells.shared.toggle(session)

        // The Remove card, and a start's that another device began.
        func ask(_ words: AskWords) -> some View {
            ConfirmationCard(
                confirmation: Confirmation(words, cancelID: "remove.cancel", confirmID: "remove.confirm") {},
                typed: .constant(""), answer: { _ in }
            )
            .padding(40)
            .background(Theme.window)
        }
        let remove = snapshot(ask(runs.removeAsk(for: try row(runs)).words), size: CGSize(width: 480, height: 0), wait: 0.5)
        try write(remove, "remove-card", in: out)
        let removeStart = snapshot(
            ask(SandboxMoveWords.removeStartAsk(title: "Load-test the router", agent: "Claude", place: "E2B")),
            size: CGSize(width: 480, height: 0), wait: 0.5)
        try write(removeStart, "remove-card-start", in: out)

        // Each state reads differently, and a session that is running draws nothing over its reply box.
        let box = (x: 0, y: 0, width: 1400, height: 400)
        if !differs(startStep, startRefused, in: (x: 0, y: 0, width: 1520, height: 1120)) {
            failures.append("a start's steps do not show on its session's page")
        }
        if !differs(plain, paused, in: (x: 0, y: 0, width: 1040, height: 1200)) { failures.append("a paused row reads as a running one") }
        if !differs(paused, cap, in: (x: 0, y: 0, width: 1040, height: 1200)) { failures.append("a row at the cap reads as a paused one") }
        if !differs(cap, refused, in: (x: 0, y: 0, width: 1040, height: 1200)) { failures.append("a refused sign-in reads as the cap") }
        if !differs(capBand, signBand, in: box) { failures.append("the cap and the sign-in say the same") }
        if !differs(quietBand, none, in: box) { failures.append("a quiet pause is not said") }
        if !differs(capBand, awayBand, in: box) { failures.append("home away does not dim the way home") }
        if !differs(signBand, againBand, in: box) { failures.append("Sign In Again does not show the sign-in step") }
        // The sign-in step stands under the title's words, not past them.
        if let (title, step) = wordColumns(againBand) {
            if abs(title - step) > 1 { failures.append("the sign-in step starts at \(step / 2) pt, its title's words at \(title / 2) pt") }
        } else {
            failures.append("the Sign In Again band draws no title with a line under it")
        }
        if !differs(quietBand, wakingBand, in: box) { failures.append("a waking sandbox reads as a paused one") }
        if !differs(changes, terminal, in: (x: 1000, y: 0, width: 1200, height: 1240)) { failures.append("the terminal does not say it is paused") }
        if !differs(remove, removeStart, in: (x: 0, y: 0, width: 960, height: 800)) { failures.append("a start's Remove card reads as a session's") }
        // What resuming costs stands under the pause's words, past its mark.
        for (name, render) in [("the quiet pause", quietBand), ("the waking band", wakingBand)] {
            if let (title, cost) = wordColumns(render) {
                if abs(title - cost) > 1 { failures.append("\(name)'s cost starts at \(cost / 2) pt, its words at \(title / 2) pt") }
            } else {
                failures.append("\(name) draws no words with its cost under them")
            }
        }
        // A computer's header shows its mark, as its row does: a Mac's screen, a Linux server's racks.
        func header(_ os: String) -> NSBitmapImageRep {
            snapshot(
                PlaceLine(project: "local-ai", branch: "main", computer: "lumen5090", os: os)
                    .padding(.leading, 20).frame(width: 400, height: 24, alignment: .leading).background(Theme.window),
                size: CGSize(width: 400, height: 24), wait: 0.3)
        }
        if !differs(header("linux"), header("macos"), in: (x: 0, y: 0, width: 800, height: 48)) {
            failures.append("a computer's header draws no mark")
        }
        // The · before a session's place stands as far from the words before it as from the place's mark after it, in its
        // row and its header, within the 2 pixels the marks' own drawings leave.
        for (name, render, rows) in [
            ("a computer's row", paused, 308..<336), ("a sandbox's row", paused, 404..<432),
            ("a computer's header", header("linux"), 0..<48), ("a sandbox's header", header("sandbox"), 0..<48),
        ] {
            guard let gaps = dotGaps(render, rows: rows, columns: 36..<700) else {
                failures.append("\(name) has no ·")
                continue
            }
            if abs(gaps.before - gaps.after) > 2 {
                failures.append("\(name)'s · stands \(gaps.before) px after the words before it, \(gaps.after) px before its place")
            }
        }
        // Every · on a place line is the line's one separator, drawn alike: a paused sandbox's row and header, where its
        // state follows its place (A1).
        for (name, render, rows) in [("a paused sandbox's row", paused, 308..<336), ("a paused sandbox's header", pausedPane, 56..<82)] {
            let found = dots(render, rows: rows, columns: 36..<1400)
            guard found.count == 2 else {
                failures.append("\(name) draws \(found.count) ·, not one before its place and one before its state")
                continue
            }
            let (first, second) = (found[0], found[1])
            if abs(first.before - second.before) > 2 || abs(first.after - second.after) > 2 || abs(first.ink - second.ink) > 0.02 {
                failures.append("\(name) draws its two · unlike: \(first) and \(second)")
            }
        }
        if differs(paused, pausedLinked, in: (x: 0, y: 0, width: 1040, height: 1200)) { failures.append("a paused row reads offline") }
        if differs(pausedPane, pausedPaneLinked, in: (x: 0, y: 0, width: 1520, height: 140)) {
            failures.append("a paused header reads offline")
        }
        failures += try handovers(in: out)
        if !failures.isEmpty {
            for failure in failures { print(failure) }
            exit(EXIT_FAILURE)
        }
        print("Sandbox state renders written")
    }

    static func XCTUnwrapRow(_ row: FleetRow?) throws -> FleetRow {
        guard let row else { throw CocoaError(.fileReadUnknown) }
        return row
    }

    /// The ink either side of the first · on a line of a render (its pixel `rows`, read across `columns`, which start on its
    /// ground), in pixels: from the ink before it, and to the ink after it.
    static func dotGaps(_ b: NSBitmapImageRep, rows: Range<Int>, columns: Range<Int>) -> (before: Int, after: Int)? {
        dots(b, rows: rows, columns: columns).first.map { ($0.before, $0.after) }
    }

    /// Each · on a line of a render, as `dotGaps` reads one, with its brightest ink. A · is a run of ink at most 6 pixels
    /// wide and tall, about as wide as tall (a hyphen is not), between other ink.
    static func dots(_ b: NSBitmapImageRep, rows: Range<Int>, columns: Range<Int>) -> [(before: Int, after: Int, ink: CGFloat)] {
        let ground = b.colorAt(x: columns.lowerBound, y: rows.lowerBound)
        var runs: [(x: Range<Int>, y: ClosedRange<Int>)] = []
        for x in columns where x < b.pixelsWide {
            let ink = rows.filter { b.colorAt(x: x, y: $0) != ground }
            guard let top = ink.first, let bottom = ink.last else { continue }
            if let last = runs.last, last.x.upperBound == x {
                runs[runs.count - 1] = (last.x.lowerBound..<x + 1, min(last.y.lowerBound, top)...max(last.y.upperBound, bottom))
            } else {
                runs.append((x..<x + 1, top...bottom))
            }
        }
        return runs.indices.dropFirst().dropLast().filter {
            runs[$0].x.count <= 6 && runs[$0].y.count <= 6 && abs(runs[$0].x.count - runs[$0].y.count) <= 2
        }.map { dot in
            let ink = runs[dot].x.flatMap { x in runs[dot].y.compactMap { b.colorAt(x: x, y: $0)?.usingColorSpace(.deviceRGB) } }
                .map { max($0.redComponent, $0.greenComponent, $0.blueComponent) }.max() ?? 0
            return (
                runs[dot].x.lowerBound - runs[dot - 1].x.upperBound, runs[dot + 1].x.lowerBound - runs[dot].x.upperBound, ink
            )
        }
    }

    /// Where the words start, in pixels, on the first two lines under a band's hairline: the title's, past its mark, and
    /// the line under it. Nil when the band draws fewer lines.
    static func wordColumns(_ bitmap: NSBitmapImageRep) -> (title: Int, next: Int)? {
        let ground = bitmap.colorAt(x: 0, y: 20)
        func ink(_ x: Int, _ y: Int) -> Bool {
            guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0 else { return false }
            return color != ground
        }
        // Lines of ink that start past 20 pt, top to bottom: not the hairline, which starts at the band's 4 pt edge.
        var lines: [Range<Int>] = []
        var top: Int?
        for y in 0..<bitmap.pixelsHigh {
            let inked = (0..<bitmap.pixelsWide).first { ink($0, y) }.map { $0 >= 40 } ?? false
            if inked, top == nil { top = y }
            if !inked, let start = top { lines.append(start..<y); top = nil }
        }
        guard lines.count >= 2 else { return nil }
        let columns = (40..<bitmap.pixelsWide).filter { x in lines[0].contains { ink(x, $0) } }
        guard let gap = zip(columns, columns.dropFirst()).first(where: { $1 - $0 > 6 }) else { return nil }
        guard let next = (40..<bitmap.pixelsWide).first(where: { x in lines[1].contains { ink(x, $0) } }) else { return nil }
        return (gap.1, next)
    }

    // MARK: A session starting in a sandbox, moved to one, coming home from one, and one opened again paused

    /// The run loop turned until `body` is done, for the cache's own tasks.
    @MainActor static func done(_ body: @escaping @MainActor () async -> Void) {
        var finished = false
        Task { @MainActor in
            await body()
            finished = true
        }
        while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
    }

    /// Home's listing of a session begun in E2B, `moment` of `fixtures/wire/sandbox-start-wire.json`, as ccd emits it,
    /// begun 42 seconds ago.
    static func started(_ moment: String) throws -> SessionSummary {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../fixtures/wire/sandbox-start-wire.json")
        let wire = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        var listed = wire?[moment] as? [String: Any] ?? [:]
        let begun = Date(timeIntervalSinceNow: -42).formatted(.iso8601)
        listed["created_at"] = begun
        listed["updated_at"] = begun
        return try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: listed))
    }

    /// The session `id` as its sandbox lists it, live at `place`, titled, on Sonnet 5.5, in the mode a sandbox runs it in
    /// unless the person chose another (`mode`).
    static func inSandbox(_ id: String, place: String, mode: String = "bypassPermissions") throws -> SessionSummary {
        try JSONDecoder().decode(SessionSummary.self, from: Data("""
            {"session_uid":"\(id)","session_id":"\(id)","cwd":"/work/local-ai","project_label":"local-ai",
             "title":"Load-test the router","lifecycle":"live","link":"attached","last_seq":5,
             "created_at":"2026-12-15T16:30:00Z","updated_at":"2026-12-15T16:34:00Z","blocked_on":[],"agent":"claude",
             "git_branch":"router-load-test","place":\(place),"model":{"value":"claude-sonnet-5-5","seq":1},
             "model_label":"Sonnet 5.5","permission_mode":{"value":"\(mode)","seq":1}}
            """.utf8))
    }

    /// The session `id`'s conversation in its sandbox, as ccd files a turn: the message, Claude's start on it (a launch),
    /// its answer, the turn's end, and the end its move filed.
    static func conversation(_ id: String) throws -> [ServerMessage] {
        try [
            (1, "user_message", "daemon", #"{"text":"Load-test the router at 200 concurrent requests"}"#),
            (2, "session_start", "sdk", #"{"model":"claude-sonnet-5-5","permissionMode":"bypassPermissions","source":"startup"}"#),
            (3, "agent_message", "sdk",
             #"{"message":{"content":[{"type":"text","text":"The router held 200 concurrent requests for 30 seconds with no errors: p50 42 ms, p99 188 ms."}],"model":"claude-sonnet-5-5"}}"#),
            (4, "turn_complete", "sdk", "{}"),
            (5, "session_end", "daemon", #"{"exit_code":null,"reason":"Stopped: its process ended","moved":true}"#),
        ].map { seq, kind, source, payload in
            .event(try JSONDecoder().decode(Event.self, from: Data("""
                {"seq":\(seq),"session_uid":"\(id)","session_id":"\(id)","ts":"2026-12-15T16:3\(seq):00.000Z",
                 "kind":"\(kind)","source":"\(source)","payload":\(payload)}
                """.utf8)))
        }
    }

    /// The session `id`'s turn in its sandbox that asks, at `time`, to run a load test, in Claude's default mode, which
    /// asks before a command: the message two minutes before and Claude's start on it, the call and its card.
    static func asking(_ id: String, at time: Date) throws -> [ServerMessage] {
        let input = #"{"command":"wrk -t8 -c200 -d30s localhost:8080"}"#
        let shown = "Bash\\n" + input.replacingOccurrences(of: "\"", with: "\\\"")
        return try [
            (1, "user_message", "daemon", #"{"text":"Load-test the router at 200 concurrent requests"}"#, -120.0),
            (2, "session_start", "sdk", #"{"model":"claude-sonnet-5-5","permissionMode":"default","source":"startup"}"#, -120),
            (3, "tool_call", "hook", #"{"tool_use_id":"toolu_1","tool_name":"Bash","tool_input":\#(input)}"#, 0),
            (4, "approval_request", "hook",
             #"{"card":{"request_id":"toolu_1","tool_name":"Bash","tool_input":\#(input),"display_text":"\#(shown)","#
                + #""payload_hash":"205297043eb54b44028bba436dec15040f3e6948de3b938df166a0513115b857"}}"#, 0),
        ].map { seq, kind, source, payload, offset in
            .event(try JSONDecoder().decode(Event.self, from: Data("""
                {"seq":\(seq),"session_uid":"\(id)","session_id":"\(id)","ts":"\(time.addingTimeInterval(offset).formatted(.iso8601))",
                 "kind":"\(kind)","source":"\(source)","payload":\(payload)}
                """.utf8)))
        }
    }

    /// The home computer listing `copy`, and the sandbox it is in listing `own` with its conversation, over a cache at
    /// `root` shared by `pairing`.
    @MainActor static func handedOver(
        copy: SessionSummary, own: SessionSummary?, pairing: PairingStore, root: URL
    ) throws -> Machines {
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root), settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let home = machines.models[0]
        pairing.noteMachine(name: "lumen5090", os: "linux", daemonID: "lumen", id: try XCTUnwrapID(home.machineID))
        home.connection.simulateConnectedForTesting()
        home.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]), minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(.sessions([copy]))
        guard let own else { return machines }
        let held = try XCTUnwrapModel(machines.holdSandbox(session: copy.sessionUID))
        held.connection.simulateConnectedForTesting()
        held.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]), minor: Wire.sandboxStartMinor)
        held.connection.injectForTesting(.sessions([own]))
        for event in try conversation(copy.sessionUID) { held.connection.injectForTesting(event) }
        return machines
    }

    /// A list, its row's menu open, and the session's pane, for `machines`, named `name`; the pane's render.
    @MainActor @discardableResult static func scene(
        _ machines: Machines, _ id: String, _ name: String, in out: URL
    ) throws -> NSBitmapImageRep {
        let defaults = UserDefaults.standard
        try write(snapshot(StatesList(machines: machines, opened: id), size: CGSize(width: 260, height: 300), wait: 1), "list-\(name)", in: out)
        defaults.set("fleet.row.\(id)", forKey: "CC_HOVER")
        defaults.set(id, forKey: "CC_RUN_MENU")
        try write(snapshot(StatesList(machines: machines, opened: id), size: CGSize(width: 520, height: 700), wait: 3), "menu-\(name)", in: out)
        defaults.removeObject(forKey: "CC_HOVER")
        defaults.removeObject(forKey: "CC_RUN_MENU")
        let pane = snapshot(
            StatesPane(machines: machines, row: try XCTUnwrapRow(machines.fleet.first { $0.id == id })), size: CGSize(width: 760, height: 620),
            wait: 1)
        try write(pane, "pane-\(name)", in: out)
        return pane
    }

    /// Starting in E2B (C5), and on another device at its agent's sign-in; moved there and waiting for its next message
    /// (C9); coming home (C11); and paused, the app opened again (C10). What the starts' panes draw wrong, in words.
    @MainActor static func handovers(in out: URL) throws -> [String] {
        var failures: [String] = []
        // A start's reply box names no model home has not listed: the chip is the agent's mark alone (its glyph ends at
        // 93 pt), nothing beside it up to the send button.
        let chipWords = (x: 196, y: 1120, width: 1104, height: 70)
        let starting = try started("claimed")
        let startingPane = try scene(
            try handedOver(copy: starting, own: nil, pairing: pairing(), root: scratch()), starting.sessionUID, "starting", in: out)
        if inked(startingPane, in: chipWords) { failures.append("the chip of a start names a model") }

        let away = #"{"at":"E2B","here":false}"#
        let moved = try handedOver(
            copy: try inSandbox("load-test", place: away), own: try inSandbox("load-test", place: #"{"at":"E2B","here":true}"#),
            pairing: pairing(), root: scratch())
        try scene(moved, "load-test", "moved", in: out)

        // Its conversation written in E2B, then the move home under way.
        let comingHome = #"{"at":"E2B","here":false,"moving":"home","move_id":"m-home","epoch":1}"#
        let moving = try handedOver(
            copy: try inSandbox("load-test", place: away), own: try inSandbox("load-test", place: #"{"at":"E2B","here":true}"#),
            pairing: pairing(), root: scratch())
        moving.models[0].connection.injectForTesting(.sessions([try inSandbox("load-test", place: comingHome)]))
        try XCTUnwrapModel(moving.sandboxes.first).connection.injectForTesting(.sessions([try inSandbox("load-test", place: comingHome)]))
        let movingPane = try scene(moving, "load-test", "moving-home", in: out)
        // A route draws each place's mark, as a row does (C9): where the session goes too, home by its computer's.
        moving.pairing.noteMachine(name: "lumen5090", os: "macos", daemonID: "lumen", id: try XCTUnwrapID(moving.models[0].machineID))
        let toAMac = snapshot(
            StatesPane(machines: moving, row: try XCTUnwrapRow(moving.fleet.first { $0.id == "load-test" })),
            size: CGSize(width: 760, height: 620), wait: 1)
        if !differs(movingPane, toAMac, in: (x: 0, y: 50, width: 1000, height: 40)) {
            failures.append("a route home draws no mark for the computer it goes to")
        }

        // Handed home by its sandbox before home's list says home writes it: still the sandbox's, with its conversation.
        let handed = try handedOver(
            copy: try inSandbox("load-test", place: away), own: try inSandbox("load-test", place: #"{"at":"E2B","here":true}"#),
            pairing: pairing(), root: scratch())
        handed.models[0].connection.injectForTesting(.sessions([try inSandbox("load-test", place: comingHome)]))
        try XCTUnwrapModel(handed.sandboxes.first).connection.injectForTesting(
            .sessions([try inSandbox("load-test", place: #"{"at":"home","here":false}"#)]))
        // Its row names home by home's mark, as when home writes it: its computer's, not the sandbox's daemon's; its header
        // says the route home, whose marks the moving home's check reads. Drawn as soon as both are made, before a link
        // with nothing to say has gone quiet long enough to say so.
        let home = try handedOver(
            copy: try inSandbox("load-test", place: #"{"at":"home","here":true}"#), own: nil, pairing: pairing(), root: scratch())
        let lists = [handed, home].map { snapshot(StatesList(machines: $0, opened: "load-test"), size: CGSize(width: 260, height: 300), wait: 1) }
        if differs(lists[0], lists[1], in: (x: 30, y: 304, width: 370, height: 32)) {
            failures.append("a session handed home draws another mark for its computer than home's own row does")
        }
        try scene(handed, "load-test", "handed-home", in: out)

        // The app opened again while the session moves home: as its sandbox last listed it, sending it, with the
        // conversation it wrote before.
        let (sendingPairing, sendingRoot) = (pairing(), scratch())
        let sending = try handedOver(
            copy: try inSandbox("load-test", place: away), own: try inSandbox("load-test", place: #"{"at":"E2B","here":true}"#),
            pairing: sendingPairing, root: sendingRoot)
        sending.models[0].connection.injectForTesting(.sessions([try inSandbox("load-test", place: comingHome)]))
        try XCTUnwrapModel(sending.sandboxes.first).connection.injectForTesting(.sessions([try inSandbox("load-test", place: comingHome)]))
        done {
            for model in sending.models + sending.sandboxes {
                model.flushCache()
                await model.cacheSettledForTesting()
            }
        }
        let reopenedMoving = Machines(
            pairing: sendingPairing, cache: EventCache(root: sendingRoot),
            settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        reopenedMoving.models[0].connection.simulateConnectedForTesting()
        reopenedMoving.models[0].connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]), minor: Wire.sandboxStartMinor)
        done { await reopenedMoving.models[0].loadCachedFleetForTesting() }
        let reconnected = try XCTUnwrapModel(reopenedMoving.holdSandbox(session: "load-test"))
        reconnected.connection.simulateConnectedForTesting()
        reconnected.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]), minor: Wire.sandboxStartMinor)
        try scene(reopenedMoving, "load-test", "reopened-moving-home", in: out)

        // Starting in E2B on another device, at its agent's sign-in (C5): the step here, from this device's link, a code pasted.
        let elsewhere = try handedOver(copy: starting, own: nil, pairing: pairing(), root: scratch())
        let held = try XCTUnwrapModel(elsewhere.holdSandbox(session: starting.sessionUID))
        held.connection.simulateConnectedForTesting()
        held.connection.injectForTesting(.sandboxSignIn(SandboxSignInState(
            agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/oauth/authorize?x=1")!, needsCode: true)))
        UserDefaults.standard.set("q7N2xR8fLm4k93TwZp6Hc2#c41e9a", forKey: "CC_SANDBOX_CODE")
        let elsewherePane = try scene(elsewhere, starting.sessionUID, "signing-in-elsewhere", in: out)
        UserDefaults.standard.removeObject(forKey: "CC_SANDBOX_CODE")
        if inked(elsewherePane, in: chipWords) { failures.append("the chip of a start at its sign-in names a model") }

        let copy = try started("flipped")
        let (kept, root) = (pairing(), scratch())
        let first = try handedOver(
            copy: copy, own: try inSandbox(copy.sessionUID, place: #"{"at":"E2B","here":true,"epoch":1}"#), pairing: kept, root: root)
        done {
            for model in first.models + first.sandboxes {
                model.flushCache()
                await model.cacheSettledForTesting()
            }
        }
        let reopened = Machines(
            pairing: kept, cache: EventCache(root: root), settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        reopened.models[0].connection.simulateConnectedForTesting()
        reopened.models[0].connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]), minor: Wire.sandboxStartMinor)
        done { await reopened.models[0].loadCachedFleetForTesting() }
        let paused = try XCTUnwrapModel(reopened.holdSandbox(session: copy.sessionUID))
        // As its record says when a device paused it for being quiet.
        let quietAt = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 17, minute: 2))
        paused.connection.simulateSandboxForTesting(paused: true, quietAt: quietAt)
        try scene(reopened, copy.sessionUID, "reopened", in: out)
        return failures
    }

    @MainActor static func pairing() -> PairingStore {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "lumen.tail1234.ts.net", port: 8787, credential: .token("t"), useTLS: false))
        return pairing
    }

    static func scratch() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("sandbox-states-\(UUID().uuidString)") }

    /// Whether anything bright is drawn in the box, in pixels: words or a glyph, not the dark ground a box or a chip
    /// stands on.
    static func inked(_ bitmap: NSBitmapImageRep, in box: (x: Int, y: Int, width: Int, height: Int)) -> Bool {
        for x in box.x..<min(box.x + box.width, bitmap.pixelsWide) {
            for y in box.y..<min(box.y + box.height, bitmap.pixelsHigh) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if max(color.redComponent, color.greenComponent, color.blueComponent) > 0.25 { return true }
            }
        }
        return false
    }

    /// Whether the two renders differ anywhere in the box, in pixels.
    static func differs(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in box: (x: Int, y: Int, width: Int, height: Int)) -> Bool {
        for x in box.x..<min(box.x + box.width, a.pixelsWide, b.pixelsWide) {
            for y in box.y..<min(box.y + box.height, a.pixelsHigh, b.pixelsHigh) where a.colorAt(x: x, y: y) != b.colorAt(x: x, y: y) { return true }
        }
        return false
    }
}
