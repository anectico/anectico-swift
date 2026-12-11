import Foundation

public struct SurveyOffersResult: Sendable {
    public let status: DeliveryStatus
    public let offers: [SurveyOffer]
    public let failure: DeliveryFailure?
}

public struct SurveyDeliveryResult: Equatable, Sendable {
    public let status: DeliveryStatus
    public let receipt: SurveyReceipt?
    public let failure: DeliveryFailure?

    init(_ result: Result<SurveyReceipt, ApplicationFailure>) {
        switch result {
        case .success(let receipt): status = .accepted; self.receipt = receipt; failure = nil
        case .failure(let error):
            let value = DeliveryFailure(error); status = value.status; receipt = nil; failure = value
        }
    }
}

public final class SurveyOffer: @unchecked Sendable {
    let survey: SurveyDefinition
    public var surveyId: String { survey.id }
    public var revision: Int64 { survey.revision }
    public var questions: [SurveyQuestion] { survey.questions }
    @_spi(AnecticoBridge) public var isClosed: Bool { owner?.isClosed(self) ?? true }
    fileprivate weak var owner: SurveysClient?
    fileprivate var closed = false
    fileprivate var pending: [SurveyOperation: SurveysClient.Delivery] = [:]
    fileprivate let subject: ApplicationSubject
    fileprivate init(_ survey: SurveyDefinition, owner: SurveysClient, subject: ApplicationSubject) {
        self.survey = survey; self.owner = owner; self.subject = subject
    }
    public func shown() async -> SurveyDeliveryResult { await shown(eventId: nil) }
    public func submit(_ answers: [SurveyAnswer]) async throws -> SurveyDeliveryResult {
        try await submit(answers, eventId: nil)
    }
    public func dismiss() async -> SurveyDeliveryResult { await dismiss(eventId: nil) }

    @_spi(AnecticoBridge) public func shown(eventId: String?) async -> SurveyDeliveryResult {
        await SurveyDeliveryResult(deliver(.shown, id: eventId, answers: nil))
    }
    @_spi(AnecticoBridge) public func submit(
        _ answers: [SurveyAnswer], eventId: String?
    ) async throws
        -> SurveyDeliveryResult
    {
        let result = await deliver(.responses, id: eventId, answers: answers.map(\.wire))
        if case .failure(let failure) = result, failure.kind == .invalidRequest, failure.code == "SURVEY_ANSWER_INVALID"
        {
            throw AnecticoError(code: .invalidArgument, message: "the answers do not match the survey questions")
        }
        return SurveyDeliveryResult(result)
    }
    @_spi(AnecticoBridge) public func dismiss(eventId: String?) async -> SurveyDeliveryResult {
        await SurveyDeliveryResult(deliver(.dismissals, id: eventId, answers: nil))
    }
    private func deliver(
        _ operation: SurveyOperation, id: String?, answers: Any?
    ) async -> Result<SurveyReceipt, ApplicationFailure> {
        guard let owner else { return .failure(ApplicationFailure(.cancelled)) }
        do { return .success(try await owner.deliver(self, operation: operation, id: id, answers: answers)) } catch {
            return .failure((error as? ApplicationFailure) ?? ApplicationFailure(.cancelled))
        }
    }
}

public final class SurveysClient: @unchecked Sendable {
    private let analytics: AnalyticsClient
    private let config: ApplicationConfiguration
    private let transport: ApplicationTransport
    private let environment: String?
    private let now: () -> Date
    private let random: () -> Double
    private let sourceSessionID: (() -> String?)?
    private let lock = NSLock()
    private var screenPaths: [String: String]
    private var offers: [SurveyOffer] = []
    private var currentScreen: String?
    private var lastReadAt = Date.distantPast
    private var eligibility: Eligibility?
    private var closed = false
    private struct Eligibility {
        let id: UUID
        let screen: String
        let cancellation: ApplicationCancellation
        let task: Task<Result<[SurveyOffer], ApplicationFailure>, Never>
    }
    fileprivate final class Delivery {
        let request: ApplicationRequest
        let cancellation = ApplicationCancellation()
        var retryAt = Date.distantPast
        var failures = 0
        var receipt: SurveyReceipt?
        var task: Task<Result<SurveyReceipt, ApplicationFailure>, Never>?
        init(_ request: ApplicationRequest) { self.request = request }
    }
    init(
        analytics: AnalyticsClient, config: ApplicationConfiguration, transport: ApplicationTransport,
        screenPaths: [String: String], environment: String? = nil, now: @escaping () -> Date = Date.init,
        sessionID: (() -> String?)? = nil, random: @escaping () -> Double = { Double.random(in: 0..<1) }
    ) throws {
        try Self.validateScreenPaths(screenPaths)
        guard environment == nil || environment!.utf8.count <= 200 else { throw ApplicationFailure(.invalidRequest) }
        self.analytics = analytics; self.config = config; self.transport = transport
        self.screenPaths = screenPaths; self.environment = environment; self.now = now
        sourceSessionID = sessionID; self.random = random
        analytics.observeApplicationChanges("surveys") { [weak self] _ in self?.invalidate() }
    }
    static func validateScreenPaths(_ paths: [String: String]) throws {
        guard
            paths.allSatisfy({ name, path in
                !name.isEmpty && path.hasPrefix("/") && !path.hasPrefix("//") && path.unicodeScalars.count <= 512
                    && !path.contains("?") && !path.contains("#") && !path.contains("://")
                    && !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            })
        else { throw ApplicationFailure(.invalidRequest) }
    }
    public func setScreenPaths(_ paths: [String: String]) throws {
        do { try Self.validateScreenPaths(paths) } catch {
            throw AnecticoError(code: .invalidArgument, message: "screen paths must be slash-prefixed path templates")
        }
        analytics.withApplicationSubject { _ in
            locked(lock) {
                retireLocked(); screenPaths = paths
            }
        }
    }
    private func retireOffersLocked() {
        for offer in offers {
            offer.closed = true
            for delivery in offer.pending.values { delivery.cancellation.cancel() }
            offer.pending.removeAll()
        }
        offers.removeAll()
    }
    private func retireLocked() {
        eligibility?.cancellation.cancel(); eligibility = nil
        retireOffersLocked(); currentScreen = nil
    }
    func invalidate() { locked(lock) { retireLocked() } }
    func shutdown() {
        locked(lock) {
            closed = true; retireLocked()
        }
    }
    fileprivate func isClosed(_ offer: SurveyOffer) -> Bool { locked(lock) { closed || offer.closed } }

    public func eligible(screen: String) -> Bool {
        locked(lock) { !closed && currentScreen == screen && offers.contains { !$0.closed } }
    }

    public func offers(screen: String) async throws -> SurveyOffersResult {
        guard locked(lock, { screenPaths[screen] }) != nil else {
            throw AnecticoError(code: .invalidArgument, message: "no path is set for screen \(screen)")
        }
        if locked(lock, { closed }) {
            let failure = DeliveryFailure(ApplicationFailure(.cancelled), closed: true)
            return SurveyOffersResult(status: failure.status, offers: [], failure: failure)
        }
        do {
            return SurveyOffersResult(status: .accepted, offers: try await refresh(screen: screen), failure: nil)
        } catch {
            let failure = (error as? ApplicationFailure) ?? ApplicationFailure(.cancelled)
            let value = DeliveryFailure(failure, closed: locked(lock) { closed })
            return SurveyOffersResult(status: value.status, offers: [], failure: value)
        }
    }

    func refresh(screen: String) async throws -> [SurveyOffer] {
        let flight = try analytics.withApplicationSubject { subject in
            try locked(lock) { () -> Eligibility in
                guard !closed, subject.active, subject.collectionAvailable else {
                    throw ApplicationFailure(.unconfigured, code: "SURVEY_UNAVAILABLE")
                }
                guard let path = screenPaths[screen] else { throw ApplicationFailure(.invalidRequest) }
                if let eligibility, eligibility.screen == screen { return eligibility }
                eligibility?.cancellation.cancel()
                retireOffersLocked(); currentScreen = screen
                var wire = subject.binding.wire
                wire.removeValue(forKey: "person_properties")
                wire["pathname"] = path
                guard subject.binding.groups.count <= 10, ApplicationWire.identifier(subject.binding.distinctID) else {
                    throw ApplicationFailure(.invalidRequest)
                }
                let body = try ApplicationWire.encode(wire)
                let id = UUID(), cancellation = ApplicationCancellation()
                let delay = max(0, Int64(lastReadAt.addingTimeInterval(5).timeIntervalSince(now()) * 1000))
                let task = Task { [self] () -> Result<[SurveyOffer], ApplicationFailure> in
                    guard await cancellation.sleep(milliseconds: delay) else {
                        return .failure(ApplicationFailure(.cancelled))
                    }
                    let canStart = analytics.withApplicationSubject { current in
                        locked(lock) { () -> Bool in
                            guard current.epoch == subject.epoch, eligibility?.id == id, !cancellation.isCancelled,
                                !closed
                            else { return false }
                            lastReadAt = now(); return true
                        }
                    }
                    guard canStart else { return .failure(ApplicationFailure(.cancelled)) }
                    let response = await transport.post(
                        config.request(path: "/api/v1/surveys/eligible", body: body), cancellation: cancellation)
                    return finishEligibility(response, subject: subject, id: id, cancellation: cancellation)
                }
                let flight = Eligibility(id: id, screen: screen, cancellation: cancellation, task: task)
                eligibility = flight; return flight
            }
        }
        return try await withTaskCancellationHandler(
            operation: { try await flight.task.value.get() },
            onCancel: {
                locked(self.lock) { if self.eligibility?.id == flight.id { self.retireLocked() } }
            })
    }
    private func finishEligibility(
        _ result: ApplicationTransportResult, subject: ApplicationSubject,
        id: UUID, cancellation: ApplicationCancellation
    ) -> Result<[SurveyOffer], ApplicationFailure> {
        let parsed: Result<[SurveyDefinition], ApplicationFailure>
        switch result {
        case .failure(let failure): parsed = .failure(failure)
        case .response(let status, let body, let hint):
            if status != 200 {
                parsed = .failure(ApplicationWire.refusal(status, body, hint))
            } else {
                do { parsed = .success(try SurveyProtocol.eligible(body)) } catch {
                    parsed = .failure(ApplicationFailure(.invalidResponse, retryable: true))
                }
            }
        }
        return analytics.withApplicationSubject { current in
            locked(lock) {
                guard !closed, current.collectionAvailable, current.epoch == subject.epoch,
                    current.generation == subject.generation, eligibility?.id == id, !cancellation.isCancelled
                else {
                    if eligibility?.id == id { eligibility = nil }
                    return .failure(ApplicationFailure(.cancelled))
                }
                eligibility = nil
                switch parsed {
                case .success(let definitions):
                    offers = definitions.map { SurveyOffer($0, owner: self, subject: subject) }
                    return .success(offers)
                case .failure(let failure):
                    if let hint = failure.retryAfterMs {
                        let delay = RetryBackoff.withJitter(min(max(hint, 0), 3_600_000), random: random)
                        lastReadAt = max(lastReadAt, now().addingTimeInterval(Double(delay) / 1000 - 5))
                    }
                    return .failure(failure)
                }
            }
        }
    }
    fileprivate func deliver(
        _ offer: SurveyOffer, operation: SurveyOperation, id: String?, answers: Any?
    ) async throws -> SurveyReceipt {
        let attempt = try analytics.withApplicationSubject { subject in
            try locked(lock) { () -> (Delivery, Task<Result<SurveyReceipt, ApplicationFailure>, Never>?) in
                guard !closed, subject.collectionAvailable, subject.active, subject.epoch == offer.subject.epoch,
                    subject.generation == offer.subject.generation, offers.contains(where: { $0 === offer })
                else { throw ApplicationFailure(.cancelled) }
                if let previous = offer.pending[operation], previous.receipt != nil { return (previous, nil) }
                guard !offer.closed else { throw ApplicationFailure(.cancelled) }
                guard
                    !offer.pending.contains(where: {
                        $0.key != operation && ($0.value.task != nil || $0.value.receipt == nil)
                    })
                else { throw ApplicationFailure(.busy) }
                let delivery: Delivery
                if let previous = offer.pending[operation] {
                    delivery = previous
                } else {
                    var wire: [String: Any] = [
                        "survey_id": offer.surveyId, "revision": String(offer.revision),
                        "distinct_id": subject.binding.distinctID, operation.idField: id ?? Ids.uuid(),
                    ]
                    if let environment { wire["environment"] = environment }
                    if let sourceSessionID {
                        wire["session_id"] = sourceSessionID()
                    } else {
                        wire["session_id"] = subject.sessionID()
                    }
                    if operation == .responses {
                        wire["answers"] = try SurveyProtocol.answers(answers ?? [], questions: offer.questions)
                    }
                    try SurveyProtocol.validateDelivery(wire, operation: operation)
                    let body = try ApplicationWire.encode(wire)
                    guard body.count <= 128 * 1024 else { throw ApplicationFailure(.invalidRequest) }
                    let segment = offer.surveyId.addingPercentEncoding(
                        withAllowedCharacters: CharacterSet.urlPathAllowed.subtracting(
                            CharacterSet(charactersIn: "/%?#")))!
                    delivery = Delivery(
                        config.request(path: "/api/v1/surveys/\(segment)/\(operation.rawValue)", body: body))
                    offer.pending[operation] = delivery
                }
                if delivery.task == nil {
                    let delay = max(0, Int64(delivery.retryAt.timeIntervalSince(now()) * 1000))
                    delivery.task = Task {
                        [self, weak offer, weak delivery] () -> Result<SurveyReceipt, ApplicationFailure> in
                        guard let offer, let delivery else { return .failure(ApplicationFailure(.cancelled)) }
                        guard await delivery.cancellation.sleep(milliseconds: delay), !delivery.cancellation.isCancelled
                        else { return .failure(ApplicationFailure(.cancelled)) }
                        let response = await transport.post(delivery.request, cancellation: delivery.cancellation)
                        return finishDelivery(response, offer: offer, delivery: delivery, operation: operation)
                    }
                }
                return (delivery, delivery.task)
            }
        }
        let delivery = attempt.0
        if let receipt = locked(lock, { delivery.receipt }) { return receipt }
        guard let task = attempt.1 else { throw ApplicationFailure(.cancelled) }
        return try await withTaskCancellationHandler(
            operation: { try await task.value.get() },
            onCancel: {
                locked(self.lock) {
                    offer.closed = true
                    delivery.cancellation.cancel()
                    offer.pending.removeAll()
                }
            })
    }
    private func finishDelivery(
        _ result: ApplicationTransportResult, offer: SurveyOffer,
        delivery: Delivery, operation: SurveyOperation
    ) -> Result<SurveyReceipt, ApplicationFailure> {
        let parsed: Result<SurveyReceipt, ApplicationFailure>
        switch result {
        case .failure(let error): parsed = .failure(error)
        case .response(let status, let body, let hint):
            if status != 200 {
                parsed = .failure(ApplicationWire.refusal(status, body, hint))
            } else {
                do { parsed = .success(try SurveyProtocol.receipt(body, operation: operation)) } catch {
                    parsed = .failure(
                        ApplicationFailure(.invalidResponse, status: status, retryable: true, retryAfterMs: hint))
                }
            }
        }
        return analytics.withApplicationSubject { subject in
            locked(lock) {
                delivery.task = nil
                guard !closed, !offer.closed, subject.collectionAvailable, subject.epoch == offer.subject.epoch,
                    subject.generation == offer.subject.generation, !delivery.cancellation.isCancelled
                else { return .failure(ApplicationFailure(.cancelled)) }
                switch parsed {
                case .success(let receipt):
                    delivery.receipt = receipt
                    if operation != .shown {
                        offer.closed = true
                        offer.pending.removeAll()
                    }
                case .failure(let error):
                    if error.retryable {
                        delivery.failures = min(delivery.failures + 1, RetryBackoff.maxCountedFailures)
                        let delay = RetryBackoff.applicationDelayMs(
                            failures: delivery.failures, hintMs: error.retryAfterMs, random: random)
                        delivery.retryAt = now().addingTimeInterval(Double(delay) / 1000)
                    } else {
                        offer.closed = true; offer.pending.removeAll()
                    }
                }
                return parsed
            }
        }
    }
}
