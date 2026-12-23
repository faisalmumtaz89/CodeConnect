import Foundation

struct E2B: SandboxClient {
    let key: String
    let release: SandboxRelease
    private var headers: [String: String] { ["X-API-Key": key] }

    @discardableResult
    private func api(_ method: String, _ path: String, _ body: JSON? = nil) async throws -> JSON {
        try await SandboxHTTP.request(https("https://api.e2b.app" + path), method, headers: headers, body: body)
    }

    private func page(_ path: String) async throws -> ([JSON], String?) {
        let (data, response) = try await SandboxHTTP.data(https("https://api.e2b.app" + path), "GET", headers: headers)
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [JSON] else { throw SandboxError.invalidResponse }
        return (rows, response.value(forHTTPHeaderField: "X-Next-Token"))
    }

    func list() async throws -> [SandboxListing] {
        var result = [SandboxListing]()
        var next: String?
        repeat {
            let (rows, cursor) = try await page("/v2/sandboxes?state=running,paused&limit=100" + (next.map { "&nextToken=" + $0 } ?? ""))
            for row in rows {
                guard let name = (row["metadata"] as? JSON)?["name"] as? String else { continue }
                result.append(try SandboxListing(id: row.string("sandboxID"), name: name, state: row.string("state")))
            }
            next = cursor
        } while next != nil
        return result
    }

    func checkKey() async throws {
        _ = try await page("/v2/sandboxes?limit=1")
        _ = try await template(SandboxSize())
    }

    private func template(_ size: SandboxSize) async throws -> String {
        let version = release.version.replacingOccurrences(of: ".", with: "-")
        let name = "cc-\(version)-\(size.cpus)c-\(size.memoryMB)m"
        let existing = try await page("/templates").0.first { ($0["aliases"] as? [String])?.contains(name) == true }
        if let existing, existing["buildStatus"] as? String == "ready" { return try existing.string("templateID") }
        let build = try await api("POST", "/v3/templates", ["name": name, "cpuCount": size.cpus, "memoryMB": size.memoryMB])
        let id = try build.string("templateID")
        let path = try "/templates/\(id)/builds/" + build.string("buildID")
        let install = release.recipe(root: true)
        let script = """
            id user || useradd -m user
            \(install)
            apt-get install -y --no-install-recommends sudo
            echo 'user ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/user
            """
        try await api("POST", "/v2" + path, ["fromImage": "debian:trixie-slim", "steps": [["type": "RUN", "args": [script, "root"]]]])
        for _ in 0..<300 {
            try await Task.sleep(for: .seconds(3))
            let result = try await api("GET", path + "/status")
            switch try result.string("status") {
            case "ready": return id
            case "error": throw SandboxError.refused(400, String(describing: result["reason"] ?? "Template build failed."))
            default: continue
            }
        }
        throw SandboxError.timeout
    }

    /// The create and connect responses enforce the account limit. A timeout change alone silently clamps.
    private func start(_ path: String, _ parameters: JSON) async throws -> (JSON, Int) {
        var body = parameters
        var timeout = 14400
        for attempt in 0..<10 {
            do {
                body["timeout"] = timeout
                return (try await api("POST", path, body), timeout)
            } catch SandboxError.refused(400, let message, _) where message.contains("Timeout cannot be greater than 1 hour") && attempt == 0 {
                timeout = 3600
            } catch SandboxError.refused(409, _, let code) where path.hasSuffix("/connect") && attempt < 9 {
                if code == "sandbox_snapshot_guest_agent_unresponsive" { body["memory"] = false }
                try await Task.sleep(for: .seconds(2))
            }
        }
        throw SandboxError.timeout
    }

    private func active(_ row: JSON, timeout: Int) throws -> ActiveSandbox {
        let id = try row.string("sandboxID")
        let domain = row["domain"] as? String ?? "e2b.app"
        return try ActiveSandbox(id: id, address: https("https://8787-\(id).\(domain)"),
            headers: ["e2b-traffic-access-token": row.string("trafficAccessToken")],
            commandURL: https("https://sandbox.\(domain)/process.Process/Start"),
            commandHeaders: ["E2b-Sandbox-Id": id, "E2b-Sandbox-Port": "49983",
                             "X-Access-Token": row.string("envdAccessToken"),
                             "Authorization": "Basic " + Data("user:".utf8).base64EncodedString(),
                             "Content-Type": "application/connect+json", "Connect-Protocol-Version": "1"], timerSeconds: timeout)
    }

    func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox {
        let (row, timeout) = try await start("/v2/sandboxes", ["templateID": template(size), "metadata": ["name": name],
            "autoPause": true, "autoResume": ["enabled": false], "network": ["allowPublicTraffic": false]])
        return try await finishMaking(row.string("sandboxID")) {
            let box = try active(row, timeout: timeout)
            try await startCCD(in: box, sessionID: sessionID, secret: secret, root: nil)
            return box
        }
    }

    func wake(_ id: String) async throws -> ActiveSandbox {
        let (row, timeout) = try await start("/v2/sandboxes/\(id)/connect", [:])
        return try active(row, timeout: timeout)
    }

    func pause(_ id: String) async throws {
        for attempt in 0..<5 {
            do {
                try await api("POST", "/sandboxes/\(id)/pause")
                return
            } catch SandboxError.refused(503, _, _) where attempt < 4 { try await Task.sleep(for: .seconds(3)) }
        }
    }

    func deadline(_ box: ActiveSandbox) async throws -> Date {
        try await setTimer(box)
        let end = try await api("GET", "/sandboxes/\(box.id)").string("endAt")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        guard let date = formatter.date(from: end) ?? ISO8601DateFormatter().date(from: end) else {
            throw SandboxError.invalidResponse
        }
        return date
    }

    func setTimer(_ box: ActiveSandbox) async throws {
        try await api("POST", "/sandboxes/\(box.id)/timeout", ["timeout": box.timerSeconds])
    }

    func delete(_ id: String) async throws { try await api("DELETE", "/sandboxes/" + id) }

    func command(_ script: String, in box: ActiveSandbox) async throws -> String {
        try await process(script, in: box, environment: [:], background: false)
    }

    func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {
        _ = try await process("exec ccd >$HOME/ccd.log 2>&1", in: box,
                              environment: sandboxEnvironment(sessionID, secret, root: root), background: true)
    }

    /// Connect streaming JSON. Omit Connect-Timeout-Ms so envd doesn't kill ccd after a minute.
    private func process(_ script: String, in box: ActiveSandbox, environment: [String: String], background: Bool) async throws -> String {
        let process: JSON = ["cmd": "/bin/bash", "args": ["-lc", script], "envs": environment]
        let payload = try JSONSerialization.data(withJSONObject: ["process": process, "stdin": false])
        var request = URLRequest(url: box.commandURL, timeoutInterval: 900)
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = box.commandHeaders
        request.httpBody = Data([0]) + withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) } + payload
        let (bytes, response) = try await SandboxHTTP.shared.bytes(for: request)
        defer { bytes.task.cancel() }
        var buffer = Data()
        var output = Data()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        for try await byte in bytes {
            buffer.append(byte)
            guard status == 200, buffer.count >= 5 else { continue }
            let length = buffer[1...4].reduce(0) { $0 * 256 + Int($1) }
            guard buffer.count == length + 5 else { continue }
            guard let frame = try JSONSerialization.jsonObject(with: buffer.dropFirst(5)) as? JSON else { throw SandboxError.invalidResponse }
            buffer.removeAll(keepingCapacity: true)
            if let error = frame["error"] as? JSON { throw SandboxError.refused(status, try error.string("message")) }
            guard let event = frame["event"] as? JSON else { continue }
            if background, event["start"] != nil { return "" }
            if let chunk = event["data"] as? [String: String] {
                for key in ["stdout", "stderr"] {
                    if let encoded = chunk[key], let data = Data(base64Encoded: encoded) { output.append(data) }
                }
            }
            if let end = event["end"] as? JSON {
                let text = String(decoding: output, as: UTF8.self)
                let code = end["exitCode"] as? Int ?? 0
                guard code == 0, end["error"] == nil else { throw SandboxError.refused(code, text) }
                return text
            }
        }
        throw SandboxError.refused(status, String(decoding: buffer, as: UTF8.self))
    }
}
