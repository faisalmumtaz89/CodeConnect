// Run against a Debug build of the Mac app: a session that asks nothing (Full Access), its pane drawn offstage to PNGs
// (2 pixels to the point), at 760 and 1400 points wide. Its notice is the header's last line, over the header's hairline,
// its mark on the header's left edge at every width, as the iPhone draws it.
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
        func drawn(_ size: CGSize, _ name: String) throws -> NSBitmapImageRep {
            let host = NSHostingView(rootView: pane)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileReadUnknown) }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
            return bitmap
        }
        let bitmap = try drawn(CGSize(width: 760, height: 400), "pane-notice.png")
        let wide = try drawn(CGSize(width: 1400, height: 400), "pane-notice-wide.png")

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
        // Wide, each of the header's lines starts where its title does: the first inked column of each run of inked
        // rows over the hairline, in the pane's left half, where the changes toggle does not stand.
        let wideGround = wide.colorAt(x: 4, y: 4)
        if let wideHairline = (20..<wide.pixelsHigh).first(where: { wide.colorAt(x: 4, y: $0) != wideGround }) {
            func firstInk(_ y: Int) -> Int? {
                (0..<(wide.pixelsWide / 2)).first { x in
                    guard let color = wide.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    return max(color.redComponent, color.greenComponent, color.blueComponent) > 0.25
                }
            }
            var lines: [Int] = []
            var above: Int?
            for y in 0..<(wideHairline - 1) {
                let ink = firstInk(y)
                if let ink { if above == nil { lines.append(ink) } else { lines[lines.count - 1] = min(lines[lines.count - 1], ink) } }
                above = ink
            }
            if lines.count < 3 || lines.contains(where: { abs($0 - lines[0]) > 4 }) {
                failures.append("wide, the header's lines start at \(lines.map { Double($0) / 2 }) pt, not on one left edge")
            }
        } else {
            failures.append("wide, the header draws no hairline")
        }
        if !failures.isEmpty {
            for failure in failures { print(failure) }
            exit(EXIT_FAILURE)
        }
        print("Session notice render written")
    }
}
