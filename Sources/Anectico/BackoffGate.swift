import Foundation

enum RetryBackoff {
    static let jitterSpanCapMs: Int64 = 60000
    static let maxCountedFailures = 64
    private static let maxShift = 20

    static func exponentialMs(failures: Int, baseMs: Int64, maxMs: Int64) -> Int64 {
        min(maxMs, baseMs << Int64(min(max(failures - 1, 0), maxShift)))
    }

    static func withJitter(_ delayMs: Int64, random: () -> Double) -> Int64 {
        let base = max(delayMs, 0)
        let jitter = Int64(min(max(random(), 0), 1) * Double(min(base, jitterSpanCapMs)) / 2)
        let (sum, overflow) = base.addingReportingOverflow(jitter)
        return overflow ? Int64.max : sum
    }

    static func delayMs(
        failures: Int, hintMs: Int64?, baseMs: Int64, maxMs: Int64, random: () -> Double
    ) -> Int64 {
        withJitter(max(exponentialMs(failures: failures, baseMs: baseMs, maxMs: maxMs), hintMs ?? 0), random: random)
    }

    static func applicationDelayMs(failures: Int, hintMs: Int64?, random: () -> Double) -> Int64 {
        delayMs(
            failures: failures, hintMs: hintMs.map { min($0, BackoffGate.maxDelayMs) },
            baseMs: BackoffGate.baseDelayMs, maxMs: BackoffGate.maxDelayMs, random: random)
    }
}

final class BackoffGate {
    static let baseDelayMs: Int64 = 1000
    static let maxDelayMs: Int64 = 60000

    private let now: () -> Int64
    private let random: () -> Double
    private let lock = NSLock()
    private var consecutiveFailures = 0
    private var notBeforeMs: Int64 = 0

    init(now: @escaping () -> Int64 = nowMillis, random: @escaping () -> Double = { Double.random(in: 0..<1) }) {
        self.now = now
        self.random = random
    }

    func shouldAttempt() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return now() >= notBeforeMs
    }

    func recordFailure(retryAfterMs: Int64?) {
        lock.lock()
        defer { lock.unlock() }
        consecutiveFailures = min(consecutiveFailures + 1, RetryBackoff.maxCountedFailures)
        let delay = RetryBackoff.delayMs(
            failures: consecutiveFailures, hintMs: retryAfterMs, baseMs: BackoffGate.baseDelayMs,
            maxMs: BackoffGate.maxDelayMs, random: random)
        let (deadline, overflow) = now().addingReportingOverflow(delay)
        notBeforeMs = overflow ? Int64.max : deadline
    }

    func recordSuccess() {
        lock.lock()
        defer { lock.unlock() }
        consecutiveFailures = 0
        notBeforeMs = 0
    }
}

final class GatedTransport: Transport {
    private let inner: Transport
    private let captureGate: BackoffGate
    private let otlpGate: BackoffGate

    init(
        _ inner: Transport,
        captureGate: BackoffGate = BackoffGate(random: { 0 }),
        otlpGate: BackoffGate = BackoffGate()
    ) {
        self.inner = inner
        self.captureGate = captureGate
        self.otlpGate = otlpGate
    }

    func sendCapture(_ bodyJson: String) -> CaptureTransportResult {
        guard captureGate.shouldAttempt() else { return .retryable(retryAfterMs: nil) }
        let result = inner.sendCapture(bodyJson)
        switch result {
        case .retryable(let hint): captureGate.recordFailure(retryAfterMs: hint.map { min(max($0, 1000), 60000) })
        case .response(let status, _, _): if (200...299).contains(status) { captureGate.recordSuccess() }
        }
        return result
    }

    func sendOtlp(_ bodyJson: String) -> TransportResult {
        gated(otlpGate) { self.inner.sendOtlp(bodyJson) }
    }

    private func gated(_ gate: BackoffGate, _ send: () -> TransportResult) -> TransportResult {
        guard gate.shouldAttempt() else {
            return .retryable(retryAfterMs: nil)
        }
        let result = send()
        switch result {
        case .success, .partialSuccess, .unknown:
            gate.recordSuccess()
        case .dropped:
            break
        case .retryable(let retryAfterMs):
            gate.recordFailure(retryAfterMs: retryAfterMs)
        }
        return result
    }
}
