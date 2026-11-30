import Foundation

/// **The messages a Stop kept from their agent, as cards** above the reply box: each `send_not_sent {stopped}` notice
/// the daemon filed, with the words of the person's own row it names by `request_id`, in the order the notices came
/// (the daemon files them in send order), until a `send_not_sent_settled` for it says it was sent again or deleted.
/// The reply box is never filled with them. A notice whose row is not loaded has no words to send, so it is no card.
public enum StoppedCards {
    public struct Card: Equatable, Sendable {
        public let requestID: String
        public let text: String

        public init(requestID: String, text: String) {
            self.requestID = requestID
            self.text = text
        }
    }

    public static func of(_ events: [Event]) -> [Card] {
        var words: [String: String] = [:]
        var stopped: [String] = []
        var settled: Set<String> = []
        for event in events {
            if let id = event.sendRequestID, let text = event.userText { words[id] = text }
            if let id = event.sendNotSentStoppedRequestID, !stopped.contains(id) { stopped.append(id) }
            if let id = event.sendNotSentSettledRequestID { settled.insert(id) }
        }
        return stopped.compactMap { id in
            guard !settled.contains(id), let text = words[id] else { return nil }
            return Card(requestID: id, text: text)
        }
    }
}
