import Foundation

struct VercelSandbox: SandboxClient {
    let release: SandboxRelease
    let scope: SandboxProject
    var project: SandboxProject? { scope }
    private let headers: [String: String]
    private let limit: Int
    private static let host = "https://api.vercel.com"

    static func team(_ scopes: [JSON]) throws -> String {
        guard scopes.count == 1, let first = scopes.first, first["type"] as? String == "team",
              let team = first["teamId"] as? String, !team.isEmpty else {
            throw SandboxError.refused(403, "Choose a token scoped to exactly one team.")
        }
        return team
    }

    private static func tokenTeam(_ headers: [String: String]) async throws -> String {
        let result = try await SandboxHTTP.request(https(host + "/v5/user/tokens/current"), "GET", headers: headers)
        return try team(result.object("token").field("scopes"))
    }

    init(key: String, release: SandboxRelease, project: SandboxProject?, projectName: String = "codeconnect") async throws {
        self.release = release
        headers = ["Authorization": "Bearer " + key]
        let team = try await Self.tokenTeam(headers)
        let details = try await SandboxHTTP.request(https(Self.host + "/v2/teams/" + team), "GET", headers: headers)
        let plan = (details["billing"] as? JSON)?["plan"] as? String
        limit = Self.limit(plan)
        if let project {
            guard project.team == team else { throw SandboxError.refused(403, "This token belongs to a different team.") }
            scope = project
        } else {
            let url = try https(Self.host + "/v11/projects?teamId=" + team)
            let result = try await SandboxHTTP.request(url, "POST", headers: headers, body: ["name": projectName])
            scope = try SandboxProject(team: team, project: result.string("id"))
        }
    }

    static func limit(_ plan: String?) -> Int {
        plan == "pro" || plan == "enterprise" ? 86_400_000 : 2_700_000
    }

    func checkKey() async throws { _ = try await Self.tokenTeam(headers) }

    private func url(_ path: String) throws -> URL {
        try https(Self.host + path + (path.contains("?") ? "&" : "?") + "teamId=" + scope.team)
    }

    private func path(_ id: String) -> String { "/v2/sandboxes/\(id)?projectId=" + scope.project }

    private func active(_ row: JSON) throws -> ActiveSandbox {
        let routes: [JSON] = try row.field("routes")
        guard let route = routes.first(where: { $0["port"] as? Int == 8787 }) else { throw SandboxError.invalidResponse }
        let session = try row.object("session").string("id")
        return try ActiveSandbox(id: row.object("sandbox").string("name"), address: https(route.string("url")),
            headers: [:], commandURL: https(Self.host + "/v2/sandboxes/sessions/\(session)/cmd"), commandHeaders: [:], timerSeconds: min(limit, 14_400_000) / 1000)
    }

    func make(sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox {
        let name = "cc-" + sessionID
        let row = try await SandboxHTTP.request(url("/v3/sandboxes"), "POST", headers: headers, body: [
            "name": name, "projectId": scope.project, "ports": [8787],
            "resources": ["vcpus": size.cpus], "timeout": min(limit, 14_400_000),
            "persistent": true, "snapshotExpiration": 0, "keepLastSnapshots": ["count": 1],
        ])
        return try await finishMaking(name) {
            let box = try active(row)
            _ = try await command(release.install, in: box)
            try await startCCD(in: box, sessionID: sessionID, secret: secret, root: nil)
            return box
        }
    }

    func wake(_ id: String) async throws -> ActiveSandbox {
        try active(await SandboxHTTP.request(url(path(id) + "&resume=true"), "GET", headers: headers))
    }

    private func session(_ id: String) async throws -> JSON {
        try await SandboxHTTP.request(url(path(id)), "GET", headers: headers).object("session")
    }

    func pause(_ id: String) async throws {
        let sid = try await session(id).string("id")
        try await SandboxHTTP.request(url("/v2/sandboxes/sessions/\(sid)/stop"), "POST", headers: headers, body: [:])
    }

    static func extensionMS(age: Int, timeout: Int, limit: Int) -> Int {
        max(0, min(limit, age + 14_400_000) - timeout)
    }

    func setTimer(_ box: ActiveSandbox) async throws {
        _ = try await deadline(box)
    }

    func deadline(_ box: ActiveSandbox) async throws -> Date {
        let current = try await session(box.id)
        let sid = try current.string("id")
        let started: Int = try current.field("startedAt")
        let age = Int(Date.now.timeIntervalSince1970 * 1000) - started
        let timeout: Int = try current.field("timeout")
        let duration = Self.extensionMS(age: age, timeout: timeout, limit: limit)
        if duration > 0 {
            try await SandboxHTTP.request(url("/v2/sandboxes/sessions/\(sid)/extend-timeout"), "POST",
                                          headers: headers, body: ["duration": duration])
        }
        return Date(timeIntervalSince1970: Double(started + timeout + duration) / 1000)
    }

    func list() async throws -> [SandboxListing] {
        var result = [SandboxListing]()
        var cursor: String?
        repeat {
            let path = "/v2/sandboxes?project=" + scope.project + (cursor.map { "&cursor=" + $0 } ?? "")
            let page = try await SandboxHTTP.request(url(path), "GET", headers: headers)
            let rows: [JSON] = try page.field("sandboxes")
            result += try rows.map {
                let name = try $0.string("name")
                return try SandboxListing(id: name, name: name, state: $0.string("status"))
            }
            cursor = (page["pagination"] as? JSON)?["next"] as? String
        } while cursor != nil
        return result
    }

    func delete(_ id: String) async throws {
        try await SandboxHTTP.request(url(path(id) + "&deleteOrphanSnapshots=true"), "DELETE", headers: headers)
    }

    func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws {
        try await SandboxHTTP.request(url(box.commandURL.path), "POST", headers: headers, body: [
            "command": "setpriv", "args": ["--inh-caps=-all", "--ambient-caps=-all", "--", "ccd"],
            "env": sandboxEnvironment(sessionID, secret, root: root),
        ])
    }

    private func lines(_ path: String) async throws -> [JSON] {
        let (data, _) = try await SandboxHTTP.data(url(path), "GET", headers: headers)
        return try data.split(separator: 10).map {
            guard let row = try JSONSerialization.jsonObject(with: Data($0)) as? JSON else { throw SandboxError.invalidResponse }
            return row
        }
    }

    func command(_ script: String, in box: ActiveSandbox) async throws -> String {
        let path = box.commandURL.path
        let result = try await SandboxHTTP.request(url(path), "POST", headers: headers,
                                                  body: ["command": "bash", "args": ["-lc", script]])
        let command = try path + "/" + result.object("command").string("id")
        let wait = try await lines(command + "?wait=true")
        guard let code = (wait.last?["command"] as? JSON)?["exitCode"] as? Int else { throw SandboxError.invalidResponse }
        let text = try await lines(command + "/logs").compactMap { $0["data"] as? String }.joined()
        guard code == 0 else { throw SandboxError.refused(code, text) }
        return text
    }
}
