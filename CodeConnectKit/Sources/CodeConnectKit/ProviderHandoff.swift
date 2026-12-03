import Foundation

public enum HandoffResult: Hashable, Sendable, Decodable {
    case preview(token: String, brief: String, omitted: Bool)
    case evidence(text: String, omitted: Bool)
    case started(sessionUID: String)
    case refused(detail: String)

    private enum CodingKeys: String, CodingKey {
        case status, token, brief, omitted, text, detail
        case sessionUID = "session_uid"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "preview":
            self = .preview(token: try c.decode(String.self, forKey: .token), brief: try c.decode(String.self, forKey: .brief),
                            omitted: try c.decode(Bool.self, forKey: .omitted))
        case "evidence":
            self = .evidence(text: try c.decode(String.self, forKey: .text), omitted: try c.decode(Bool.self, forKey: .omitted))
        case "started":
            self = .started(sessionUID: try c.decode(String.self, forKey: .sessionUID))
        case "refused":
            self = .refused(detail: try c.decode(String.self, forKey: .detail))
        default:
            throw DecodingError.dataCorruptedError(forKey: .status, in: c, debugDescription: "Unknown handoff status")
        }
    }
}

extension AppModel {
    public func canLookupHandoff(sessionKey key: String) -> Bool {
        guard !fixturesActive, !sampleFleetActive, connection.offersProviderHandoff,
            let source = summary(for: key), !source.sessionUID.isEmpty, !connection.isHandoffSource(key)
        else { return false }
        return source.agent == .claude || source.agent == .codex
    }

    public func canHandoff(sessionKey key: String) -> Bool {
        guard canLookupHandoff(sessionKey: key), let source = summary(for: key),
            !source.isAdopted, !source.archived, source.switching == nil,
            source.pending.isEmpty, source.blockedOn.isEmpty,
            drafts(for: key)?.sending != true, drafts(for: key)?.unanswered == nil
        else { return false }
        if source.lifecycle == .live { return true }
        let nativeID = source.agent == .claude ? source.claudeSessionID : source.codexThreadID
        return source.lifecycle == .exited && source.relaunchesOnMessage && nativeID?.isEmpty == false
    }

    private func checkHandoff(sessionKey key: String, agent: StartAgent) throws {
        guard canHandoff(sessionKey: key), let source = summary(for: key) else {
            throw ConnectionError.transport("This run is not available for a provider switch.")
        }
        if !((source.agent == .claude && agent == .codex) || (source.agent == .codex && agent == .claude)) {
            throw ConnectionError.transport("Choose the other provider for this run.")
        }
    }

    public func previewHandoff(sessionKey key: String, agent: StartAgent, model: String) async throws -> HandoffResult {
        try checkHandoff(sessionKey: key, agent: agent)
        let epoch = currentRewindEpoch(for: key)
        let result = try await connection.handoff(session: key) {
            .previewHandoff(session: key, requestID: $0, agent: agent, model: model)
        }
        if case .preview = result {
            try checkHandoff(sessionKey: key, agent: agent)
            guard currentRewindEpoch(for: key) == epoch else { throw ConnectionError.transport("Source history changed. Review a fresh brief.") }
        }
        return result
    }

    public func confirmHandoff(sessionKey key: String, agent: StartAgent, model: String, token: String, brief: String)
        async throws -> HandoffResult
    {
        try checkHandoff(sessionKey: key, agent: agent)
        let result = try await connection.handoff(session: key) {
            .confirmHandoff(session: key, requestID: $0, agent: agent, model: model, token: token, brief: brief)
        }
        if case .started(let uid) = result {
            carryHandoffDraft(from: key, to: uid)
            if terminal.session == key { terminal.hide() }
            refreshFleet()
        }
        return result
    }

    public func lookupHandoff(sessionKey key: String, query: String) async throws -> HandoffResult {
        guard canLookupHandoff(sessionKey: key) else {
            throw ConnectionError.transport("Evidence is not available for this run.")
        }
        let epoch = currentRewindEpoch(for: key)
        let result = try await connection.handoff(session: key) { .handoffLookup(session: key, requestID: $0, query: query) }
        guard canLookupHandoff(sessionKey: key), currentRewindEpoch(for: key) == epoch else {
            throw ConnectionError.transport("Source history changed. Search again.")
        }
        return result
    }
}

extension ClientMessage {
    var writeSession: String? {
        switch self {
        case .answer(_, _, _, let uid), .putFile(let uid, _, _, _, _, _): uid
        case .sendText(let uid, _, _, _, _, _), .interrupt(let uid, _, _, _), .stopRun(let uid, _),
            .settleNotSent(let uid, _, _), .compose(let uid, _, _, _, _), .setModel(let uid, _, _, _),
            .setMode(let uid, _, _, _), .rewind(let uid, _, _, _, _), .terminalOpen(_, let uid, _, _, _, _, _),
            .commit(_, let uid, _), .createPullRequest(_, let uid), .mergePullRequest(_, let uid, _, _, _),
            .archiveRun(_, let uid, _, _), .deleteSession(let uid),
            .previewHandoff(let uid, _, _, _), .confirmHandoff(let uid, _, _, _, _, _): uid
        default: nil
        }
    }
}
