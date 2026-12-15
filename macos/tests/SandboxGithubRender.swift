// Run against a Debug build of the Mac app: the Changes panel of a session in a sandbox, whose GitHub side its home
// reads (Push, Create PR and Merge in one place), with home away, drawn offstage to PNGs (2 pixels to the point).
import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct SandboxGithubRender {
    static let uid = "load-test"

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

    static func git(_ json: String) throws -> RunGit { try JSONDecoder().decode(RunGit.self, from: Data(json.utf8)) }

    /// The sandbox's own read of the branch, committed: `head`.
    static func own(head: String) throws -> RunGit {
        try git("""
            {"branch":"router-load-test","head_oid":"\(head)","changed":{"files":0,"added":0,"removed":0,"complete":true},
             "base":{"name":"main","remote":"origin","ref":"refs/remotes/origin/main"},
             "ahead":2,"pushed":false,"unmerged":false,"read_at":"2026-12-14T10:00:05Z"}
            """)
    }

    /// Home's read of GitHub: the pull request open at `prHead`, or none.
    static func home(prHead: String?, pushed: Bool) throws -> RunGit {
        let pr = prHead.map {
            #","pr":{"number":42,"url":"https://github.com/o/r/pull/42","state":"open","base":"main","head_oid":"\#($0)","merge_methods":["merge","squash"],"merge_state":"clean"}"#
        } ?? ""
        return try git("""
            {"branch":"router-load-test","head_oid":"zzz","changed":{"files":0,"added":0,"removed":0,"complete":true},
             "ahead":2,"pushed":\(pushed),"unmerged":false,"read_at":"2026-12-14T10:00:00Z","gh":"signed_in",
             "gh_host":"github.com","gh_repo":"o/r","gh_read_at":"2026-12-14T10:00:00Z"\(pr)}
            """)
    }

    /// The panel of the session in E2B, its home paired and live (or away), the sandbox's own daemon and home answering.
    @MainActor static func panel(away: Bool, own: RunGit, home: RunGit) throws -> some View {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "lumen.tail1234.ts.net", port: 8787, credential: .token("t"), useTLS: false))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sandbox-github-\(UUID().uuidString)")
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root), settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        let lumen = machines.models[0]
        pairing.noteMachine(name: "lumen5090", os: "linux", daemonID: "lumen", id: lumen.machineID ?? "")
        if !away { lumen.connection.simulateConnectedForTesting() }
        let summary = try JSONDecoder().decode(SessionSummary.self, from: Data("""
            {"session_uid":"\(uid)","session_id":"\(uid)","cwd":"/work/local-ai","project_label":"local-ai","title":"Load-test the router",
             "lifecycle":"live","link":"attached","last_seq":3,"created_at":"2026-12-14T10:00:00Z",
             "updated_at":"2026-12-14T10:00:00Z","blocked_on":[],"agent":"claude","git_branch":"router-load-test",
             "place":{"at":"E2B","here":false,"epoch":3}}
            """.utf8))
        lumen.connection.injectForTesting(.sessions([summary]))
        let sandbox = try XCTUnwrapSandbox(machines.holdSandbox(session: uid))
        sandbox.connection.simulateConnectedForTesting()
        sandbox.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["changes": .bool(true)]), minor: Wire.sandboxStartMinor)
        sandbox.connection.sendStub = { [unowned sandbox] frame in
            guard case .getRunGit = frame else { return }
            sandbox.connection.injectForTesting(.runGit(RunGitReply(sessionID: uid, git: own, note: nil)))
        }
        sandbox.connection.injectForTesting(.sessions([summary]))
        let wired = sandbox.sandboxGithub!
        sandbox.sandboxGithub = SandboxGithub(
            reach: { _ in SandboxReach(address: URL(string: "https://8787-sbx.example")!, headers: [:], secret: "s") },
            epoch: wired.epoch,
            read: { _, _ in RunGitReply(sessionID: uid, git: home, note: nil) },
            act: wired.act, home: wired.home)
        sandbox.loadRunGit(key: uid)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
        let row = machines.fleet.first { $0.id == uid }!
        return ChangesPanel(row: row, model: sandbox, back: nil)
            .environment(machines)
            .frame(width: 520, height: 220)
            .background(Theme.window)
    }

    static func XCTUnwrapSandbox(_ model: AppModel?) throws -> AppModel {
        guard let model else { throw CocoaError(.fileReadUnknown) }
        return model
    }

    static func differs(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Bool {
        for x in 0..<a.pixelsWide {
            for y in 0..<a.pixelsHigh where a.colorAt(x: x, y: y) != b.colorAt(x: x, y: y) { return true }
        }
        return false
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let products = URL(fileURLWithPath: CommandLine.arguments[1])
        let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        CTFontManagerRegisterFontsForURL(
            products.appendingPathComponent("CodeConnect.app/Contents/Resources/InterVariable.ttf") as CFURL, .process, nil)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        let size = CGSize(width: 520, height: 220)
        func render(_ name: String, away: Bool, own: RunGit, home: RunGit) throws -> NSBitmapImageRep {
            let bitmap = snapshot(try panel(away: away, own: own, home: home), size: size, wait: 1.5)
            try bitmap.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name + ".png"))
            return bitmap
        }
        let ahead = try own(head: "bbb")
        let push = try render("push", away: false, own: ahead, home: try home(prHead: "aaa", pushed: false))
        let pushAway = try render("push-offline", away: true, own: ahead, home: try home(prHead: "aaa", pushed: false))
        let create = try render("create-pr", away: false, own: ahead, home: try home(prHead: nil, pushed: false))
        let createAway = try render("create-pr-offline", away: true, own: ahead, home: try home(prHead: nil, pushed: false))
        let merge = try render("merge", away: false, own: try own(head: "aaa"), home: try home(prHead: "aaa", pushed: true))
        let mergeAway = try render("merge-offline", away: true, own: try own(head: "aaa"), home: try home(prHead: "aaa", pushed: true))
        var failures: [String] = []
        if !differs(push, pushAway) { failures.append("home away dims no Push") }
        if !differs(create, createAway) { failures.append("home away dims no Create PR") }
        if !differs(merge, mergeAway) { failures.append("home away dims no Merge") }
        if !differs(push, create) || !differs(push, merge) { failures.append("Push, Create PR and Merge do not differ") }
        if !failures.isEmpty {
            for failure in failures { print(failure) }
            exit(EXIT_FAILURE)
        }
        print("Sandbox GitHub renders written")
    }
}
