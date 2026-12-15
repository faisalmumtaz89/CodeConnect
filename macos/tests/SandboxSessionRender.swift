// Run against a Debug build of the Mac app: the run list with a session in a sandbox and its menu (board C7), and the
// session header's place line, drawn offstage to PNGs (2 pixels to the point) that are compared with the board.
import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

/// The list in a window of its own, beside the room its menu opens into.
struct SandboxList: View {
    let machines: Machines
    let menu = RowMenu()
    @State private var layout = ListLayout()
    @State private var filter: FleetFilter?
    @State private var opened: String? = "load-test"

    var body: some View {
        HStack(spacing: 0) {
            FleetList(
                layout: $layout, filter: $filter, opened: $opened, newRun: {}, newSessionIn: { _, _ in }, addComputer: {},
                openSettings: {}, moveSession: { _ in })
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

@main
struct SandboxSessionRender {
    /// The view drawn in a window nobody sees, `size` wide and tall, after `wait` seconds.
    @MainActor static func snapshot<V: View>(_ view: V, size: CGSize, wait: Double) -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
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

    /// The home computer, paired and live, listing a session at home and one in E2B; `offline` leaves its link down.
    @MainActor static func machines(offline: Bool) throws -> Machines {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "lumen.tail1234.ts.net", port: 8787, credential: .token("t"), useTLS: false))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sandbox-session-\(UUID().uuidString)")
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root), settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let home = machines.models[0]
        pairing.noteMachine(name: "lumen5090", os: "linux", daemonID: "lumen", id: try XCTUnwrapID(home.machineID))
        if !offline {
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
        return machines
    }

    static func XCTUnwrapID(_ id: String?) throws -> String {
        guard let id else { throw CocoaError(.fileReadUnknown) }
        return id
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let products = URL(fileURLWithPath: CommandLine.arguments[1])
        let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        CTFontManagerRegisterFontsForURL(
            products.appendingPathComponent("CodeConnect.app/Contents/Resources/InterVariable.ttf") as CFURL, .process, nil)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "CC_FIXTURE_SANDBOXES")
        var failures: [String] = []
        let size = CGSize(width: 520, height: 700)

        let list = snapshot(SandboxList(machines: try machines(offline: false)), size: size, wait: 1)
        try write(list, "list", in: out)

        defaults.set("fleet.row.load-test", forKey: "CC_HOVER")
        defaults.set("load-test", forKey: "CC_RUN_MENU")
        let open = snapshot(SandboxList(machines: try machines(offline: false)), size: size, wait: 3)
        try write(open, "menu", in: out)
        defaults.set("retry", forKey: "CC_RUN_MENU")
        defaults.set("fleet.row.retry", forKey: "CC_HOVER")
        let computer = snapshot(SandboxList(machines: try machines(offline: false)), size: size, wait: 3)
        try write(computer, "menu-computer", in: out)
        let away = snapshot(SandboxList(machines: try machines(offline: true)), size: size, wait: 3)
        try write(away, "menu-computer-offline", in: out)
        defaults.set("load-test", forKey: "CC_RUN_MENU")
        defaults.set("fleet.row.load-test", forKey: "CC_HOVER")
        let sandboxAway = snapshot(SandboxList(machines: try machines(offline: true)), size: size, wait: 3)
        try write(sandboxAway, "menu-offline", in: out)
        defaults.removeObject(forKey: "CC_HOVER")
        defaults.removeObject(forKey: "CC_RUN_MENU")

        let place = PlaceLine(project: "local-ai", branch: "router-load-test", computer: "E2B", os: "sandbox")
            .padding(.leading, 20).frame(width: 520, height: 24, alignment: .leading).background(Theme.window)
        try write(snapshot(place, size: CGSize(width: 520, height: 24), wait: 0.3), "header-place", in: out)

        // The menu names where the session runs only in a sandbox, and its way home is dimmed only while home is away.
        if !differs(open, computer, in: (x: 300, y: 380, width: 600, height: 200)) { failures.append("the menus do not differ") }
        if !differs(open, sandboxAway, in: (x: 300, y: 380, width: 600, height: 200)) { failures.append("home away dims nothing") }
        if !differs(computer, away, in: (x: 300, y: 380, width: 600, height: 200)) { failures.append("a computer session away dims nothing") }
        if !failures.isEmpty {
            for failure in failures { print(failure) }
            exit(EXIT_FAILURE)
        }
        print("Session in a sandbox renders written")
    }

    /// Whether the two renders differ anywhere in the box, in pixels.
    static func differs(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in box: (x: Int, y: Int, width: Int, height: Int)) -> Bool {
        for x in box.x..<(box.x + box.width) {
            for y in box.y..<(box.y + box.height) where a.colorAt(x: x, y: y) != b.colorAt(x: x, y: y) { return true }
        }
        return false
    }
}
