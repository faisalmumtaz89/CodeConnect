import XCTest
@testable import CodeConnectKit

/// A sandbox's sign-in on the wire (minor 102): what a sandbox says of it, and what its session's home is asked for.
final class SandboxSignInTests: XCTestCase {
    private func decode(_ json: String) throws -> ServerMessage {
        try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8))
    }

    /// **Every step ccd names decodes, and one it does not know reads as signed in**, which asks for nothing.
    func testEveryStepDecodes() throws {
        for (word, step) in [("signed_in", SandboxSignInStep.signedIn), ("expired", .expired), ("later", .signedIn)] {
            guard case .sandboxSignIn(let state) = try decode(#"{"type":"sandbox_sign_in","agent":"codex","step":"\#(word)"}"#) else {
                return XCTFail(word)
            }
            XCTAssertEqual(state, SandboxSignInState(agent: "codex", step: step))
        }
    }

    /// **Home is asked in the words ccd reads**, with the way to the sandbox.
    func testTheAskEncodesAsCcdReadsIt() throws {
        let reach = SandboxReach(address: URL(string: "https://8787-sbx-1.example")!, headers: ["traffic": "token"], secret: "s3cret")
        let said = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(ClientMessage.signInSandbox(moveID: "m", sessionUID: "UID1", reach: reach))) as! NSDictionary
        XCTAssertEqual(said, [
            "type": "sign_in_sandbox", "move_id": "m", "session_uid": "UID1", "address": "https://8787-sbx-1.example",
            "headers": ["traffic": "token"], "secret": "s3cret",
        ])
    }

    /// **The sign-in's state is held in memory and dropped with the connection.**
    @MainActor
    func testAFrameIsKeptAndDroppedWithTheConnection() throws {
        let connection = DaemonConnection()
        connection.simulateConnectedForTesting()
        XCTAssertNil(connection.sandboxSignIn)
        connection.injectForTesting(try decode(#"{"type":"sandbox_sign_in","agent":"codex","step":"signed_in","due":true}"#))
        XCTAssertEqual(connection.sandboxSignIn, SandboxSignInState(agent: "codex", step: .signedIn, due: true))
        connection.injectForTesting(try decode(#"{"type":"sandbox_sign_in","agent":"claude","step":"signed_in"}"#))
        XCTAssertEqual(connection.sandboxSignIn?.step, .signedIn)
        connection.stop()
        XCTAssertNil(connection.sandboxSignIn)
    }
}
