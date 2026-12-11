import Foundation

public struct DeliveryErrorReason: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let invalidEvent = DeliveryErrorReason(rawValue: "invalid_event")
    public static let quotaExceeded = DeliveryErrorReason(rawValue: "quota_exceeded")
    public static let mixedRejection = DeliveryErrorReason(rawValue: "mixed_rejection")
    public static let badRequest = DeliveryErrorReason(rawValue: "bad_request")
    public static let unauthorized = DeliveryErrorReason(rawValue: "unauthorized")
    public static let forbidden = DeliveryErrorReason(rawValue: "forbidden")
    public static let notFound = DeliveryErrorReason(rawValue: "not_found")
    public static let payloadTooLarge = DeliveryErrorReason(rawValue: "payload_too_large")
    public static let unprocessable = DeliveryErrorReason(rawValue: "unprocessable")
    public static let rejected = DeliveryErrorReason(rawValue: "rejected")
    public static let queueOverflow = DeliveryErrorReason(rawValue: "queue_overflow")
    public static let notSerializable = DeliveryErrorReason(rawValue: "not_serializable")
    public static let collectionDisabled = DeliveryErrorReason(rawValue: "collection_disabled")
    public static let retryPending = DeliveryErrorReason(rawValue: "retry_pending")
    public static let uncertain = DeliveryErrorReason(rawValue: "uncertain")
    public static let unreachable = DeliveryErrorReason(rawValue: "unreachable")

    static func forStatus(_ status: Int) -> DeliveryErrorReason {
        switch status {
        case 400: return .badRequest
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404: return .notFound
        case 413: return .payloadTooLarge
        case 422: return .unprocessable
        default: return .rejected
        }
    }
}

public struct DeliveryError: Equatable, Sendable {
    public let status: Int
    public let dropped: Int
    public let reason: DeliveryErrorReason

    init(status: Int, dropped: Int, reason: DeliveryErrorReason) {
        self.status = status
        self.dropped = dropped
        self.reason = reason
    }
}

public struct AnalyticsStats: Equatable, Sendable {
    public let recorded: Int
    public let delivered: Int
    public let dropped: Int
    public let queued: Int

    init(recorded: Int, delivered: Int, dropped: Int, queued: Int) {
        self.recorded = recorded
        self.delivered = delivered
        self.dropped = dropped
        self.queued = queued
    }
}

final class DeliveryOutcomes {
    private let lock = NSLock()
    private var handler: (@Sendable (DeliveryError) -> Void)?
    private var recorded = 0
    private var delivered = 0
    private var dropped = 0

    func setHandler(_ handler: (@Sendable (DeliveryError) -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        self.handler = handler
    }

    func recorded(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        recorded += count
    }

    func delivered(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        delivered += count
    }

    func snapshot() -> AnalyticsStats {
        lock.lock()
        defer { lock.unlock() }
        return AnalyticsStats(
            recorded: recorded, delivered: delivered, dropped: dropped, queued: recorded - delivered - dropped)
    }

    func drop(status: Int, count: Int, reason: DeliveryErrorReason? = nil) {
        guard count > 0 else { return }
        let cause = reason ?? DeliveryErrorReason.forStatus(status)
        lock.lock()
        dropped += count
        let listener = handler
        lock.unlock()

        let events = count == 1 ? "1 event" : "\(count) events"
        AnecticoLog.w(
            status == 0
                ? "capture dropped \(events) permanently (\(cause.rawValue))"
                : "capture returned HTTP \(status) (\(cause.rawValue)); dropped \(events) permanently"
        )
        listener?(DeliveryError(status: status, dropped: count, reason: cause))
    }

    func unreachable(failures: Int) {
        AnecticoLog.w(
            "capture endpoint unreachable after \(failures) consecutive attempts with no HTTP response "
                + "(connection, DNS, TLS or timeout failure); events stay queued and keep retrying"
        )
        signal(DeliveryError(status: 0, dropped: 0, reason: .unreachable))
    }

    func signal(_ error: DeliveryError) {
        lock.lock()
        let listener = handler
        lock.unlock()
        listener?(error)
    }
}
