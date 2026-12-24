// Run against a Debug build of the Mac app: Start's computer menu with its Sandboxes (board C4) and the page of a start in
// a sandbox (board C5), drawn offstage to PNGs (2 pixels to the point) that are compared with the boards.
import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct SandboxStartRender {
    /// The view drawn in a window nobody sees, `size` wide and tall (as tall as it is when 0), after `wait` seconds.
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

    @MainActor static func menu(_ sandboxes: StartSandboxes, destination: SandboxProvider? = nil) -> some View {
        ComputerButton(
            computers: [
                StartComputer(id: "mac", name: "Jordan’s Mac Studio", os: "macos"),
                StartComputer(id: "lumen", name: "lumen5090", os: "linux"),
            ],
            chosen: StartComputer(id: "lumen", name: "lumen5090", os: "linux"), open: .constant(true), room: 560, sandboxes: sandboxes,
            destination: destination, add: {}, openSandboxSettings: {}, choose: { _ in }, chooseSandbox: { _ in }
        )
        .padding(.leading, 40)
        .frame(width: 700, height: 560, alignment: .topLeading)
        .padding(.top, 30)
        .background(Theme.window)
    }

    @MainActor static func offer(_ reason: String? = nil) -> StartSandboxes {
        let rows = [(SandboxProvider.e2b, true), (.daytona, false)].map {
            StartSandboxes.Row(provider: $0.0, isDefault: $0.1, unavailable: reason)
        }
        return StartSandboxes(
            rows: rows, line: StartSandboxWords.line(folder: "local-ai", home: "lumen5090", agent: .claude, device: .mac))
    }

    @MainActor static func page(_ flow: SandboxFlow) -> some View {
        SandboxStartPage(flow: flow, close: {}, started: { _ in })
            .padding(.horizontal, 40)
            .background(Theme.window)
    }

    @MainActor static func main() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let products = URL(fileURLWithPath: CommandLine.arguments[1])
        let out = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        CTFontManagerRegisterFontsForURL(
            products.appendingPathComponent("CodeConnect.app/Contents/Resources/InterVariable.ttf") as CFURL, .process, nil)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        AppearanceStore.shared.configure(defaults: nil, systemIsDark: true)
        var failures: [String] = []
        let defaults = UserDefaults.standard

        defaults.set("start.sandbox.e2b", forKey: "CC_HOVER")
        let open = snapshot(menu(offer()), size: CGSize(width: 700, height: 590), wait: 2.5)
        try write(open, "start-menu", in: out)
        let dimmed = snapshot(menu(offer("Needs a git branch with a commit")), size: CGSize(width: 700, height: 590), wait: 2.5)
        try write(dimmed, "start-menu-dimmed", in: out)
        let agent = snapshot(menu(offer("Not with OpenCode yet")), size: CGSize(width: 700, height: 590), wait: 2.5)
        let none = snapshot(menu(.none), size: CGSize(width: 700, height: 590), wait: 2.5)
        try write(none, "start-menu-none", in: out)
        defaults.removeObject(forKey: "CC_HOVER")
        let chosen = snapshot(menu(offer(), destination: .e2b), size: CGSize(width: 700, height: 590), wait: 2.5)
        try write(chosen, "start-menu-chosen", in: out)

        let waiting = SandboxSignInState(
            agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/oauth/authorize?x=1")!, needsCode: true)
        defaults.set("q7N2xR8fLm4k93TwZp6Hc2#c41e9a", forKey: "CC_SANDBOX_CODE")
        let claude = snapshot(page(.fixture(step: .signingIn, signIn: waiting)), size: CGSize(width: 520, height: 0), wait: 0.5)
        try write(claude, "start-page-claude", in: out)
        defaults.removeObject(forKey: "CC_SANDBOX_CODE")
        let codex = SandboxSignInState(
            agent: "codex", step: .waiting, link: URL(string: "https://auth.openai.com/codex/device")!, userCode: "AB12-CD34", secondsLeft: 899)
        try write(
            snapshot(page(.fixture(agent: .codex, step: .signingIn, signIn: codex)), size: CGSize(width: 520, height: 0), wait: 0.5),
            "start-page-codex", in: out)
        let failed = SandboxSignInState(agent: "claude", step: .failed, message: "Couldn’t log in: That code wasn’t accepted.")
        try write(
            snapshot(page(.fixture(step: .signingIn, signIn: failed)), size: CGSize(width: 520, height: 0), wait: 0.5),
            "start-page-failed-sign-in", in: out)
        try write(
            snapshot(page(.fixture(step: .making)), size: CGSize(width: 520, height: 0), wait: 0.5), "start-page-making", in: out)
        try write(
            snapshot(
                page(.fixture(step: .opening, email: "fm@example.test", outcome: .failed("E2B refused its key."))),
                size: CGSize(width: 520, height: 0), wait: 0.5),
            "start-page-failed", in: out)
        // The second line under E2B says why it is dimmed, and the chip names the sandbox once one is chosen.
        if !differs(open, dimmed, in: (x: 190, y: 422, width: 400, height: 30)) { failures.append("a dimmed row shows no reason") }
        if !differs(agent, dimmed, in: (x: 190, y: 422, width: 400, height: 30)) { failures.append("every dimmed row shows the same reason") }
        if !differs(open, chosen, in: (x: 80, y: 60, width: 200, height: 56)) { failures.append("the chip does not name the sandbox") }
        // A start that finished while its page was not up does not open its session over what the person does now.
        for (name, outcome, leaves) in [
            ("running", SandboxFlow.Outcome.running, 0), ("failed", .failed("no"), 0),
            ("opened", .opened(session: "u"), 1), ("cancelled", .cancelled, 1),
        ] {
            var opened = 0, closed = 0
            _ = snapshot(
                SandboxStartPage(
                    flow: .fixture(step: .opening, outcome: outcome), close: { closed += 1 }, started: { _ in opened += 1 }),
                size: CGSize(width: 700, height: 500), wait: 0.5)
            if opened != 0 || closed != leaves {
                failures.append("a page coming up on a start \(name) opens \(opened) and closes \(closed), not 0 and \(leaves)")
            }
        }
        if !failures.isEmpty {
            for failure in failures { print(failure) }
            exit(EXIT_FAILURE)
        }
        print("Start in a sandbox renders written")
    }

    /// Whether the two renders differ anywhere in the box, in pixels.
    static func differs(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in box: (x: Int, y: Int, width: Int, height: Int)) -> Bool {
        for x in box.x..<(box.x + box.width) {
            for y in box.y..<(box.y + box.height) where a.colorAt(x: x, y: y) != b.colorAt(x: x, y: y) { return true }
        }
        return false
    }
}
