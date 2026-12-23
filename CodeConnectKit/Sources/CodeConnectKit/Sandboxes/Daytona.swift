import Foundation

struct Daytona: SandboxClient {
    let key: String
    let release: SandboxRelease
    private var headers: [String: String] { ["Authorization": "Bearer " + key] }

    @discardableResult
    private func api(_ method: String, _ path: String = "", _ body: JSON? = nil) async throws -> JSON {
        try await SandboxHTTP.request(https("https://app.daytona.io/api/sandbox" + path), method, headers: headers, body: body)
    }

    func checkKey() async throws { try await api("GET", "?limit=1") }

    func list() async throws -> [SandboxListing] {
        var result = [SandboxListing]()
        var cursor: String?
        repeat {
            let page = try await api("GET", cursor.map { "?cursor=" + $0 } ?? "")
            let rows: [JSON] = try page.field("items")
            result += try rows.map { try SandboxListing(id: $0.string("id"), name: $0.string("name"), state: $0.string("state")) }
            cursor = page["nextCursor"] as? String
        } while cursor?.isEmpty == false
        return result
    }

    func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox {
        let row = try await api("POST", "", [
            "name": name, "public": false, "autoStopInterval": 240,
            "buildInfo": ["dockerfileContent": "FROM " + release.image + "\n"],
            "cpu": size.cpus, "memory": size.memoryMB / 1024, "disk": size.diskGB,
            "env": sandboxEnvironment(sessionID, secret),
        ])
        let id = try row.string("id")
        return try await finishMaking(id) { try await active(id) }
    }

    private func wait(_ id: String, until state: String) async throws -> JSON {
        var needsStart = state == "started"
        for _ in 0..<300 {
            let row = try await api("GET", "/" + id)
            switch try row.string("state") {
            case state: return row
            case "stopped" where needsStart, "archived" where needsStart:
                try await api("POST", "/\(id)/start")
                needsStart = false
            case "error", "build_failed":
                throw SandboxError.refused(409, row["errorReason"] as? String ?? "The sandbox could not start.")
            default: try await Task.sleep(for: .seconds(3))
            }
        }
        throw SandboxError.timeout
    }

    private func active(_ id: String) async throws -> ActiveSandbox {
        let row = try await wait(id, until: "started")
        let preview = try await api("GET", "/\(id)/ports/8787/preview-url")
        return try ActiveSandbox(id: id, address: https(preview.string("url")),
            headers: ["x-daytona-preview-token": preview.string("token"), "X-Daytona-Skip-Preview-Warning": "true"],
            commandURL: https(row.string("toolboxProxyUrl")).appending(path: id + "/process"), commandHeaders: headers, timerSeconds: 14400)
    }

    func wake(_ id: String) async throws -> ActiveSandbox {
        let row = try await api("GET", "/" + id)
        if try row.string("state") == "error" {
            guard row["recoverable"] as? Bool == true else { throw SandboxError.gone(.daytona) }
            try await api("POST", "/\(id)/recover")
        }
        return try await active(id)
    }

    func pause(_ id: String) async throws {
        try await api("POST", "/\(id)/stop")
        _ = try await wait(id, until: "stopped")
    }

    func setTimer(_ box: ActiveSandbox) async throws { try await api("POST", "/\(box.id)/last-activity") }
    func delete(_ id: String) async throws { try await api("DELETE", "/" + id) }

    func command(_ script: String, in box: ActiveSandbox) async throws -> String {
        let result = try await SandboxHTTP.request(box.commandURL.appending(path: "execute"), "POST", headers: box.commandHeaders,
                                                   body: ["command": "bash -lc " + Shell.quoted(script), "timeout": 900])
        let output = try result.string("result")
        let code: Int = try result.field("exitCode")
        guard code == 0 else { throw SandboxError.refused(code, output) }
        return output
    }

    func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {
        // The image and toolbox share the sandbox environment, which a moving session's state root joins.
        let session = box.commandURL.appending(path: "session")
        let id = UUID().uuidString
        let start = root.map { "CODECONNECT_HOME=\(Shell.quoted($0)) exec ccd" } ?? "exec ccd"
        try await SandboxHTTP.request(session, "POST", headers: box.commandHeaders, body: ["sessionId": id])
        try await SandboxHTTP.request(session.appending(path: id + "/exec"), "POST", headers: box.commandHeaders,
                                      body: ["command": start, "runAsync": true])
    }
}
