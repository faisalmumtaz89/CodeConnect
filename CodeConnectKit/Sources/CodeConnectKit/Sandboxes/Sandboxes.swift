import Foundation

public enum SandboxProvider: String, Codable, CaseIterable, Sendable {
    case e2b, daytona, vercel

    public func client(key: String, release: SandboxRelease, project: SandboxProject? = nil) async throws -> any SandboxClient {
        switch self {
        case .e2b: return E2B(key: key, release: release)
        case .daytona: return Daytona(key: key, release: release)
        case .vercel: return try await VercelSandbox(key: key, release: release, project: project)
        }
    }
}

/// The app release supplies the published image and the matching ops/sandbox files.
public struct SandboxRelease: Sendable {
    public let version: String
    let image: String
    let installer: Data
    let versions: Data

    public init(version: String, image: String, installer: Data, versions: Data) {
        self.version = version
        self.image = image
        self.installer = installer
        self.versions = versions
    }

    var install: String { recipe(root: false) }

    /// The Mac release a sandbox installs, the workspace version of `mac/Cargo.toml` (the iPhone app's own version runs on
    /// another track). The release process raises it with the workspace version; a test fails when they differ.
    static let version = "0.19.85"

    /// The release this app is: its version, the image published for it on GitHub's registry, and the installer and
    /// versions of `ops/sandbox` bundled with it (the Kit's resources). Empty files when a build bundles none.
    public static func app() -> SandboxRelease {
        let version = SandboxRelease.version
        let own = Bundle.module
        func file(_ name: String) -> Data { (own.url(forResource: name, withExtension: nil)).flatMap { try? Data(contentsOf: $0) } ?? Data() }
        return SandboxRelease(
            version: version, image: "ghcr.io/faisalmumtaz89/codeconnect/sandbox:\(version)", installer: file("sandbox-install.sh"),
            versions: file("sandbox-versions"))
    }

    func recipe(root: Bool) -> String {
        let command = root ? "bash" : "sudo bash"
        let account = root ? "user" : #""$(id -un)""#
        return """
        set -eu
        d=$(mktemp -d)
        trap 'rm -rf "${d:?}"' EXIT
        echo \(installer.base64EncodedString()) | base64 -d > "$d/install.sh"
        echo \(versions.base64EncodedString()) | base64 -d > "$d/versions"
        \(command) "$d/install.sh" \(Shell.quoted(version)) \(account)
        """
    }
}

public struct SandboxListing: Sendable {
    public let id: String
    public let name: String
    public let state: String

    /// The session CodeConnect made it for (`SandboxRecord.name`), or nil when something else made it.
    var sessionID: String? {
        ["cc-", "ccw-"].first(where: name.hasPrefix).map { String(name.dropFirst($0.count)) }
    }
}

/// Connection credentials belong only to this start. Only the record goes to Keychain.
public struct ActiveSandbox: Sendable {
    public let id: String
    public let address: URL
    public let headers: [String: String]
    let commandURL: URL
    let commandHeaders: [String: String]
    public let timerSeconds: Int
}

public protocol SandboxClient: Sendable {
    var release: SandboxRelease { get }
    var project: SandboxProject? { get }
    func checkKey() async throws
    func make(name: String, sessionID: String, secret: String, size: SandboxSize) async throws -> ActiveSandbox
    func wake(_ id: String) async throws -> ActiveSandbox
    func pause(_ id: String) async throws
    func setTimer(_ box: ActiveSandbox) async throws
    func deadline(_ box: ActiveSandbox) async throws -> Date
    func command(_ script: String, in box: ActiveSandbox) async throws -> String
    /// `root`: the state root the session's home keeps (minor 94), which a sandbox's daemon keeps too.
    func startCCD(in box: ActiveSandbox, sessionID: String, secret: String, root: String?) async throws
    func list() async throws -> [SandboxListing]
    func delete(_ id: String) async throws
}

extension SandboxClient {
    public func deadline(_ box: ActiveSandbox) async throws -> Date {
        let start = Date.now
        try await setTimer(box)
        return start.addingTimeInterval(TimeInterval(box.timerSeconds))
    }

    public var project: SandboxProject? { nil }

    /// Until setup succeeds the caller has no record to use for cleanup.
    func finishMaking(_ id: String, setup: () async throws -> ActiveSandbox) async throws -> ActiveSandbox {
        do {
            return try await setup()
        } catch {
            // Deletion must still run if the caller cancelled setup. Preserve the original failure.
            await Task { try? await delete(id) }.value
            throw error
        }
    }

    /// Call before opening the socket, including after wake. A running sandbox may have lost its process.
    public func connect<T>(_ box: ActiveSandbox, record: SandboxRecord,
                           open: (ActiveSandbox) async throws -> T) async throws -> T {
        guard record.id == box.id, record.project == project else { throw SandboxError.invalidResponse }
        let line = try await command("ccd --version", in: box)
        guard let version = line.split(whereSeparator: { $0.isWhitespace }).dropFirst().first else { throw SandboxError.invalidResponse }
        if String(version).compare(release.version, options: .numeric) == .orderedAscending {
            _ = try await command(release.install, in: box)
            _ = try await command(stopCCD, in: box)
        } else {
            do { return try await open(box) }
            catch { try Task.checkCancellation() }
        }
        try await startCCD(in: box, sessionID: record.sessionID, secret: record.secret, root: record.root)
        return try await open(box)
    }
}

/// Stops a sandbox's ccd and waits until its port is free. E2B reaches a local port through a socat of its own, which
/// ends up to a second after the ccd: one started before that is never reached.
let stopCCD = """
if pid=$(pgrep -x ccd); then
  kill $pid
  while kill -0 $pid 2>/dev/null || pgrep -f '^socat .*:8787' >/dev/null; do sleep 0.1; done
fi
"""

func sandboxEnvironment(_ sessionID: String, _ secret: String, root: String? = nil) -> [String: String] {
    var environment = ["CODECONNECT_SANDBOX_SESSION": sessionID, "CODECONNECT_SANDBOX_SECRET": secret]
    environment["CODECONNECT_HOME"] = root
    return environment
}

enum SandboxError: LocalizedError {
    case refused(Int, String, code: String? = nil)
    case invalidResponse
    case timeout
    /// The provider no longer has this sandbox: deleted in its console, or in a state it cannot leave (404).
    case gone(SandboxProvider)

    var errorDescription: String? {
        switch self {
        case .refused(_, let message, _): return message
        case .invalidResponse: return "The sandbox provider sent an incomplete response."
        case .timeout: return "The sandbox did not finish starting in time."
        case .gone(let provider): return "\(provider.displayName) no longer has this sandbox."
        }
    }

    /// The provider answered 404 for a sandbox it was asked about.
    var isNotFound: Bool {
        if case .refused(404, _, _) = self { return true }
        return false
    }
}

extension SandboxProvider {
    public var displayName: String {
        switch self {
        case .e2b: return "E2B"
        case .daytona: return "Daytona"
        case .vercel: return "Vercel"
        }
    }
}

typealias JSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func field<T>(_ name: String) throws -> T {
        guard let value = self[name] as? T else { throw SandboxError.invalidResponse }
        return value
    }

    func object(_ name: String) throws -> JSON { try field(name) }
    func string(_ name: String) throws -> String { try field(name) }
}

func https(_ string: String) throws -> URL {
    guard let url = URL(string: string), url.scheme == "https", url.host != nil else { throw SandboxError.invalidResponse }
    return url
}

/// Keep credentials out of caches, cookies and redirects.
final class SandboxHTTP: NSObject, URLSessionTaskDelegate {
    static let shared = URLSession(configuration: .ephemeral, delegate: SandboxHTTP(), delegateQueue: nil)

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func data(_ url: URL, _ method: String, headers: [String: String], body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 900)
        request.httpMethod = method
        request.allHTTPHeaderFields = headers
        request.httpBody = body
        if body != nil && headers["Content-Type"] == nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SandboxError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let json = try? JSONSerialization.jsonObject(with: data) as? JSON
            let error = json?["error"] as? JSON ?? json
            let message = error?["message"] as? String ?? String(decoding: data, as: UTF8.self)
            throw SandboxError.refused(http.statusCode, message, code: error?["error_code"] as? String)
        }
        return (data, http)
    }

    @discardableResult
    static func request(_ url: URL, _ method: String, headers: [String: String], body: JSON? = nil) async throws -> JSON {
        let (data, _) = try await self.data(url, method, headers: headers, body: body.map { try JSONSerialization.data(withJSONObject: $0) })
        if data.isEmpty { return [:] }
        guard let result = try JSONSerialization.jsonObject(with: data) as? JSON else { throw SandboxError.invalidResponse }
        return result
    }
}
