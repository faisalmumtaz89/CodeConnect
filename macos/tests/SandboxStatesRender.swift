// Run against a Debug build of the Mac app: a session in a sandbox that is paused, at its provider's cap or has its agent's
// sign-in refused (boards C10, C13, C14), in the list, in its pane, over its reply box and as the End card (board C12),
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
    @State private var opened: String? = "load-test"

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
    let menu = RowMenu()
    var body: some View {
        Group {
            if let model = machines.screenModel(forSession: row.id) {
                SessionPane(row: row, model: model, changesOpen: .constant(false))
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
        SandboxStandingBand(row: row)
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
    /// `standing` says.
    @MainActor static func machines(
        paused: Bool = false, waking: Bool = false, atCap: Bool = false, quietAt: Date? = nil, signIn: SandboxSignInState? = nil,
        homeOffline: Bool = false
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
                 "lifecycle":"live","link":"attached","last_seq":3,"created_at":"2026-12-14T10:00:00Z",
                 "updated_at":"2026-12-14T10:00:00Z","blocked_on":[],"agent":"claude","git_branch":"\(branch)"\(placed)}
                """.utf8))
        }
        home.connection.injectForTesting(.sessions([
            try session("retry", "Retry the router on 5xx", place: nil),
            try session("load-test", "Load-test the router", place: "E2B", branch: "router-load-test"),
            try session("fuzz", "Fuzz the request parser", place: nil),
        ]))
        let held = try XCTUnwrapModel(machines.holdSandbox(session: "load-test"))
        held.connection.simulateSandboxForTesting(paused: paused, waking: waking, atCap: atCap, quietAt: quietAt, signIn: signIn)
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
        var failures: [String] = []
        let listSize = CGSize(width: 260, height: 300)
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

        // An End under way and one that failed.
        func rows(_ flow: SandboxFlow) -> some View {
            SandboxMoveRows(flow: flow, dismiss: {}).frame(width: 640, alignment: .leading).padding(.top, 20).background(Theme.window)
        }
        let asked = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 16, minute: 31))!
        let ending = snapshot(
            rows(.fixture(step: .sending, job: .end(record, withoutHome: false), asked: asked)), size: CGSize(width: 640, height: 0), wait: 0.5)
        try write(ending, "end-rows", in: out)
        try write(
            snapshot(
                rows(.fixture(
                    step: .sending, outcome: .failed("lumen5090 has no folder for this session."),
                    job: .end(record, withoutHome: false), asked: asked)),
                size: CGSize(width: 640, height: 0), wait: 0.5),
            "end-rows-failed", in: out)
        let running = try machines()
        let none = snapshot(StatesBand(machines: running, row: try row(running)), size: CGSize(width: 696, height: 40), wait: 1)

        // The End card.
        func card(_ lost: Bool, stashes: Int = 0) -> some View {
            ConfirmationCard(
                confirmation: Confirmation(
                    SandboxMoveWords.endAsk(
                        title: "Load-test the router", home: "lumen5090", agent: .claude,
                        ran: SandboxMoveWords.ranInAll(vcpuMS: 5_400_000, cpus: 2), stashes: stashes, workLost: lost),
                    cancelID: "endRun.cancel", confirmID: "endRun.confirm") {},
                typed: .constant(""), answer: { _ in }
            )
            .padding(40)
            .background(Theme.window)
        }
        let end = snapshot(card(false), size: CGSize(width: 480, height: 0), wait: 0.5)
        try write(end, "end-card", in: out)
        let endLost = snapshot(card(true, stashes: 1), size: CGSize(width: 480, height: 0), wait: 0.5)
        try write(endLost, "end-card-work-lost", in: out)

        // Each state reads differently, and a session that is running draws nothing over its reply box.
        let box = (x: 0, y: 0, width: 1400, height: 400)
        if !differs(plain, paused, in: (x: 0, y: 0, width: 1040, height: 1200)) { failures.append("a paused row reads as a running one") }
        if !differs(paused, cap, in: (x: 0, y: 0, width: 1040, height: 1200)) { failures.append("a row at the cap reads as a paused one") }
        if !differs(cap, refused, in: (x: 0, y: 0, width: 1040, height: 1200)) { failures.append("a refused sign-in reads as the cap") }
        if !differs(capBand, signBand, in: box) { failures.append("the cap and the sign-in say the same") }
        if !differs(quietBand, none, in: box) { failures.append("a quiet pause is not said") }
        if !differs(capBand, awayBand, in: box) { failures.append("home away does not dim the way home") }
        if !differs(signBand, againBand, in: box) { failures.append("Sign In Again does not show the sign-in step") }
        if !differs(end, endLost, in: (x: 0, y: 0, width: 960, height: 800)) { failures.append("the lost work is not a row of the card") }
        if differs(paused, pausedLinked, in: (x: 0, y: 0, width: 1040, height: 1200)) { failures.append("a paused row reads offline") }
        if differs(pausedPane, pausedPaneLinked, in: (x: 0, y: 0, width: 1520, height: 140)) {
            failures.append("a paused header reads offline")
        }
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

    /// Whether the two renders differ anywhere in the box, in pixels.
    static func differs(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in box: (x: Int, y: Int, width: Int, height: Int)) -> Bool {
        for x in box.x..<min(box.x + box.width, a.pixelsWide, b.pixelsWide) {
            for y in box.y..<min(box.y + box.height, a.pixelsHigh, b.pixelsHigh) where a.colorAt(x: x, y: y) != b.colorAt(x: x, y: y) { return true }
        }
        return false
    }
}
