import Foundation

/// What became of a request to continue a conversation with another agent (minor 89, `provider_handoff`).
public enum HandoffResult: Decodable, Sendable, Hashable {
    /// The brief the conversation would carry, to confirm with `token` (good for five minutes): `mode` is the
    /// permission mode the new session starts in, nil when the agent has no asking mode to name; `omitted` says older
    /// messages did not fit.
    case preview(token: String, brief: String, mode: String?, omitted: Bool)
    /// The new session took the brief and answered it; the old session was stopped.
    case started(sessionUID: String, cwd: String?)
    /// The new session exists, but its first answer was not seen in time: it may or may not have the brief. Nothing
    /// was resent and the old session was not touched.
    case uncertain(sessionUID: String, detail: String)
    /// Nothing was started, or the new session did not take the brief; the old session was not touched. `detail` says
    /// why, in the person's words.
    case refused(detail: String)
    case unknown(status: String)

    private enum CodingKeys: String, CodingKey {
        case status, token, brief, mode, omitted, cwd, detail
        case sessionUID = "session_uid"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let status = try c.decode(String.self, forKey: .status)
        switch status {
        case "preview":
            self = .preview(
                token: try c.decode(String.self, forKey: .token),
                brief: try c.decode(String.self, forKey: .brief),
                mode: try c.decodeIfPresent(String.self, forKey: .mode),
                omitted: try c.decode(Bool.self, forKey: .omitted))
        case "started":
            self = .started(
                sessionUID: try c.decode(String.self, forKey: .sessionUID),
                cwd: try c.decodeIfPresent(String.self, forKey: .cwd))
        case "uncertain":
            self = .uncertain(
                sessionUID: try c.decode(String.self, forKey: .sessionUID),
                detail: try c.decode(String.self, forKey: .detail))
        case "refused":
            self = .refused(detail: try c.decode(String.self, forKey: .detail))
        default:
            self = .unknown(status: status)
        }
    }
}
