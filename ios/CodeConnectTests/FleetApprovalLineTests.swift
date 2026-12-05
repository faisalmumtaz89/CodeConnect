import CryptoKit
import SwiftUI
import XCTest

@testable import CodeConnect
@testable import CodeConnectKit

/// The home's row for a session held on an approval says what it asks to run,
/// to the command's first line, as the chat's approval row does.
///
/// It once spoke the whole command: a blocked row spoke every line of a
/// multi-line one — 43% of the owner's Bash commands have more than one. The
/// row also says how long the session has waited, as a duration, where one not
/// waiting says when it last acted, as an age; and it stays one element, inside
/// the row's own frame, however long its words.
@MainActor
final class FleetApprovalLineTests: XCTestCase {

    private func frame(_ value: JSONValue) throws -> ServerMessage {
        try XCTUnwrap(
            try? JSONDecoder().decode(ServerMessage.self, from: JSONEncoder().encode(value)))
    }

    /// A live, attached run in `cwd`, and minor 22's held card on it asking
    /// about `command`, with the text and hash the daemon computes for it — or,
    /// not `blocked`, a prompt typed into it at the same moment instead.
    private func model(
        command: String = "git status\r\ngit push --force origin main", blocked: Bool = true,
        acted: Bool = true, cwd: String = "/tmp/work", cards: Int = 1, lifted: Bool = false
    ) throws -> AppModel {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fleet-line-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(cache: EventCache(root: root))
        model.connection.simulateConnectedForTesting()
        addTeardownBlock { @MainActor in model.scenePhaseChanged(to: .background) }

        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "minor-22-wire", withExtension: "json"))
        let wire = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
        var request = try XCTUnwrap(wire["held_request"]?.objectValue)
        var payload = try XCTUnwrap(request["payload"]?.objectValue)
        var card = try XCTUnwrap(payload["card"]?.objectValue)
        let input = JSONValue.object(["command": .string(command)])
        let text = "Bash\n\(input.canonicalJSONString)"
        card["tool_input"] = input
        card["display_text"] = .string(text)
        card["payload_hash"] = .string(
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
        payload["card"] = .object(card)
        request["payload"] = .object(payload)

        var child: [String: JSONValue] = [
            "session_uid": .string(WireRecording.uid), "session_id": .string("cc-1"),
            "cwd": .string(cwd),
            "project_label": .string("work"), "lifecycle": .string("live"),
            "link": .string("attached"), "last_seq": .int(Int64(1 + cards)),
            "created_at": .string("2026-10-08T00:00:00Z"),
            "updated_at": .string("2026-10-08T00:00:00Z"),
            "blocked_on": .array(
                blocked ? ["toolu_allowed", "toolu_second"].prefix(cards).map { .string($0) } : []),
        ]
        var sessions: [JSONValue] = []
        if lifted {
            let now = Date()
            request["ts"] = .string(now.addingTimeInterval(-300).ISO8601Format())
            child["started_by"] = .object(["session_uid": .string("parent")])
            sessions.append(.object([
                "session_uid": .string("parent"), "session_id": .string("parent"), "title": .string("Parent"),
                "cwd": .string(cwd), "lifecycle": .string("exited"), "link": .string("attached"),
                "created_at": .string("2026-10-08T00:00:00Z"), "updated_at": .string(now.addingTimeInterval(-65).ISO8601Format()),
                "last_seq": .int(1), "blocked_on": .array([]),
            ]))
        }
        sessions.append(.object(child))
        model.connection.injectForTesting(try frame(.object(["type": .string("sessions"), "sessions": .array(sessions)])))
        if !acted { return model }
        if !blocked {
            request["kind"] = .string("user_message")
            request["source"] = .string("transcript")
            request["payload"] = .object(["message": .object(["content": .string("step 1")])])
        }
        model.connection.injectForTesting(
            try frame(.object(["type": .string("event"), "event": .object(request)])))
        if blocked, cards > 1 {
            card["request_id"] = .string("toolu_second")
            card["prompt_id"] = .string("p2")
            payload["card"] = .object(card)
            request["payload"] = .object(payload)
            request["seq"] = .int(3)
            request["source_event_id"] = .string("perm:toolu_second")
            model.connection.injectForTesting(
                try frame(.object(["type": .string("event"), "event": .object(request)])))
        }
        return model
    }

    private func blockedRow(_ model: AppModel, cards: Int = 1) async throws -> FleetRow {
        for _ in 0..<100 {
            // Blocked from the summary at once; its card reaches the row when
            // the session has rebuilt its timeline.
            if let row = model.fleet.first(where: { $0.status == .blocked }), row.activity != nil,
                row.blockedCount == cards
            {
                return row
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(nil, "no blocked row with its card: \(model.fleet)")
    }

    /// The row's own sentence stops at the command's first line; its
    /// tool-and-argument pair carries the whole command, which the row draws on
    /// one line, so a multi-line command never reads as its first line alone.
    func testTheFleetRowCarriesTheWholeBlockedCommand() async throws {
        let row = try await blockedRow(try model())
        XCTAssertEqual(row.subtitle, "Bash git status")
        XCTAssertEqual(row.activity?.argument, "git status\r\ngit push --force origin main")
        XCTAssertEqual(row.activity?.argument?.oneLine, "git status git push --force origin main")
    }

    // MARK: On the screen

    private typealias SetAccessibilityEnabled = @convention(c) (Int32) -> Void

    private func setAccessibility(_ enabled: Bool) throws {
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let symbol = try XCTUnwrap(dlsym(library, "_AXSApplicationAccessibilitySetEnabled"))
        unsafeBitCast(symbol, to: SetAccessibilityEnabled.self)(enabled ? 1 : 0)
    }

    private func labels(in object: NSObject) -> [String] {
        elements(in: object).map { $0.accessibilityLabel ?? "" }
    }

    private func elements(in object: NSObject) -> [NSObject] {
        if object.accessibilityElementsHidden { return [] }
        if object.isAccessibilityElement { return [object] }
        let count = object.accessibilityElementCount()
        let children: [NSObject]
        if let elements = object.accessibilityElements as? [NSObject], !elements.isEmpty {
            children = elements
        } else if count > 0, count != NSNotFound {
            children = (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }
        } else if let view = object as? UIView {
            children = view.subviews.filter { !$0.isHidden }
        } else {
            children = []
        }
        return children.flatMap { elements(in: $0) }
    }

    /// What VoiceOver says on the run's row, drawn on an iPhone 17 Pro's
    /// screen.
    private func spokenRow(
        command: String = "ls", blocked: Bool = true, acted: Bool = true
    ) async throws -> String {
        try await drawnRow(command: command, blocked: blocked, acted: acted).label
    }

    /// The run's row as drawn: what VoiceOver says on it, and where it is.
    private func drawnRow(
        command: String = "ls", blocked: Bool = true, acted: Bool = true, cards: Int = 1
    ) async throws -> (label: String, frame: CGRect) {
        try setAccessibility(true)
        defer { try? setAccessibility(false) }
        let model = try model(command: command, blocked: blocked, acted: acted, cards: cards)
        if blocked {
            _ = try await blockedRow(model, cards: cards)
        } else {
            try await Task.sleep(for: .milliseconds(500))
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(
            rootView: FleetView().environment(model).environment(Machines(holding: model)))
        window.isHidden = false
        window.rootViewController?.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let found = elements(in: window)
        window.isHidden = true
        let title = try XCTUnwrap(model.fleet.first).title
        let row = try XCTUnwrap(
            found.first { ($0.accessibilityLabel ?? "").hasPrefix("\(title), ") },
            "no row: \(found.map { $0.accessibilityLabel ?? "" })")
        return (row.accessibilityLabel ?? "", row.accessibilityFrame)
    }

    private func liftedParent() async throws -> (label: String, actions: [String]) {
        try setAccessibility(true)
        defer { try? setAccessibility(false) }
        let model = try model(command: "ls\npwd", lifted: true)
        _ = try await blockedRow(model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: FleetView().environment(model).environment(Machines(holding: model)))
        window.isHidden = false
        defer { window.isHidden = true }
        window.rootViewController?.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let parent = try XCTUnwrap(elements(in: window).first { ($0.accessibilityLabel ?? "").hasPrefix("Parent, ") })
        return (parent.accessibilityLabel ?? "", (parent.accessibilityCustomActions ?? []).map(\.name))
    }

    func testAFinishedParentOffersToOpenItsChildsMultilineRequest() async throws {
        let parent = try await liftedParent()
        XCTAssertTrue(parent.label.contains("asks to run ls"), parent.label)
        XCTAssertTrue(parent.actions.contains("Open"), parent.actions.description)
    }

    func testALiftedApprovalSpeaksTheChildsWaitingTime() async throws {
        let parent = try await liftedParent()
        XCTAssertTrue(parent.label.hasSuffix("waiting 5 minutes"), parent.label)
    }

    /// The blocked row speaks the command's first line and nothing after it.
    func testTheDrawnBlockedRowSpeaksTheFirstLineOfItsCommand() async throws {
        let row = try await spokenRow(command: "git status\r\ngit push --force origin main")
        XCTAssertTrue(row.contains(", Waiting for you, Asks to run git status, "), row.debugDescription)
        XCTAssertFalse(row.contains("git push"), row.debugDescription)
    }

    /// A first line with nothing on it is no argument, as the chat's approval
    /// row speaks it, rather than an ask to run nothing (`Asks to run ,`).
    func testABlockedCommandWithABlankFirstLineIsSpokenAsTheToolAlone() async throws {
        let row = try await spokenRow(command: "\ngit push --force origin main")
        XCTAssertTrue(row.contains(", Asks to use Bash, "), row.debugDescription)
    }

    /// The row is one element framed by the row itself: a command far longer than
    /// the screen fades inside it rather than widening it.
    func testALongAskStaysInsideItsRowsFrame() async throws {
        let long = String(repeating: "make clean && make all -j8 ", count: 12)
        let row = try await drawnRow(command: long).frame
        let short = try await drawnRow(command: "ls").frame
        XCTAssertGreaterThanOrEqual(row.minX, 0, "\(row)")
        XCTAssertLessThanOrEqual(row.maxX, 402, "\(row)")
        XCTAssertEqual(row.height, short.height, accuracy: 0.5, "long \(row), short \(short)")
    }

    func testTheHomeShowsTheWaitingSessionOnceAboveTheTabs() async throws {
        try setAccessibility(true)
        defer { try? setAccessibility(false) }
        let model = try model()
        _ = try await blockedRow(model)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(
            rootView: FleetView().environment(model).environment(Machines(holding: model)))
        window.isHidden = false
        window.rootViewController?.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let found = elements(in: window)
        let names = found.map { $0.accessibilityLabel ?? "" }
        window.isHidden = true
        XCTAssertTrue(names.contains("Needs you, 1 session"), names.joined(separator: " | "))
        XCTAssertFalse(names.contains("1 waiting for you"), names.joined(separator: " | "))
        XCTAssertTrue(names.contains("Settings"))
    }

    /// The home's heading is its computer menu, then its status groups; a row
    /// names its computer by its everyday name, as the daemon says it.
    func testTheHomeIsHeadedByItsMenuAndARowNamesItsComputer() async throws {
        try setAccessibility(true)
        defer { try? setAccessibility(false) }
        let model = try model(cwd: "/Users/jordan/work")
        _ = try await blockedRow(model)
        // The computer's name arrives with a handshake, and a handshake holds
        // the screen as it is until the Mac answers a catch-up this test never
        // answers, so it comes once the row is drawn — as on a redial.
        let url = try XCTUnwrap(
            Bundle(for: type(of: self)).url(forResource: "minor-25-wire", withExtension: "json"))
        let wire = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
        model.connection.injectForTesting(try frame(try XCTUnwrap(wire["ccd_hello_ack"])))
        XCTAssertEqual(model.machineName, "Jordan’s Mac Studio")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(
            rootView: FleetView().environment(model).environment(Machines(holding: model)))
        window.isHidden = false
        window.rootViewController?.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let found = elements(in: window)
        let spoken = found.map { $0.accessibilityLabel ?? "" }.joined(separator: " | ")
        let headings = found.filter { $0.accessibilityTraits.contains(.header) }
            .map { $0.accessibilityLabel ?? "" }
        window.isHidden = true
        XCTAssertEqual(headings, ["All computers", "Needs you, 1 session"], spoken)
        XCTAssertTrue(spoken.contains(", on Mac Studio, "), spoken)
    }

    /// A live run in `/tmp/x`.
    private func liveRun(_ uid: String) throws -> SessionSummary {
        try JSONDecoder().decode(
            SessionSummary.self,
            from: Data(
                """
                {"session_uid":"\(uid)","session_id":"cc-1",
                 "cwd":"/tmp/x","lifecycle":"live","link":"attached","last_seq":0,
                 "created_at":"2026-10-28T10:00:00Z","updated_at":"\(Date().ISO8601Format())",
                 "blocked_on":[]}
                """.utf8))
    }

    /// Each row names its own computer, and a computer whose link drops while
    /// the screen is up says Offline on its own rows alone.
    func testEachCardNamesItsOwnComputerAndItsLink() async throws {
        try setAccessibility(true)
        defer { try? setAccessibility(false) }
        let pairing = PairingStore(ephemeral: true)
        for host in ["studio.example.net", "laptop.example.net"] {
            pairing.save(
                DaemonEndpoint(host: host, port: 8787, credential: .token(host), useTLS: false))
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fleet-machines-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let machines = Machines(
            pairing: pairing, cache: EventCache(root: root),
            settings: AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        for model in machines.models {
            model.connection.simulateConnectedForTesting()
            model.connection.simulateCapabilitiesForTesting(
                Capabilities(extra: ["session_uid": .bool(true)]), minor: 7)
        }
        let (studio, laptop) = (machines.models[0], machines.models[1])
        studio.adoptSummariesForTesting([
            try liveRun("01K8N0AAAAAAAAAAAAAAAAAAAA"), try liveRun("01K8N0CCCCCCCCCCCCCCCCCCCC"),
        ])
        laptop.adoptSummariesForTesting([try liveRun("01K8N0BBBBBBBBBBBBBBBBBBBB")])
        XCTAssertEqual(machines.fleet.count, 3)
        try await Task.sleep(for: .milliseconds(500))

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(
            rootView: FleetView().environment(machines.linkModel).environment(machines))
        window.isHidden = false
        defer { window.isHidden = true }
        func screen() async throws -> (cards: [String], spoken: String) {
            window.rootViewController?.view.layoutIfNeeded()
            try await Task.sleep(for: .seconds(2))
            let found = elements(in: window)
            let rows = found.map { $0.accessibilityLabel ?? "" }.filter { $0.contains(", on ") }
            return (rows, found.map { $0.accessibilityLabel ?? "" }.joined(separator: " | "))
        }

        let before = try await screen()
        XCTAssertEqual(before.cards.count, 3, before.spoken)
        XCTAssertEqual(before.cards.filter { $0.contains(", on studio.example.net") }.count, 2, before.spoken)
        XCTAssertEqual(before.cards.filter { $0.contains(", on laptop.example.net") }.count, 1, before.spoken)
        XCTAssertFalse(before.spoken.contains("Offline"), before.spoken)

        laptop.connection.setPhaseForTesting(.waiting(until: Date(), reason: "down"))
        let after = try await screen()
        XCTAssertTrue(after.cards.contains { $0.contains(", on laptop.example.net, Offline") }, after.spoken)
        let contact = try XCTUnwrap(laptop.connection.lastContactAt)
        let activity = try XCTUnwrap(laptop.fleet.first).lastActive
        let wait = Format.spokenDuration(contact.timeIntervalSince(activity))
        XCTAssertTrue(after.cards.contains { $0.hasSuffix("on laptop.example.net, Offline, waiting " + wait) }, after.spoken)
        XCTAssertFalse(
            after.cards.contains { $0.contains(", on studio.example.net, Offline") }, after.spoken)
    }

    /// A live home with no sessions is one instruction, with no second New
    /// Session button: the tab bar has it. The computer menu heads the screen,
    /// then the instruction's title.
    func testAnEmptyLiveFleetSaysItOnce() async throws {
        try setAccessibility(true)
        defer { try? setAccessibility(false) }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fleet-empty-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(cache: EventCache(root: root))
        model.connection.simulateConnectedForTesting()
        addTeardownBlock { @MainActor in model.scenePhaseChanged(to: .background) }
        model.connection.injectForTesting(
            try frame(.object(["type": .string("sessions"), "sessions": .array([])])))
        try await Task.sleep(for: .milliseconds(500))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(
            rootView: FleetView().environment(model).environment(Machines(holding: model)))
        window.isHidden = false
        window.rootViewController?.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let found = elements(in: window)
        let names = found.map { $0.accessibilityLabel ?? "" }
        let spoken = names.joined(separator: " | ")
        let headings = found.filter { $0.accessibilityTraits.contains(.header) }
            .map { $0.accessibilityLabel ?? "" }
        window.isHidden = true
        XCTAssertEqual(headings, ["All computers", "No sessions yet"], spoken)
        XCTAssertTrue(spoken.contains("It shows up here either way."), spoken)
        XCTAssertFalse(names.contains("Start an agent"), "no second New Session button: \(spoken)")
        XCTAssertFalse(spoken.contains("codeconnect "), spoken)
        XCTAssertFalse(spoken.contains("Nothing is waiting for you"), spoken)
        XCTAssertFalse(spoken.contains("Nothing running"), spoken)
        XCTAssertFalse(spoken.contains("No agents registered"), spoken)
        XCTAssertTrue(names.contains("Settings"), spoken)
    }

    /// How long the run has waited is a duration — "waiting 370 hours" — and
    /// never an age.
    func testTheBlockedRowSpeaksHowLongItHasWaited() async throws {
        let row = try await spokenRow()
        XCTAssertNotNil(row.range(of: #", waiting \d+ hours(,|$)"#, options: .regularExpression), row)
        XCTAssertFalse(row.contains(" ago"), row)
    }

    /// A run with nothing to show yet speaks no empty clause where its
    /// activity would be (`Idle, , control`).
    func testARowWithNoActivitySpeaksNoEmptyClause() async throws {
        let row = try await spokenRow(blocked: false, acted: false)
        XCTAssertFalse(row.components(separatedBy: ", ").contains(""), row.debugDescription)
    }

    /// When a run that is not waiting last did something is an age.
    func testARowNotWaitingSpeaksWhenItLastActed() async throws {
        let row = try await spokenRow(blocked: false)
        XCTAssertNotNil(
            row.range(of: #", last activity \d+ hours ago(,|$)"#, options: .regularExpression), row)
    }

    /// A run is as tall waiting on one card as on two, running or idle, so a
    /// run whose state changes moves nothing below it: the same mis-tap as a
    /// card changing place.
    func testARunKeepsItsHeightWhateverItIsDoing() async throws {
        let waiting = try await drawnRow(command: "git push --force origin main").frame
        let waitingOnTwo = try await drawnRow(command: "git push --force origin main", cards: 2).frame
        let running = try await drawnRow(blocked: false).frame
        let idle = try await drawnRow(blocked: false, acted: false).frame
        XCTAssertEqual(
            waitingOnTwo.height, waiting.height, accuracy: 0.5, "two cards \(waitingOnTwo), one \(waiting)")
        XCTAssertEqual(running.height, waiting.height, accuracy: 0.5, "running \(running), waiting \(waiting)")
        XCTAssertEqual(idle.height, waiting.height, accuracy: 0.5, "idle \(idle), waiting \(waiting)")
    }
}
