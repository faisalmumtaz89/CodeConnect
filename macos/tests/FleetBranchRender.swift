import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct FleetBranchRender {
    @MainActor static func main() throws {
        Keychain.service = nil
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let pairing = PairingStore(ephemeral: true)
        let font = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("CodeConnect.app/Contents/Resources/InterVariable.ttf")
        CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil)
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let model = AppModel(pairing: pairing, cache: EventCache(root: root),
                             relayEnrollment: RelayEnrollment(installID: "test"))
        model.connection.setPhaseForTesting(.connected(since: .now))
        model.connection.simulateCapabilitiesForTesting(Capabilities(), minor: 73, machineName: "Desktop")
        let runs = try (0..<3).map { index in
            let key = String(index)
            var json: [String: Any] = [
                "session_uid": key, "session_id": key, "cwd": "/work/sample", "lifecycle": "running",
                "link": "attached", "last_seq": 1, "agent": "codex", "title": "Session " + key,
                "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z"
            ]
            if index > 0 { json["started_by"] = ["session_uid": "0"] }
            return try JSONDecoder().decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: json))
        }
        model.adoptSummariesForTesting(runs)
        let machines = Machines(holding: model)
        var failures: [String] = []
        for dark in [true, false] {
            AppearanceStore.shared.configure(defaults: nil, override: AppearancePreferences(mode: dark ? .dark : .light))
            for childSelected in [true, false] {
                let selected = childSelected ? "1" : "0"
                let hovered = childSelected ? "0" : "1"
                UserDefaults.standard.setVolatileDomain([
                    "CC_FIXTURE_STATES": "blocked,done,blocked", "CC_HOVER": "fleet.row." + hovered + ",fleet.row.0.subSessions"
                ], forName: UserDefaults.argumentDomain)
                let view = FleetList(layout: .constant(ListLayout(opened: ["0"])), filter: .constant(nil),
                                     opened: .constant(selected), newRun: {}, newSessionIn: { _, _ in },
                                     addComputer: {}, openSettings: {})
                    .frame(width: FleetList.width, height: 360)
                    .rowMenuHost(RowMenu()).confirmationHost()
                    .environment(machines).environment(Setup(installer: nil, pairing: pairing))
                    .environment(\.colorScheme, dark ? .dark : .light).environment(\.displayScale, 2)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: FleetList.width, height: 360),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = host
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
                host.layoutSubtreeIfNeeded()
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 510, pixelsHigh: 720,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = host.bounds.size
                host.cacheDisplay(in: host.bounds, to: rep)
                func ink(_ x: Int, _ y: Int) -> NSColor { rep.colorAt(x: x, y: y)! }
                let background = ink(8, 410).usingColorSpace(.sRGB)!
                precondition(dark ? background.redComponent < 0.1 : background.redComponent > 0.8)
                // Parent at y=128 pt, first child at y=176. The branch meets the child's x=30 pt edge.
                if ink(28, 323) == ink(32, 323) || ink(64, 378) != ink(64, 382)
                    || ink(32, 410) != ink(8, 410) || ink(40, 378) == ink(40, 382) {
                    failures.append("Guide or card crosses the gutter (dark=\(dark), selected=\(selected))")
                }
                // The disclosure button's hover plate covers the full-height gutter up to the title.
                if ink(8, 330) == ink(8, 410) {
                    failures.append("The lower outer gutter is outside the disclosure button")
                }
                func agentColumns(_ top: Int, offset: Int = 0) -> [Int] {
                    (390..<450).filter { column in
                        let x = column + offset
                        return (top + 52..<top + 80).contains { y in ink(x, y) != ink(x, top + 48) }
                    }
                }
                let parent = agentColumns(256)
                if parent.isEmpty || parent != agentColumns(352, offset: 32) || parent != agentColumns(448) {
                    failures.append("A session reserves the wrong space for its status (dark=\(dark), selected=\(selected))")
                }
                withExtendedLifetime(window) {}
            }
        }
        if !failures.isEmpty { failures.forEach { print($0) }; exit(EXIT_FAILURE) }
        print("Nested session renders passed")
    }
}
