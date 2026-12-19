import CryptoKit
import SwiftUI
import Vision
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// A card left waiting on a session whose sandbox then paused (C10), drawn from the sandbox's own model as the app holds
/// it: an hour after the card began waiting ccd's quiet rule let the sandbox pause, and its link closed with nothing
/// known of its daemon. The session's screen and the card's decision screen say the sandbox is paused, never that this
/// iPhone is not paired, and the call the card holds has no line of its own: the card stands for it, and nothing says
/// that it runs or that it ran. The card's row says where the sandbox stands, with its mark, and offers View, as a
/// question's row does, never Review. The decision screen names the sandbox, whose own daemon hashed the card, as what
/// sent it, and draws the sandbox's place with its mark, as the session's bar does.
@MainActor
final class PausedSandboxCardTests: XCTestCase {
    private let uid = "01K8N0AAAAAAAAAAAAAAAAAAAA"

    func testACardOnAPausedSandboxSaysTheSandboxIsPaused() async throws {
        let (machines, sandbox, card) = try await paused(asking: "Bash", #"{"command":"wrk -t8 -c200 -d30s localhost:8080"}"#)

        let session = try await drawn(
            "paused-sandbox-card-session", NavigationStack { SessionDetailView(route: SessionRoute(key: uid)) },
            model: sandbox, machines: machines)
        let decision = try await drawn(
            "paused-sandbox-card-decision", ScrollView { DecisionCardView(approval: card) }, model: sandbox, machines: machines)
        let marks = session.marks(before: "E2B", with: "Paused")
        let mark = try XCTUnwrap(marks.first ?? nil, "the bar's place, with its mark")
        XCTAssertTrue(
            decision.words.contains("e2bpaused"), "the decision screen says the sandbox is paused: \(decision.words)")
        XCTAssertEqual(
            decision.marks(before: "E2B", with: "Paused"), [mark], "its place's mark before it, as the session's bar draws it")
        XCTAssertTrue(decision.words.contains("matcheswhate2bsent"), "the sandbox sent the card: \(decision.words)")
        XCTAssertFalse(session.words.contains("notpaired"), "the session's screen: \(session.words)")
        XCTAssertFalse(session.words.contains("running"), "the call the card holds runs nothing: \(session.words)")
        XCTAssertFalse(session.words.contains("ranwrk"), "nor did it run: \(session.words)")
        XCTAssertTrue(session.words.contains("claudeaskstousebashwrk"), "its card stands for it: \(session.words)")
        XCTAssertEqual(marks, [mark, mark], "the bar's place, and the card's, with its mark, as the bar draws it")
        XCTAssertFalse(session.words.contains("review"), "the card's row offers View, not Review: \(session.words)")
        XCTAssertFalse(decision.words.contains("notpaired"), "the decision screen: \(decision.words)")
    }

    /// A question waiting on a paused sandbox: its row and its card say where the sandbox stands, once, with its mark,
    /// as a card's row and decision screen do, never "Not connected".
    func testAQuestionOnAPausedSandboxSaysWhereTheSandboxStandsWithItsMark() async throws {
        let question = #"{"questions":[{"header":"Port","multiSelect":false,"options":["#
            + #"{"description":"The router","label":"8080"},{"description":"The proxy","label":"9090"}],"#
            + #""question":"Which port should the load test hit?"}]}"#
        let (machines, sandbox, card) = try await paused(asking: "AskUserQuestion", question)

        let session = try await drawn(
            "paused-sandbox-question-session", NavigationStack { SessionDetailView(route: SessionRoute(key: uid)) },
            model: sandbox, machines: machines)
        let decision = try await drawn(
            "paused-sandbox-question-card",
            QuestionCardView(approval: card, questions: try XCTUnwrap(QuestionCard(card: card.card))),
            model: sandbox, machines: machines)
        let marks = session.marks(before: "E2B", with: "Paused")
        let mark = try XCTUnwrap(marks.first ?? nil, "the bar's place, with its mark")
        XCTAssertTrue(session.words.contains("whichportshouldtheloadtesthit"), "its row: \(session.words)")
        XCTAssertEqual(marks, [mark, mark], "the bar's place, and the question's, with its mark, as the bar draws it")
        XCTAssertTrue(decision.words.contains("whichportshouldtheloadtesthit"), "its card: \(decision.words)")
        XCTAssertFalse(decision.words.contains("notconnected"), "the sandbox is paused: \(decision.words)")
        XCTAssertEqual(
            decision.marks(before: "E2B", with: "Paused"), [mark], "its card's place, once, with its mark, as the bar draws it")
    }

    /// The sandbox's model and its session's card, an hour after the card, asking to use `tool` on `input`, began waiting
    /// and four minutes after ccd's quiet rule let the sandbox pause, its link closed with nothing known of its daemon.
    private func paused(asking tool: String, _ input: String) async throws -> (Machines, AppModel, ApprovalItem) {
        let pairing = PairingStore(ephemeral: true)
        pairing.save(DaemonEndpoint(host: "lumen.tail1234.ts.net", port: 8787, credential: .token("t"), useTLS: false))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paused-card-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root),
            settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        addTeardownBlock { @MainActor in for model in machines.models + machines.sandboxes { model.leave() } }
        let home = machines.models[0]
        pairing.noteMachine(name: "lumen5090", os: "linux", daemonID: "lumen", id: try XCTUnwrap(home.machineID))
        home.connection.simulateConnectedForTesting()
        home.connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["session_uid": .bool(true)]),
            minor: Wire.sandboxStartMinor)
        home.connection.injectForTesting(.sessions([try listing(#"{"at":"E2B","here":false}"#)]))
        let sandbox = try XCTUnwrap(machines.holdSandbox(session: uid))
        sandbox.connection.injectForTesting(.sessions([try listing(#"{"at":"E2B","here":true}"#)]))
        let pausedAt = Date.now.addingTimeInterval(-4 * 60)
        for message in try asking(tool, input, at: pausedAt.addingTimeInterval(-65 * 60)) {
            sandbox.connection.injectForTesting(message)
        }
        sandbox.connection.simulateSandboxForTesting(paused: true, quietAt: pausedAt)
        for _ in 0..<50 where sandbox.shown(for: uid)?.pendingApprovals.isEmpty != false {
            for state in sandbox.statesForTesting.values { await state.settleForTesting() }
            try await Task.sleep(for: .milliseconds(100))
        }
        return (machines, sandbox, try XCTUnwrap(sandbox.shown(for: uid)?.pendingApprovals.first))
    }

    /// The session as a daemon lists it at `place`, titled, on Sonnet 5.5, in Claude's default mode, which asks before a
    /// command.
    private func listing(_ place: String) throws -> SessionSummary {
        try JSONDecoder().decode(SessionSummary.self, from: Data("""
            {"session_uid":"\(uid)","session_id":"\(uid)","cwd":"/work/local-ai","project_label":"local-ai",
             "title":"Load-test the router","lifecycle":"live","link":"attached","last_seq":4,
             "created_at":"2026-12-15T16:30:00Z","updated_at":"2026-12-15T16:34:00Z","blocked_on":[],"agent":"claude",
             "git_branch":"router-load-test","place":\(place),"model":{"value":"claude-sonnet-5-5","seq":1},
             "model_label":"Sonnet 5.5","permission_mode":{"value":"default","seq":1}}
            """.utf8))
    }

    /// The turn that asks, at `time`, to use `tool` on `input` (canonical JSON) for a load test, as ccd files it: the
    /// message two minutes before and Claude's start on it, the call and its card, which ccd hashed.
    private func asking(_ tool: String, _ input: String, at time: Date) throws -> [ServerMessage] {
        let hash = SHA256.hash(data: Data("\(tool)\n\(input)".utf8)).map { String(format: "%02x", $0) }.joined()
        let shown = "\(tool)\\n" + input.replacingOccurrences(of: "\"", with: "\\\"")
        return try [
            (1, "user_message", "daemon", #"{"text":"Load-test the router at 200 concurrent requests"}"#, -120.0),
            (2, "session_start", "sdk", #"{"model":"claude-sonnet-5-5","permissionMode":"default","source":"startup"}"#, -120),
            (3, "tool_call", "hook", #"{"tool_use_id":"toolu_1","tool_name":"\#(tool)","tool_input":\#(input)}"#, 0),
            (4, "approval_request", "hook",
             #"{"card":{"request_id":"toolu_1","tool_name":"\#(tool)","tool_input":\#(input),"display_text":"\#(shown)","#
                + #""payload_hash":"\#(hash)"}}"#, 0),
        ].map { seq, kind, source, payload, offset in
            .event(try JSONDecoder().decode(Event.self, from: Data("""
                {"seq":\(seq),"session_uid":"\(uid)","session_id":"\(uid)","ts":"\(time.addingTimeInterval(offset).formatted(.iso8601))",
                 "kind":"\(kind)","source":"\(source)","payload":\(payload)}
                """.utf8)))
        }
    }

    /// What a screen drew: the text read off its pixels, letters and digits only, lowercased, and the lines read there.
    private struct Drawn {
        let words: String
        let pixels: CGImage
        let lines: [VNRecognizedTextObservation]

        /// For each line reading `words` and `with`, the size in pixels of the mark drawn before `words`, on their rows, or
        /// nil where none is: the run of inked columns nearest the words in the 20 points before them. Vision can read a
        /// mark set close before the words into their word, and its E as the Cyrillic "Е" it looks like ("•Е2B"): that
        /// word's box starts at the mark, whose run is then the first after the box's start.
        func marks(before words: String, with: String) -> [CGSize?] {
            let spellings = [words, words.replacingOccurrences(of: "E", with: "\u{0415}")]
            let read = lines.compactMap { $0.topCandidates(1).first }
                .filter { line in line.string.contains(with) && spellings.contains { line.string.contains($0) } }
            let (width, height) = (pixels.width, pixels.height)
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                context.draw(pixels, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return [] }
            let point = Double(width) / 402
            return read.map { line in
                guard let range = spellings.lazy.compactMap({ line.string.range(of: $0) }).first,
                    let found = try? line.boundingBox(for: range)
                else { return nil }
                let box = found.boundingBox
                let left = Int(box.minX * Double(width))
                let rows = Int((1 - box.maxY) * Double(height))..<Int((1 - box.minY) * Double(height))
                func inked(_ x: Int, _ y: Int) -> Bool {
                    let at = (y * width + x) * 4
                    return max(rgba[at], rgba[at + 1], rgba[at + 2]) > 100
                }
                func column(_ x: Int) -> Bool { (0..<width).contains(x) && rows.contains { inked(x, $0) } }
                let readIn = line.string[..<range.lowerBound].last.map { !$0.isWhitespace } ?? false
                let step = readIn ? 1 : -1
                let start = readIn ? left : left - Int(2 * point)
                guard var near = stride(from: start, to: start + step * Int(18 * point), by: step).first(where: column)
                else { return nil }
                var far = near
                while column(far + step) { far += step }
                (near, far) = (min(near, far), max(near, far))
                let marked = rows.filter { y in (near...far).contains { inked($0, y) } }
                return CGSize(width: far - near + 1, height: (marked.last ?? 0) - (marked.first ?? 0) + 1)
            }
        }
    }

    /// `root` over `model` and `machines` in a window the size of the iPhone's screen, kept as `name`'s picture, and
    /// what it drew.
    private func drawn(_ name: String, _ root: some View, model: AppModel, machines: Machines) async throws -> Drawn {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: root.environment(model).environment(machines))
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        for _ in 0..<8 {
            controller.view.layoutIfNeeded()
            CATransaction.flush()
            try await Task.sleep(for: .milliseconds(150))
        }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let shot = XCTAttachment(image: image)
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        let pixels = try XCTUnwrap(image.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: pixels).perform([request])
        let lines = request.results ?? []
        let words = lines.compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").lowercased().filter { $0.isLetter || $0.isNumber }
        return Drawn(words: words, pixels: pixels, lines: lines)
    }
}
