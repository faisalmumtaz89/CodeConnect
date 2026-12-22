// Run against a Debug build of the Mac app: the Move cards (boards C8, C11) and a move's rows in the session's pane (board
// C9), drawn offstage to PNGs (2 pixels to the point) that are compared with the boards.
import AppKit
import CoreText
import SwiftUI
@testable import CodeConnect
@testable import CodeConnectKit

@main
struct SandboxMoveRender {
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

    @MainActor static func card(_ words: AskWords) -> some View {
        ConfirmationCard(
            confirmation: Confirmation(
                title: words.title, items: words.items, message: words.note,
                answers: [
                    .init(title: words.cancel, kind: .cancel, id: "move.cancel"),
                    .init(title: words.confirm, kind: .plain, id: "move.confirm", takesReturn: true),
                ]),
            typed: .constant(""), answer: { _ in }
        )
        .padding(40)
        .background(Theme.window)
    }

    /// The rows as the session's pane holds them: on the conversation's column, the 640 pt the timeline reads in and
    /// its 28 pt sides.
    @MainActor static func rows(_ flow: SandboxFlow) -> some View {
        SandboxMoveRows(flow: flow, dismiss: {})
            .frame(width: Theme.conversationColumn, alignment: .leading)
            .padding(.top, 20)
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

        let ask = SandboxMoveWords.moveOutAsk(
            title: "Fuzz the request parser", provider: "E2B", home: "lumen5090", agent: .claude, working: false, device: .mac)
        let outCard = snapshot(card(ask), size: CGSize(width: 480, height: 0), wait: 0.5)
        try write(outCard, "move-out-card", in: out)
        let working = SandboxMoveWords.moveOutAsk(
            title: "Fuzz the request parser", provider: "E2B", home: "lumen5090", agent: .claude, working: true, device: .mac)
        let workingCard = snapshot(card(working), size: CGSize(width: 480, height: 0), wait: 0.5)
        try write(workingCard, "move-out-card-working", in: out)
        func home(_ stashes: Int) -> AskWords {
            SandboxMoveWords.moveHomeAsk(
                title: "Load-test the router", home: "lumen5090", agent: .claude, mode: "Ask before edits", working: false,
                ran: SandboxMoveWords.ranInAll(vcpuMS: 5_400_000, cpus: 2), stashes: stashes)
        }
        let homeCard = snapshot(card(home(0)), size: CGSize(width: 480, height: 0), wait: 0.5)
        try write(homeCard, "move-home-card", in: out)
        let stashCard = snapshot(card(home(1)), size: CGSize(width: 480, height: 0), wait: 0.5)
        try write(stashCard, "move-home-card-stash", in: out)

        let asked = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 16, minute: 31))!
        // Each step done with the time it took, the sign-in's the person's own.
        let took: [SandboxFlow.Step: TimeInterval] = [.making: 1.6, .configuring: 2.4, .signingIn: 38]
        let column = CGSize(width: Theme.conversationColumn, height: 0)
        let waiting = SandboxSignInState(
            agent: "claude", step: .waiting, link: URL(string: "https://claude.ai/oauth/authorize?x=1")!, needsCode: true)
        defaults.set("q7N2xR8fLm4k93TwZp6Hc2#c41e9a", forKey: "CC_SANDBOX_CODE")
        let signIn = snapshot(
            rows(.fixture(step: .signingIn, signIn: waiting, job: .moveOut(session: "u"), asked: asked, took: took)),
            size: column, wait: 0.5)
        try write(signIn, "move-rows-sign-in", in: out)
        defaults.removeObject(forKey: "CC_SANDBOX_CODE")
        let sending = snapshot(
            rows(.fixture(step: .sending, email: "fm@example.test", job: .moveOut(session: "u"), asked: asked, took: took)),
            size: column, wait: 0.5)
        try write(sending, "move-rows-sending", in: out)
        try write(
            snapshot(rows(.fixture(step: .making, job: .moveOut(session: "u"), asked: asked)), size: column, wait: 0.5),
            "move-rows-making", in: out)
        let record = SandboxRecord(provider: .e2b, id: "s", size: SandboxSize(), sessionID: "u", home: "lumen5090", secret: "x")
        let homeward = snapshot(
            rows(.fixture(step: .sending, job: .moveHome(record), asked: asked)), size: column, wait: 0.5)
        try write(homeward, "move-rows-home", in: out)
        let folded = snapshot(
            rows(.fixture(step: .opening, outcome: .opened(session: "u"), job: .moveOut(session: "u"), asked: asked)),
            size: column, wait: 0.5)
        try write(folded, "move-rows-folded", in: out)
        let failed = snapshot(
            rows(.fixture(step: .sending, outcome: .failed("E2B did not answer in time."), job: .moveOut(session: "u"), asked: asked)),
            size: column, wait: 0.5)
        try write(failed, "move-rows-failed", in: out)

        // One Cancel on the rows, whatever the sign-in step shows.
        NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        let device = SandboxSignInState(
            agent: "codex", step: .waiting, link: URL(string: "https://auth.openai.com/codex/device")!, userCode: "ABCD-12345",
            secondsLeft: 840)
        for (name, signIn) in [
            ("claude-code", waiting), ("codex-code", device),
            ("expired", SandboxSignInState(agent: "codex", step: .expired, message: "The code ran out.")),
            ("no-code-yet", SandboxSignInState(agent: "codex", step: .waiting)),
        ] {
            let flow = SandboxFlow.fixture(
                agent: signIn.agent == "codex" ? .codex : .claude, step: .signingIn, signIn: signIn, job: .moveOut(session: "u"),
                asked: asked)
            let host = NSHostingView(rootView: rows(flow).environment(\.colorScheme, .dark))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: column.width, height: 600), styleMask: .borderless, backing: .buffered,
                defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
            let cancels = ToolCallMeasure.elements(in: host).keys.filter { ["session.move.cancel", "start.sandbox.cancel"].contains($0) }
            if cancels.count != 1 { failures.append("\(name) draws \(cancels.count) Cancel: \(cancels.sorted())") }
            if name == "codex-code" { try write(snapshot(rows(flow), size: column, wait: 0.5), "move-rows-codex", in: out) }
        }

        // A stash is named on the card only when one is left; a working agent adds its row; a move home has no sign-in step.
        if !differs(homeCard, stashCard, in: (x: 0, y: 0, width: 400, height: 400)) { failures.append("the stash is not named") }
        if !differs(outCard, workingCard, in: (x: 0, y: 0, width: 400, height: 400)) { failures.append("a working agent adds no row") }
        if !differs(signIn, sending, in: (x: 0, y: 0, width: 400, height: 400)) { failures.append("the sign-in step does not show") }
        if !differs(sending, homeward, in: (x: 0, y: 0, width: 400, height: 400)) { failures.append("a move home reads as a move out") }
        // The rows read inside the column's 28 pt sides, where the timeline above them starts (C9).
        for (name, render) in [("the move's steps", sending), ("the folded line", folded), ("the failed line", failed)] {
            let start = inkStart(render)
            if start == render.pixelsWide {
                failures.append("\(name) draws nothing")
            } else if start / 2 < Int(Theme.size(28)) {
                failures.append("\(name) at \(start / 2) pt, inside the column's 28 pt side")
            }
        }
        // Every line's words start where the header's do, as the timeline's notices' do: a step, the folded line and the
        // failed one alike.
        if let header = wordStarts(sending).first {
            for (name, starts) in [("a step", wordStarts(sending)), ("the folded line", wordStarts(folded)), ("the failed line", Array(wordStarts(failed).prefix(1)))] {
                for start in starts where abs(start - header) > 2 {
                    failures.append("\(name)'s words at \(start / 2) pt, the header's at \(header / 2) pt")
                }
            }
        } else {
            failures.append("the move's header draws no words past its mark")
        }
        if !failures.isEmpty {
            for failure in failures { print(failure) }
            exit(EXIT_FAILURE)
        }
        print("Move renders written")
    }

    /// The first column of pixels from the left with anything drawn on the ground (`rows`' window colour, read in its top
    /// padding): where the render's ink starts. A pixel nothing painted is not ink.
    static func inkStart(_ bitmap: NSBitmapImageRep) -> Int {
        let ground = bitmap.colorAt(x: 0, y: 20)
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0, color != ground else { continue }
                return x
            }
        }
        return bitmap.pixelsWide
    }

    /// Where the words start on each line of ink, top to bottom, in pixels: past the line's mark, the first ink after a gap
    /// wider than a space. A line with no such gap is left out.
    static func wordStarts(_ bitmap: NSBitmapImageRep) -> [Int] {
        let ground = bitmap.colorAt(x: 0, y: 20)
        func ink(_ x: Int, _ y: Int) -> Bool {
            guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0 else { return false }
            return color != ground
        }
        var lines: [Range<Int>] = []
        var top: Int?
        for y in 0..<bitmap.pixelsHigh {
            let inked = (0..<bitmap.pixelsWide).contains { ink($0, y) }
            if inked, top == nil { top = y }
            if !inked, let start = top { lines.append(start..<y); top = nil }
        }
        return lines.compactMap { line in
            let columns = (0..<bitmap.pixelsWide).filter { x in line.contains { ink(x, $0) } }
            return zip(columns, columns.dropFirst()).first { $1 - $0 > 12 }.map(\.1)
        }
    }

    /// Whether the two renders differ anywhere in the box, in pixels.
    static func differs(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in box: (x: Int, y: Int, width: Int, height: Int)) -> Bool {
        for x in box.x..<min(box.x + box.width, a.pixelsWide, b.pixelsWide) {
            for y in box.y..<min(box.y + box.height, a.pixelsHigh, b.pixelsHigh) where a.colorAt(x: x, y: y) != b.colorAt(x: x, y: y) { return true }
        }
        return false
    }
}
