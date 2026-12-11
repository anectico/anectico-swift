import Foundation

struct ApplicationSubject {
    let generation: UInt64
    let epoch: UInt64
    let active: Bool
    let withdrawn: Bool
    let collectionAvailable: Bool
    let binding: FlagEvaluationBinding
    let sessionID: () -> String
}

public struct FlagRead: Equatable, Sendable {
    public let key: String
    public let status: DeliveryStatus
    public let value: FlagValue?
    public let payload: AnecticoJSON?
    public let payloadPresent: Bool
    public let decision: FlagDecision?
    public let expiresAt: Date?
    public let failure: DeliveryFailure?
}

public struct FlagBooleanRead: Equatable, Sendable {
    public let value: Bool
    public let usedFallback: Bool
    public let reason: DeliveryStatus
    public let read: FlagRead
}

public struct FlagReloadResult: Equatable, Sendable {
    public let status: DeliveryStatus
    public let failure: DeliveryFailure?

    static let accepted = FlagReloadResult(status: .accepted, failure: nil)
    init(status: DeliveryStatus, failure: DeliveryFailure?) { self.status = status; self.failure = failure }
    init(_ failure: ApplicationFailure, closed: Bool = false) {
        let value = DeliveryFailure(failure, closed: closed)
        status = value.status; self.failure = value
    }
}

public struct FlagBootstrap: Equatable, Sendable {
    public var keys: [String]
    public var decisionJson: String
    public var generation: Int64
    public init(keys: [String], decisionJson: String, generation: Int64) {
        self.keys = keys; self.decisionJson = decisionJson; self.generation = generation
    }
}

public final class FlagsClient: @unchecked Sendable {
    private struct Inputs {
        let personProperties: [String: AnecticoJSON]
        let groups: [String: String]
    }
    private let analytics: AnalyticsClient
    private let config: ApplicationConfiguration
    private let transport: ApplicationTransport
    private let now: () -> Date
    private let random: () -> Double
    private let exposureEnabled: Bool
    private let lock = NSLock()
    private var bindingGeneration: UInt64
    private var inputs: Inputs?
    private var lastKeys: [String]?
    private var closed = false
    private var cache: FlagDecisionDocument?
    private var failure: ApplicationFailure?
    private var retryAt: Date = .distantPast
    private var retryFailures = 0
    private var flight: Flight?
    private struct Flight {
        let id: UUID
        let body: Data
        let cancellation: ApplicationCancellation
        let task: Task<Result<FlagDecisionDocument, ApplicationFailure>, Never>
    }

    init(
        analytics: AnalyticsClient, config: ApplicationConfiguration, transport: ApplicationTransport,
        now: @escaping () -> Date = Date.init, initialBindingGeneration: UInt64? = nil, exposureEnabled: Bool = true,
        random: @escaping () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.analytics = analytics; self.config = config; self.transport = transport; self.now = now
        self.random = random
        self.exposureEnabled = exposureEnabled
        bindingGeneration = initialBindingGeneration ?? (UInt64(UInt32.random(in: 1...UInt32.max)) << 24)
        analytics.observeApplicationChanges("flags") { [weak self] withdrawn in
            self?.identityChanged(withdrawn: withdrawn)
        }
    }

    public var generation: Int64 { locked(lock) { Int64(bitPattern: bindingGeneration) } }

    public func setProperties(_ personProperties: [String: AnecticoJSON], groups: [String: String] = [:]) throws {
        do {
            _ = try FlagRequest(
                binding: FlagEvaluationBinding(uncheckedID: "validation", properties: personProperties, groups: groups),
                keys: ["validation"])
        } catch {
            throw AnecticoError(code: .invalidArgument, message: "flag properties or groups exceed the request limits")
        }
        analytics.withApplicationSubject { subject in
            locked(lock) {
                guard !closed, !subject.withdrawn else { return }
                retireLocked(); inputs = Inputs(personProperties: personProperties, groups: groups)
                analytics.clearFlagExposuresLocked()
            }
        }
    }

    @_spi(AnecticoBridge) public func clearProperties() {
        analytics.withApplicationSubject { _ in
            locked(lock) {
                retireLocked(); inputs = nil
                analytics.clearFlagExposuresLocked()
            }
        }
    }

    private func binding(_ subject: ApplicationSubject) -> FlagEvaluationBinding? {
        guard !closed, subject.active, !subject.withdrawn else { return nil }
        if let inputs {
            return FlagEvaluationBinding(
                uncheckedID: subject.binding.distinctID, properties: inputs.personProperties, groups: inputs.groups)
        }
        return subject.collectionAvailable ? subject.binding : nil
    }
    private func retireLocked() {
        bindingGeneration &+= 1; cache = nil; failure = nil; retryAt = .distantPast; retryFailures = 0
        flight?.cancellation.cancel(); flight = nil
    }
    func invalidate() { locked(lock) { retireLocked() } }
    private func identityChanged(withdrawn: Bool) {
        let keys = locked(lock) { () -> [String]? in
            retireLocked()
            if withdrawn { inputs = nil; lastKeys = nil }
            return closed ? nil : lastKeys
        }
        guard let keys else { return }
        Task { [weak self] in _ = try? await self?.reload(keys: keys) }
    }
    func shutdown() {
        locked(lock) {
            closed = true; inputs = nil; lastKeys = nil; retireLocked()
        }
    }

    public func reload(keys: [String]? = nil) async throws -> FlagReloadResult {
        let requested = keys ?? locked(lock) { lastKeys }
        guard let requested else {
            throw AnecticoError(code: .invalidArgument, message: "reload needs flag keys the first time")
        }
        do {
            _ = try FlagRequest(
                binding: FlagEvaluationBinding(uncheckedID: "validation", properties: [:], groups: [:]),
                keys: requested)
        } catch {
            throw AnecticoError(code: .invalidArgument, message: "flag keys must be 1-100 unique valid keys")
        }
        switch await reloadDocument(keys: requested) {
        case .success: return .accepted
        case .failure(let failure): return FlagReloadResult(failure, closed: locked(lock) { closed })
        }
    }

    func reloadDocument(keys: [String]) async -> Result<FlagDecisionDocument, ApplicationFailure> {
        let started: Result<Flight, ApplicationFailure> = analytics.withApplicationSubject { subject in
            locked(lock) {
                guard !closed, subject.active else { return .failure(ApplicationFailure(.cancelled)) }
                guard let current = binding(subject) else { return .failure(ApplicationFailure(.identityUnavailable)) }
                lastKeys = keys
                let request: FlagRequest
                do { request = try FlagRequest(binding: current, keys: keys) } catch {
                    return .failure(ApplicationFailure(.invalidRequest))
                }
                if let flight {
                    guard flight.body == request.body else { return .failure(ApplicationFailure(.busy)) }
                    return .success(flight)
                }
                guard now() >= retryAt else {
                    return .failure(
                        ApplicationFailure(
                            .rateLimited, retryable: true,
                            retryAfterMs: Int64(retryAt.timeIntervalSince(now()) * 1000)))
                }
                let id = UUID(), cancellation = ApplicationCancellation(), generation = bindingGeneration
                let task = Task { [self] () -> Result<FlagDecisionDocument, ApplicationFailure> in
                    let response = await transport.post(
                        config.request(path: "/api/v1/flags/evaluate", body: request.body), cancellation: cancellation)
                    return finish(
                        response, request: request, subject: subject, generation: generation, id: id,
                        cancellation: cancellation)
                }
                let active = Flight(id: id, body: request.body, cancellation: cancellation, task: task)
                flight = active
                return .success(active)
            }
        }
        switch started {
        case .failure(let failure): return .failure(failure)
        case .success(let active):
            return await withTaskCancellationHandler(
                operation: { await active.task.value }, onCancel: { active.cancellation.cancel() })
        }
    }
    private func finish(
        _ response: ApplicationTransportResult, request: FlagRequest, subject: ApplicationSubject,
        generation: UInt64, id: UUID, cancellation: ApplicationCancellation
    ) -> Result<FlagDecisionDocument, ApplicationFailure> {
        var result: Result<FlagDecisionDocument, ApplicationFailure>
        switch response {
        case .failure(let error): result = .failure(error)
        case .response(let status, let body, let advice):
            if status != 200 {
                result = .failure(ApplicationWire.refusal(status, body, advice))
            } else {
                do {
                    let doc = try FlagProtocol.decode(body, request: request, projectID: config.projectID, now: now())
                    guard now() < doc.expiresAt else { throw ApplicationFailure(.invalidResponse, code: "expired") }
                    result = .success(doc)
                } catch {
                    result = .failure(
                        (error as? ApplicationFailure) ?? ApplicationFailure(.invalidResponse, retryable: true))
                }
            }
        }
        return analytics.withApplicationSubject { current in
            locked(lock) {
                guard !closed, !cancellation.isCancelled, generation == bindingGeneration,
                    current.epoch == subject.epoch, current.generation == subject.generation,
                    binding(current)?.exactlyMatches(request.binding) == true, flight?.id == id
                else {
                    if flight?.id == id { flight = nil; failure = ApplicationFailure(.cancelled) }
                    return .failure(ApplicationFailure(.cancelled))
                }
                flight = nil
                switch result {
                case .success(let doc): cache = doc; failure = nil; retryFailures = 0
                case .failure(let error):
                    cache = nil; failure = error
                    if error.retryable {
                        retryFailures = min(retryFailures + 1, RetryBackoff.maxCountedFailures)
                        let delay = RetryBackoff.applicationDelayMs(
                            failures: retryFailures, hintMs: error.retryAfterMs, random: random)
                        retryAt = now().addingTimeInterval(Double(delay) / 1000)
                    }
                }
                return result
            }
        }
    }

    @discardableResult
    public func bootstrap(_ bootstrap: FlagBootstrap) throws -> FlagReloadResult {
        do {
            _ = try FlagRequest(
                binding: FlagEvaluationBinding(uncheckedID: "validation", properties: [:], groups: [:]),
                keys: bootstrap.keys)
        } catch {
            throw AnecticoError(code: .invalidArgument, message: "bootstrap keys must be 1-100 unique valid keys")
        }
        switch installBootstrap(bootstrap) {
        case .success: return .accepted
        case .failure(let failure): return FlagReloadResult(failure, closed: locked(lock) { closed })
        }
    }

    func installBootstrap(_ bootstrap: FlagBootstrap) -> Result<FlagDecisionDocument, ApplicationFailure> {
        analytics.withApplicationSubject { subject in
            locked(lock) {
                guard !closed, subject.active else { return .failure(ApplicationFailure(.cancelled)) }
                guard let current = binding(subject) else { return .failure(ApplicationFailure(.identityUnavailable)) }
                guard bootstrap.generation == Int64(bitPattern: bindingGeneration) else {
                    return .failure(ApplicationFailure(.invalidRequest, code: "bootstrap_generation_mismatch"))
                }
                do {
                    let request = try FlagRequest(binding: current, keys: bootstrap.keys)
                    let doc = try FlagProtocol.decode(
                        Data(bootstrap.decisionJson.utf8), request: request, projectID: config.projectID, now: now())
                    guard now() < doc.expiresAt else {
                        failure = ApplicationFailure(.invalidResponse, code: "expired")
                        return .failure(failure!)
                    }
                    guard flight == nil, cache.map({ $0.expiresAt <= doc.expiresAt }) ?? true else {
                        return .failure(ApplicationFailure(.busy))
                    }
                    cache = doc; failure = nil; lastKeys = bootstrap.keys
                    return .success(doc)
                } catch {
                    return .failure((error as? ApplicationFailure) ?? ApplicationFailure(.invalidResponse))
                }
            }
        }
    }

    public func read(_ key: String, testCaseId: String? = nil) -> FlagRead {
        read(key, expose: true, testCaseID: testCaseId)
    }

    @_spi(AnecticoBridge) public func peek(_ key: String) -> FlagRead { read(key, expose: false, testCaseID: nil) }

    public func boolean(_ key: String, fallback: Bool, testCaseId: String? = nil) -> FlagBooleanRead {
        let read = read(key, expose: true, testCaseID: testCaseId, booleanOnly: true)
        if case .bool(let value) = read.value {
            return FlagBooleanRead(value: value, usedFallback: false, reason: read.status, read: read)
        }
        return FlagBooleanRead(
            value: fallback, usedFallback: true, reason: read.value == nil ? read.status : .typeMismatch, read: read)
    }

    private func read(_ key: String, expose: Bool, testCaseID: String?, booleanOnly: Bool = false) -> FlagRead {
        let snapshot = analytics.withApplicationSubject { subject in
            locked(lock) { () -> (FlagRead, ApplicationSubject, FlagEvaluationBinding?, UInt64) in
                let reported = failure.map { DeliveryFailure($0, closed: closed) }
                func unavailable(_ status: DeliveryStatus, _ expiry: Date? = nil) -> FlagRead {
                    FlagRead(
                        key: key, status: status, value: nil, payload: nil, payloadPresent: false, decision: nil,
                        expiresAt: expiry, failure: reported)
                }
                let current = binding(subject)
                if closed || !subject.active { return (unavailable(.closed), subject, nil, bindingGeneration) }
                guard let current else { return (unavailable(.identityUnavailable), subject, nil, bindingGeneration) }
                guard let cache else {
                    return (unavailable(reported?.status ?? .unknown), subject, current, bindingGeneration)
                }
                guard now() < cache.expiresAt else {
                    return (unavailable(.expired, cache.expiresAt), subject, current, bindingGeneration)
                }
                guard let decision = cache.decisions[key] else {
                    return (unavailable(.unknown, cache.expiresAt), subject, current, bindingGeneration)
                }
                return (
                    FlagRead(
                        key: key, status: .accepted, value: decision.value, payload: decision.payload,
                        payloadPresent: decision.payloadPresent, decision: decision, expiresAt: cache.expiresAt,
                        failure: nil),
                    subject, current, bindingGeneration
                )
            }
        }
        let isBoolean: Bool
        if case .bool = snapshot.0.value { isBoolean = true } else { isBoolean = false }
        if expose, exposureEnabled, !booleanOnly || isBoolean, let decision = snapshot.0.decision,
            let binding = snapshot.2
        {
            analytics.admitFlagExposure(
                subject: snapshot.1, binding: binding, key: key, decision: decision, testCaseID: testCaseID,
                isCurrent: { locked(self.lock) { !self.closed && self.bindingGeneration == snapshot.3 } })
        }
        return snapshot.0
    }
}
