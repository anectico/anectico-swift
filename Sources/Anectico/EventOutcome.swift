import Foundation

public struct EventOutcome: Equatable, Sendable {
    public struct Outcome: RawRepresentable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let queued = Outcome(rawValue: "queued")
        public static let rejected = Outcome(rawValue: "rejected")
        public static let dropped = Outcome(rawValue: "dropped")
        public static let unknown = Outcome(rawValue: "unknown")
    }

    public let messageId: String
    public let event: String
    public let outcome: Outcome
    public let reason: DeliveryErrorReason?
    public let status: Int
    public let field: String
    public let rule: String

    init(
        messageId: String, event: String, outcome: String, reason: String, status: Int, field: String = "",
        rule: String = ""
    ) {
        self.messageId = messageId
        self.event = event
        self.outcome = Outcome(rawValue: outcome)
        self.reason = reason.isEmpty ? nil : DeliveryErrorReason(rawValue: reason)
        self.status = status
        self.field = field
        self.rule = rule
    }
}
