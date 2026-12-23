import XCTest

@testable import CodeConnectKit

final class ProviderHandoffTests: XCTestCase {
    private func json(_ message: ClientMessage) throws -> [String: String] {
        let data = try JSONEncoder().encode(message)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
    }

    func testTheTwoRequestsAreSentAsTheComputerReadsThem() throws {
        XCTAssertEqual(
            try json(.previewHandoff(session: "s1", requestID: "r1", agent: "codex", model: "gpt-6-luna")),
            ["type": "preview_handoff", "session_id": "s1", "request_id": "r1", "agent": "codex", "model": "gpt-6-luna"])
        XCTAssertEqual(
            try json(
                .confirmHandoff(
                    session: "s1", requestID: "r2", agent: "qwen-code", model: "m", token: "t", brief: "the brief")),
            [
                "type": "confirm_handoff", "session_id": "s1", "request_id": "r2", "agent": "qwen-code", "model": "m",
                "token": "t", "brief": "the brief",
            ])
    }

    func testTheCancelIsSentAsTheComputerReadsIt() throws {
        XCTAssertEqual(
            try json(.cancelHandoff(requestID: "r3", token: "t")),
            ["type": "cancel_handoff", "request_id": "r3", "token": "t"])
    }

    func testAResultIsReadByItsStatus() throws {
        func result(_ body: String) throws -> HandoffResult {
            try JSONDecoder().decode(HandoffResult.self, from: Data(body.utf8))
        }
        XCTAssertEqual(
            try result(#"{"status":"preview","token":"t","brief":"b","mode":"default","omitted":true}"#),
            .preview(token: "t", brief: "b", mode: "default", omitted: true))
        XCTAssertEqual(
            try result(#"{"status":"preview","token":"t","brief":"b","omitted":false}"#),
            .preview(token: "t", brief: "b", mode: nil, omitted: false))
        XCTAssertEqual(
            try result(#"{"status":"started","session_uid":"u","cwd":"/p"}"#), .started(sessionUID: "u", cwd: "/p"))
        XCTAssertEqual(
            try result(#"{"status":"uncertain","session_uid":"u","detail":"d"}"#), .uncertain(sessionUID: "u", detail: "d"))
        XCTAssertEqual(try result(#"{"status":"refused","detail":"why"}"#), .refused(detail: "why"))
        XCTAssertEqual(try result(#"{"status":"later"}"#), .unknown(status: "later"))
    }

    @MainActor
    func testNoRequestLeavesWithoutTheCapability() async throws {
        let connection = DaemonConnection()
        connection.simulateCapabilitiesForTesting(Capabilities(), minor: 89)
        connection.simulateConnectedForTesting()
        var sent: [ClientMessage] = []
        connection.sendStub = { sent.append($0) }
        do {
            _ = try await connection.previewHandoff(session: "s1", agent: .codex, model: "m")
            XCTFail("a computer that does not advertise provider_handoff must not be asked")
        } catch let error as ConnectionError {
            guard case .incompatible = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(sent.isEmpty)
    }

    /// The answer is the one for the request that asked: its own id, its own session.
    @MainActor
    func testTheAnswerReachesTheRequestThatAskedAndNoOther() async throws {
        let connection = DaemonConnection()
        connection.simulateCapabilitiesForTesting(
            Capabilities(extra: ["provider_handoff": .bool(true)]), minor: 89)
        connection.simulateConnectedForTesting()
        var sent: [ClientMessage] = []
        connection.sendStub = { sent.append($0) }
        let asked = Task { try await connection.previewHandoff(session: "s1", agent: .codex, model: "m") }
        while sent.isEmpty { await Task.yield() }
        guard case .previewHandoff("s1", let id, "codex", "m") = sent[0] else { return XCTFail("\(sent)") }
        func answer(session: String, request: String) throws {
            let body =
                #"{"type":"handoff_result","session_id":"\#(session)","request_id":"\#(request)","result":{"status":"refused","detail":"why"}}"#
            connection.injectForTesting(try JSONDecoder().decode(ServerMessage.self, from: Data(body.utf8)))
        }
        try answer(session: "other", request: id)
        try answer(session: "s1", request: "another-request")
        try answer(session: "s1", request: id)
        let result = try await asked.value
        XCTAssertEqual(result, .refused(detail: "why"))
    }

    @MainActor
    private func connected() -> DaemonConnection {
        let connection = DaemonConnection()
        connection.simulateCapabilitiesForTesting(Capabilities(extra: ["provider_handoff": .bool(true)]), minor: 89)
        connection.simulateConnectedForTesting()
        return connection
    }

    @MainActor
    private func answer(_ connection: DaemonConnection, session: String, request: String, detail: String) throws {
        let body =
            #"{"type":"handoff_result","session_id":"\#(session)","request_id":"\#(request)","result":{"status":"refused","detail":"\#(detail)"}}"#
        connection.injectForTesting(try JSONDecoder().decode(ServerMessage.self, from: Data(body.utf8)))
    }

    /// A cancel names no session; the computer answers it with the old session's, or with none when it holds no such
    /// summary.
    @MainActor
    func testACancelIsAnsweredWhateverSessionTheComputerNamesOrNone() async throws {
        let connection = connected()
        var sent: [ClientMessage] = []
        connection.sendStub = { sent.append($0) }
        for (index, session) in ["s1", ""].enumerated() {
            let asked = Task { try await connection.cancelHandoff(token: "t") }
            while sent.count <= index { await Task.yield() }
            guard case .cancelHandoff(let id, "t") = sent[index] else { return XCTFail("\(sent)") }
            try answer(connection, session: session, request: id, detail: "Cancelled.")
            let result = try await asked.value
            XCTAssertEqual(result, .refused(detail: "Cancelled."))
        }
    }

    /// A summary is asked for and answered quickly; a confirmed one waits as long as its reply runs.
    @MainActor
    func testAConfirmationWaitsForItsAnswerWhereASummaryAskedForDoesNot() async throws {
        let shortened = DaemonConnection.handoffTimeout
        DaemonConnection.handoffTimeout = .milliseconds(100)
        defer { DaemonConnection.handoffTimeout = shortened }
        let connection = connected()
        var sent: [ClientMessage] = []
        connection.sendStub = { sent.append($0) }
        let previewing = Task { try await connection.previewHandoff(session: "s1", agent: .codex, model: "m") }
        do {
            _ = try await previewing.value
            XCTFail("a summary nobody answers is given up")
        } catch ConnectionError.sentButUnanswered {}
        sent = []
        let confirming = Task {
            try await connection.confirmHandoff(session: "s1", agent: .codex, model: "m", token: "t", brief: "b")
        }
        while sent.isEmpty { await Task.yield() }
        guard case .confirmHandoff(_, let id, _, _, _, _) = sent[0] else { return XCTFail("\(sent)") }
        try await Task.sleep(for: .milliseconds(600))
        try answer(connection, session: "s1", request: id, detail: "Cancelled.")
        let result = try await confirming.value
        XCTAssertEqual(result, .refused(detail: "Cancelled."))
    }

    /// A message to an agent whose sandbox may first install its version is waited for as long as that takes.
    @MainActor
    func testAMessageThatMayInstallInTheSandboxWaitsForItsAnswer() async throws {
        let shortened = DaemonConnection.handoffTimeout
        DaemonConnection.handoffTimeout = .milliseconds(100)
        defer { DaemonConnection.handoffTimeout = shortened }
        let connection = connected()
        connection.simulateCapabilitiesForTesting(
            Capabilities(canApproveReliably: true, sendText: true, extra: ["codex_compose": .bool(true)]), minor: Wire.workspaceMinor)
        connection.sendStub = { _ in }
        let asked = ContinuousClock.now
        do {
            _ = try await connection.compose(session: "s1", requestID: "r", text: "go", payloadHash: "h", mayInstall: true)
            XCTFail("nobody answered")
        } catch ConnectionError.sentButUnanswered {}
        XCTAssertLessThan(ContinuousClock.now - asked, .seconds(5), "it waits as long as handoffTimeout says")
    }
}
