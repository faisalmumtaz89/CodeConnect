import XCTest
@testable import CodeConnectKit

/// A sandbox's sign-in on the wire (minor 96): what a device is told and what it says.
final class SandboxSignInTests: XCTestCase {
    private func decode(_ json: String) throws -> ServerMessage {
        try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8))
    }

    private func encoded(_ message: ClientMessage) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as! [String: Any]
    }

    /// **Every step ccd names decodes, with the fields a device draws.** Claude's waiting step carries its link and
    /// needs a code; Codex's carries its link, its code and the time left.
    func testEveryStepDecodes() throws {
        let steps = ["waiting", "checking", "signed_in", "failed", "cancelled", "expired"]
        for step in steps {
            guard case .sandboxSignIn(let state) = try decode(#"{"type":"sandbox_sign_in","agent":"claude","step":"\#(step)"}"#) else {
                return XCTFail(step)
            }
            XCTAssertEqual(state.step.rawValue, step == "signed_in" ? "signed_in" : step)
            XCTAssertEqual(state.agent, "claude")
            XCTAssertFalse(state.needsCode)
            XCTAssertNil(state.link)
        }
        guard case .sandboxSignIn(let claude) = try decode(
            #"{"type":"sandbox_sign_in","agent":"claude","step":"waiting","link":"https://claude.ai/oauth/authorize?x=1","needs_code":true}"#
        ) else { return XCTFail("claude") }
        XCTAssertEqual(claude.link, URL(string: "https://claude.ai/oauth/authorize?x=1"))
        XCTAssertTrue(claude.needsCode)
        guard case .sandboxSignIn(let codex) = try decode(
            #"{"type":"sandbox_sign_in","agent":"codex","step":"waiting","link":"https://auth.openai.com/codex/device","user_code":"ABCD-EFGH","seconds_left":899}"#
        ) else { return XCTFail("codex") }
        XCTAssertEqual(codex.userCode, "ABCD-EFGH")
        XCTAssertEqual(codex.secondsLeft, 899)
        XCTAssertFalse(codex.needsCode)
        guard case .sandboxSignIn(let done) = try decode(
            #"{"type":"sandbox_sign_in","agent":"codex","step":"signed_in","email":"a@example.test"}"#
        ) else { return XCTFail("done") }
        XCTAssertEqual(done, SandboxSignInState(agent: "codex", step: .signedIn, email: "a@example.test"))
        guard case .sandboxSignIn(let failed) = try decode(
            #"{"type":"sandbox_sign_in","agent":"claude","step":"failed","message":"Couldn't log in: That code wasn't accepted."}"#
        ) else { return XCTFail("failed") }
        XCTAssertEqual(failed.message, "Couldn't log in: That code wasn't accepted.")
    }

    /// **The three messages encode as ccd reads them.** `again` is sent only when set.
    func testTheThreeMessagesEncodeAsCcdReadsThem() throws {
        let start = try encoded(.sandboxSignIn(agent: "claude", again: false))
        XCTAssertEqual(start["type"] as? String, "sandbox_sign_in")
        XCTAssertEqual(start["agent"] as? String, "claude")
        XCTAssertNil(start["again"])
        XCTAssertEqual(try encoded(.sandboxSignIn(agent: "codex", again: true))["again"] as? Bool, true)
        let code = try encoded(.sandboxSignInCode(SandboxSignInCode("abc#def")))
        XCTAssertEqual(code["type"] as? String, "sandbox_sign_in_code")
        XCTAssertEqual(code["code"] as? String, "abc#def")
        XCTAssertEqual(try encoded(.cancelSandboxSignIn)["type"] as? String, "cancel_sandbox_sign_in")
    }

    /// **The code prints as nothing anywhere.** Not in a description, a debug description, a dump or an interpolation
    /// of the message that carries it.
    func testTheCodeNeverPrints() throws {
        let marker = "MARKER-CODE#MARKER-STATE"
        let message = ClientMessage.sandboxSignInCode(SandboxSignInCode(marker))
        var dumped = ""
        dump(message, to: &dumped)
        for text in [String(describing: message), String(reflecting: message), "\(message)", dumped,
                     String(describing: SandboxSignInCode(marker)), String(reflecting: SandboxSignInCode(marker))] {
            XCTAssertFalse(text.contains("MARKER"), text)
        }
    }

    /// **The sign-in's state is held in memory and dropped with the connection; the calls send what ccd reads.** A frame
    /// is kept as the latest; the code is delivered once to the send, which is not kept; stopping clears the state.
    @MainActor
    func testAFrameIsKeptAndDroppedWithTheConnection() async throws {
        let connection = DaemonConnection()
        connection.simulateConnectedForTesting()
        var sent: [ClientMessage] = []
        connection.sendStub = { sent.append($0) }
        XCTAssertNil(connection.sandboxSignIn)
        try await connection.startSandboxSignIn(agent: "claude", again: true)
        try await connection.submitSandboxSignInCode("abc#def")
        try await connection.cancelSandboxSignIn()
        guard case .sandboxSignIn("claude", true) = sent[0], case .sandboxSignInCode = sent[1],
              case .cancelSandboxSignIn = sent[2] else { return XCTFail("\(sent)") }
        for bad in ["", "two\nlines"] {
            do { try await connection.submitSandboxSignInCode(bad); XCTFail("accepted \(bad)") } catch {}
        }
        connection.injectForTesting(try decode(#"{"type":"sandbox_sign_in","agent":"claude","step":"waiting","link":"https://claude.ai/x","needs_code":true}"#))
        XCTAssertEqual(connection.sandboxSignIn?.step, .waiting)
        connection.injectForTesting(try decode(#"{"type":"sandbox_sign_in","agent":"claude","step":"checking"}"#))
        XCTAssertEqual(connection.sandboxSignIn?.step, .checking)
        XCTAssertNil(connection.sandboxSignIn?.link)
        connection.stop()
        XCTAssertNil(connection.sandboxSignIn)
    }
}
