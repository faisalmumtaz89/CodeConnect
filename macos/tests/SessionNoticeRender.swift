// Run against a Debug build of the Mac app: a session that asks nothing (Full Access), its pane drawn offstage to a PNG
// (2 pixels to the point). Its notice is the header's last line, over the header's hairline, as the iPhone draws it.
import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct SessionNoticeRender {
    @MainActor static func main() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let products = URL(fileURLWithPath: CommandLine.arguments[1])
        let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        CTFontManagerRegisterFontsForURL(
            products.appendingPathComponent("CodeConnect.app/Contents/Resources/InterVariable.ttf") as CFURL, .process, nil)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)

        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "lumen.tail1234.ts.net", port: 8787, credential: .token("t"), useTLS: false))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("session-notice-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root), settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let home = machines.models[0]
        guard let machineID = home.machineID else { throw CocoaError(.fileReadUnknown) }
        pairing.noteMachine(name: "lumen5090", os: "linux", daemonID: "lumen", id: machineID)
        home.connection.simulateConnectedForTesting()
        home.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]), minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(.sessions([try JSONDecoder().decode(SessionSummary.self, from: Data("""
            {"session_uid":"silent","session_id":"silent","cwd":"/work/local-ai","project_label":"local-ai",
             "title":"Load-test the router","lifecycle":"live","link":"attached","last_seq":3,
             "created_at":"2026-12-15T16:30:00Z","updated_at":"2026-12-15T16:34:00Z","blocked_on":[],"agent":"claude",
             "git_branch":"router-load-test","model":{"value":"claude-sonnet-5-5","seq":1},"model_label":"Sonnet 5.5",
             "permission_mode":{"value":"bypassPermissions","seq":1}}
            """.utf8))]))
        guard let row = machines.fleet.first(where: { $0.id == "silent" }), let model = machines.screenModel(forSession: row.id) else {
            throw CocoaError(.fileReadUnknown)
        }
        let menu = RowMenu()
        let pane = SessionPane(row: row, model: model, changesOpen: .constant(false))
            .background(Theme.window)
            .environment(machines)
            .environment(Setup(installer: nil, pairing: machines.pairing))
            .environment(menu)
            .rowMenuHost(menu)
            .confirmationHost()
            .environment(\.colorScheme, .dark)
        let size = CGSize(width: 760, height: 400)
        let host = NSHostingView(rootView: pane)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileReadUnknown) }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("pane-notice.png"))

        // The header's hairline: the first row under the title that the pane's left margin, where no words stand, draws.
        let ground = bitmap.colorAt(x: 4, y: 4)
        guard let hairline = (20..<bitmap.pixelsHigh).first(where: { bitmap.colorAt(x: 4, y: $0) != ground }) else {
            print("the header draws no hairline")
            exit(EXIT_FAILURE)
        }
        // The notice's words, on the conversation's column: some ink in the rows the header holds under its place line,
        // and none in the rows just under its hairline.
        func inked(_ rows: Range<Int>) -> Bool {
            rows.contains { y in
                (160..<1000).contains { x in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    return max(color.redComponent, color.greenComponent, color.blueComponent) > 0.25
                }
            }
        }
        var failures: [String] = []
        if !inked(96..<(hairline - 1)) { failures.append("the header holds no notice over its hairline (at \(hairline / 2) pt)") }
        if inked((hairline + 2)..<(hairline + 60)) { failures.append("the notice stands under the header's hairline (at \(hairline / 2) pt)") }
        if !failures.isEmpty {
            for failure in failures { print(failure) }
            exit(EXIT_FAILURE)
        }
        print("Session notice render written")
    }
}
