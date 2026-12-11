import Foundation

public struct FlushStatus: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let accepted = FlushStatus(rawValue: "accepted")
    public static let pending = FlushStatus(rawValue: "pending")
    public static let rejected = FlushStatus(rawValue: "rejected")
    public static let unknown = FlushStatus(rawValue: "unknown")
}

public struct SignalFlushResult: Equatable, Sendable {
    public internal(set) var accepted = 0
    public internal(set) var rejected = 0
    public internal(set) var pending = 0
    public internal(set) var unknown = 0
    public internal(set) var sampled = 0
    public internal(set) var warnings: [String] = []
    public internal(set) var unavailableReason: String?

    init(
        accepted: Int = 0, rejected: Int = 0, pending: Int = 0, unknown: Int = 0, sampled: Int = 0,
        warnings: [String] = [], unavailableReason: String? = nil
    ) {
        self.accepted = accepted; self.rejected = rejected; self.pending = pending; self.unknown = unknown
        self.sampled = sampled; self.warnings = warnings; self.unavailableReason = unavailableReason
    }

    public var status: FlushStatus {
        if unavailableReason != nil { return .unknown }
        if pending > 0 { return .pending }
        if unknown > 0 { return .unknown }
        if rejected > 0 { return .rejected }
        return .accepted
    }

    @_spi(AnecticoBridge) public func toDictionary() -> [String: Any] {
        [
            "status": status.rawValue, "accepted": accepted, "rejected": rejected, "pending": pending,
            "unknown": unknown, "sampled": sampled, "warnings": warnings,
            "unavailableReason": unavailableReason as Any? ?? NSNull(),
        ]
    }
}

public struct FlushResult: Equatable, Sendable {
    public let productEvents: SignalFlushResult
    public let traces: SignalFlushResult

    public var accepted: Int { productEvents.accepted + traces.accepted }
    public var dropped: Int { productEvents.rejected + traces.rejected }
    public var pending: Int { productEvents.pending + traces.pending }

    @_spi(AnecticoBridge) public func toDictionary() -> [String: Any] {
        ["productEvents": productEvents.toDictionary(), "logs": NSNull(), "traces": traces.toDictionary()]
    }

    static func unavailable() -> FlushResult {
        let result = SignalFlushResult(unavailableReason: "not_configured")
        return FlushResult(productEvents: result, traces: result)
    }
}

public struct ErrorCaptureOutcome: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let sampled = ErrorCaptureOutcome(rawValue: "sampled")
    public static let queued = ErrorCaptureOutcome(rawValue: "queued")
    public static let rejected = ErrorCaptureOutcome(rawValue: "rejected")
    public static let unknown = ErrorCaptureOutcome(rawValue: "unknown")
}

public struct ErrorCaptureReason: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let notConfigured = ErrorCaptureReason(rawValue: "not_configured")
    public static let clientSampling = ErrorCaptureReason(rawValue: "client_sampling")
    public static let emptyMessage = ErrorCaptureReason(rawValue: "empty_message")
    public static let invalidErrorPayload = ErrorCaptureReason(rawValue: "invalid_error_payload")
    public static let spoolWriteFailed = ErrorCaptureReason(rawValue: "spool_write_failed")
    public static let durableSpool = ErrorCaptureReason(rawValue: "durable_spool")
}

public struct ErrorCaptureResult: Equatable, Sendable {
    public let errorId: String?
    public let outcome: ErrorCaptureOutcome
    public internal(set) var reason: ErrorCaptureReason?

    init(errorId: String?, outcome: ErrorCaptureOutcome, reason: ErrorCaptureReason? = nil) {
        self.errorId = errorId; self.outcome = outcome; self.reason = reason
    }

    @_spi(AnecticoBridge) public func toDictionary() -> [String: Any] {
        [
            "errorId": errorId as Any? ?? NSNull(), "outcome": outcome.rawValue,
            "reason": reason?.rawValue as Any? ?? NSNull(),
        ]
    }

    static func unavailable() -> ErrorCaptureResult {
        ErrorCaptureResult(errorId: nil, outcome: .rejected, reason: .notConfigured)
    }
}

final class OtlpDeliveryOutcomes {
    private let lock = NSLock()
    private var accepted = 0
    private var rejected = 0
    private var unknown = 0
    private var sampled = 0
    private var queuedWork = 0
    private var warnings: [String] = []
    private var unavailableReason: String?
    private var uncertainReason: String?

    func enqueue() { lock.lock(); defer { lock.unlock() }; queuedWork += 1 }
    func completed() { lock.lock(); defer { lock.unlock() }; queuedWork -= 1 }
    func recordSampled() { lock.lock(); defer { lock.unlock() }; sampled += 1 }

    func unavailable(_ reason: String?) {
        lock.lock(); defer { lock.unlock() }
        unavailableReason = reason
        if let reason { warn(reason) }
    }

    func reject(_ reason: String, count: Int = 1) {
        lock.lock(); defer { lock.unlock() }
        rejected += count
        warn(reason)
    }

    func uncertain(_ reason: String) {
        lock.lock(); defer { lock.unlock() }
        uncertainReason = reason
        warn(reason)
    }

    func record(_ result: TransportResult, count: Int) {
        lock.lock(); defer { lock.unlock() }
        switch result {
        case .success: accepted += count
        case .partialSuccess(let refused64, let warning):
            let refused = Int(clamping: refused64)
            if refused >= 0 && refused <= count {
                accepted += count - refused
                rejected += refused
                warn(warning)
            } else {
                unknown += count; warn("invalid_otlp_rejected_count")
            }
        case .unknown(let reason): unknown += count; warn(reason)
        case .dropped(let status): rejected += count; warn("http_\(status)")
        case .retryable: break
        }
    }

    func checkpoint(pending: Int) -> SignalFlushResult {
        lock.lock(); defer { lock.unlock() }
        let result = SignalFlushResult(
            accepted: accepted, rejected: rejected, pending: pending + queuedWork,
            unknown: unknown, sampled: sampled, warnings: warnings,
            unavailableReason: unavailableReason ?? uncertainReason)
        accepted = 0; rejected = 0; unknown = 0; sampled = 0; warnings = []; uncertainReason = nil
        return result
    }

    private func warn(_ value: String) {
        guard !value.isEmpty else { return }
        if warnings.count == 8 { warnings.removeFirst() }
        warnings.append(value)
    }
}

final class ObservedOtlpTransport: Transport {
    private let inner: Transport
    let traces = OtlpDeliveryOutcomes()

    init(_ inner: Transport) { self.inner = inner }
    func sendCapture(_ bodyJson: String) -> CaptureTransportResult { inner.sendCapture(bodyJson) }

    func sendOtlp(_ bodyJson: String) -> TransportResult {
        let result = inner.sendOtlp(bodyJson)
        traces.record(result, count: otlpSpanCount(bodyJson) ?? 0)
        return result
    }
}

func otlpSpanCount(_ body: String) -> Int? {
    guard let root = Json.parse(body) as? [String: Any],
        let resources = root["resourceSpans"] as? [[String: Any]]
    else { return nil }
    var count = 0
    for resource in resources {
        guard let scopes = resource["scopeSpans"] as? [[String: Any]] else { return nil }
        for scope in scopes {
            guard let spans = scope["spans"] as? [[String: Any]] else { return nil }
            count += spans.count
        }
    }
    return count
}
