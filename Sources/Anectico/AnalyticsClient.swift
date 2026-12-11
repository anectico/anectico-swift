import Foundation

typealias AsyncExecutor = (@escaping () -> Void) -> Void

final class AnalyticsClient {
    static let maxEventsPerBatch = 100
    static let splitThresholdBytes = 900 * 1024
    static let singleEventMaxBytes = 1024 * 1024
    static let maxQueueBytes = 10 * 1024 * 1024
    static let unreachableAfterFailures = 5

    private let credentialAvailable: Bool
    private let transport: Transport
    private let identity: IdentityManager
    private let session: SessionManager
    private let execute: AsyncExecutor
    private let flushAt: Int
    private let maxQueueSize: Int
    private let now: () -> Int64
    private let random: () -> Double
    private let eventTime: () -> String
    private let newMessageID: () -> String
    private let eventStore: AnalyticsEventStore?
    private let releaseProperties: [String: String]

    private let outcomes = DeliveryOutcomes()
    private let lock = NSLock()
    private let flushLock = NSLock()
    private var admissionsClosed = false
    private var finished = false
    private var eventOutcomeHandler: (@Sendable (EventOutcome) -> Void)?

    func setEventOutcomeHandler(_ handler: (@Sendable (EventOutcome) -> Void)?) {
        locked(lock) { eventOutcomeHandler = handler }
    }

    private func report(
        _ events: [QueuedAnalyticsEvent], outcome: String, reason: String = "", status: Int = 0,
        refusal: (field: String, rule: String)? = nil
    ) {
        let handler = locked(lock) { eventOutcomeHandler }
        guard let handler else { return }
        let values = events.map { event in
            EventOutcome(
                messageId: event.messageId, event: event.name,
                outcome: outcome, reason: reason, status: status, field: refusal?.field ?? "",
                rule: refusal?.rule ?? "")
        }
        execute { for value in values { handler(value) } }
    }

    private func refuseInvalid(_ id: String, event: String) -> String {
        outcomes.recorded(1)
        reportDiscarded([QueuedAnalyticsEvent(["message_id": id, "event": event])], reason: .invalidEvent)
        outcomes.drop(status: 0, count: 1, reason: .invalidEvent)
        return id
    }

    private func reportDiscarded(_ events: [QueuedAnalyticsEvent], reason: DeliveryErrorReason) {
        for event in events {
            let unknown = reason == .collectionDisabled && event.retryPending
            report(
                [event], outcome: unknown ? "unknown" : "dropped", reason: unknown ? "retry_pending" : reason.rawValue)
        }
    }

    func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        admissionsClosed = true
        let pending = inFlight + queue
        lock.unlock()
        for event in pending {
            report(
                [event], outcome: "unknown",
                reason: event.retryPending ? "retry_pending" : "uncertain")
        }
    }
    private var disabled: Bool
    private var queue: [QueuedAnalyticsEvent]
    private var inFlight: [QueuedAnalyticsEvent] = []
    private var consentEpoch: UInt64 = 0
    private var inFlightConsentEpoch: UInt64 = 0
    private var storedBytes = 0
    private var retryNotBeforeMs: Int64 = 0
    private var retryDelayMs: Int64 = 0
    private var transportFailures = 0
    private var retryPrefixCount = 0
    private var identityGeneration: UInt64 = 0
    private var applicationEpoch: UInt64 = 0
    private var personProperties: [String: AnecticoJSON] = [:]
    private var applicationInvalidators: [String: (Bool) -> Void] = [:]
    private var flagExposures: Set<Data> = []

    init(
        transport: Transport,
        identity: IdentityManager,
        session: SessionManager,
        execute: @escaping AsyncExecutor,
        flushAt: Int = 20,
        maxQueueSize: Int = 10000,
        now: @escaping () -> Int64 = nowMillis,
        eventStore: AnalyticsEventStore? = nil,
        release: String = "",
        appVersion: String = "",
        environment: String = "",
        credentialAvailable: Bool = true,
        eventTime: (() -> String)? = nil,
        newMessageID: @escaping () -> String = Ids.uuid,
        initialIdentityGeneration: UInt64 = 0,
        random: @escaping () -> Double = { Double.random(in: 0..<1) },
        onEventOutcome: (@Sendable (EventOutcome) -> Void)? = nil
    ) {
        self.eventOutcomeHandler = onEventOutcome
        self.credentialAvailable = credentialAvailable
        self.transport = transport
        self.identity = identity
        self.session = session
        self.execute = execute
        self.flushAt = flushAt
        self.maxQueueSize = maxQueueSize
        self.now = now
        self.random = random
        self.eventTime = eventTime ?? { TimeFmt.rfc3339(now()) }
        self.newMessageID = newMessageID
        identityGeneration = initialIdentityGeneration
        self.eventStore = eventStore
        let trimmedRelease = release.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAppVersion = appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        var releaseProperties: [String: String] = [:]
        if !trimmedRelease.isEmpty { releaseProperties["$release"] = trimmedRelease }
        if !trimmedAppVersion.isEmpty { releaseProperties["$app_version"] = trimmedAppVersion }
        let trimmedEnvironment = environment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedEnvironment.isEmpty { releaseProperties["$environment"] = trimmedEnvironment }
        self.releaseProperties = releaseProperties
        disabled = eventStore?.isDisabled ?? false
        queue = (eventStore?.load(maxEvents: maxQueueSize) ?? []).map(QueuedAnalyticsEvent.init)
        retryPrefixCount = eventStore?.recoveredRetryPrefixCount ?? 0
        for event in queue.prefix(retryPrefixCount) { event.retryPending = true }
        storedBytes = queue.reduce(0) { $0 + persistedSize($1) }
        outcomes.recorded(queue.count)
        let evicted = capLocked()
        persistLocked()
        if !evicted.isEmpty {
            reportDiscarded(evicted, reason: .queueOverflow)
            outcomes.drop(status: 0, count: evicted.count, reason: .queueOverflow)
        }
    }

    func setDeliveryErrorHandler(_ handler: (@Sendable (DeliveryError) -> Void)?) {
        outcomes.setHandler(handler)
    }

    func signalDeliveryError(_ error: DeliveryError) {
        outcomes.signal(error)
    }

    func stats() -> AnalyticsStats {
        outcomes.snapshot()
    }

    @discardableResult
    func capture(_ event: String, _ properties: [String: Any]? = nil, messageId: String? = nil) -> String {
        let id = messageId ?? newMessageID()
        guard !event.isEmpty else { return refuseInvalid(id, event: event) }
        admit(messageId: id) {
            var object = baseEvent(event, identity.getDistinctId())
            if let merged = withGroups(properties) { object["properties"] = merged }
            return object
        }
        if size() >= flushAt { flushAsync() }
        return id
    }

    func captureSDKOwned(
        _ event: String, ownedProperties: [String: String], properties: [String: Any]? = nil
    ) {
        var merged = properties ?? [:]
        for (key, value) in ownedProperties { merged[key] = value }
        capture(event, merged)
    }

    @discardableResult
    func identify(_ distinctId: String, _ personProps: [String: Any]? = nil, messageId: String? = nil) -> String {
        let id = messageId ?? newMessageID()
        guard !distinctId.isEmpty else { return refuseInvalid(id, event: "identify") }
        var preparedProperties: [String: Any] = [:]
        admit(
            messageId: id,
            onAdmitted: {
                if !identity.getDistinctId().utf8.elementsEqual(distinctId.utf8) { personProperties.removeAll() }
                identity.identify(distinctId)
                for (key, value) in preparedProperties { personProperties[key] = try? AnecticoJSON(value) }
                identityGeneration &+= 1
                invalidateApplicationLocked()
            }
        ) {
            var object: [String: Any] = [
                "event": "identify", "distinct_id": distinctId, "anon_distinct_id": identity.getAnonId(),
                "session_id": session.getSessionId(), "timestamp": TimeFmt.rfc3339(now()),
            ]
            if let personProps, !personProps.isEmpty {
                preparedProperties = Json.sanitizeObject(personProps)
                object["set"] = preparedProperties
            }
            return object
        }
        flushAsync()
        return id
    }

    @discardableResult
    func group(
        _ groupType: String, _ groupKey: String, _ properties: [String: Any]? = nil, messageId: String? = nil
    ) -> String {
        let id = messageId ?? newMessageID()
        guard !groupType.isEmpty, !groupKey.isEmpty else { return refuseInvalid(id, event: "group") }
        admit(
            messageId: id,
            onAdmitted: {
                identity.group(groupType, groupKey)
                identityGeneration &+= 1
                invalidateApplicationLocked()
            }
        ) {
            var object = baseEvent("$groupidentify", identity.getDistinctId())
            object["group_type"] = groupType
            object["group_key"] = groupKey
            if let properties, !properties.isEmpty { object["set"] = Json.sanitizeObject(properties) }
            return object
        }
        flushAsync()
        return id
    }

    @discardableResult
    func reset() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard credentialAvailable, !disabled, !admissionsClosed else { return false }
        identity.reset()
        session.reset()
        personProperties.removeAll()
        identityGeneration &+= 1
        invalidateApplicationLocked()
        return true
    }

    func closeAdmission() {
        lock.lock()
        admissionsClosed = true
        invalidateApplicationLocked()
        lock.unlock()
    }

    @discardableResult
    func disable() -> Bool {
        let result = beginDisable()
        reportDisabled(result.dropped, events: result.events)
        return result.persisted
    }

    func beginDisable() -> (persisted: Bool, dropped: Int, events: [QueuedAnalyticsEvent]) {
        lock.lock()
        defer { lock.unlock() }
        disabled = true
        consentEpoch &+= 1
        personProperties.removeAll()
        invalidateApplicationLocked()
        let persisted = eventStore?.disable() ?? true
        let events = queue
        let dropped = events.count
        storedBytes -= queue.reduce(0) { $0 + persistedSize($1) }
        queue.removeAll()
        return (persisted, dropped, events)
    }

    func enable() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard disabled else { return true }
        guard eventStore?.prepareForRenewedConsent() ?? true else { return false }
        disabled = false
        invalidateApplicationLocked()
        return true
    }

    func reportDisabled(_ count: Int, events: [QueuedAnalyticsEvent]) {
        reportDiscarded(events, reason: .collectionDisabled)
        outcomes.drop(status: 0, count: count, reason: .collectionDisabled)
    }

    func flushAsync(completion: ((Bool) -> Void)? = nil) {
        execute { [weak self] in
            let accepted = self?.flush() ?? false
            completion?(accepted)
        }
    }

    @discardableResult
    func flush() -> Bool {
        flushLock.lock()
        defer { flushLock.unlock() }
        guard !locked(lock, { finished }), credentialAvailable else { return size() == 0 }
        guard now() >= retryNotBeforeMs else { return size() == 0 }
        var accepted = true
        while let batch = takeBatch() {
            for chunk in splitBatch(batch) {
                switch sendChunk(events: chunk.events, body: chunk.body, refusal: chunk.refusal) {
                case .delivered: break
                case .dropped: accepted = false
                case .requeued, .withdrawn: return false
                }
            }
        }
        return accepted
    }

    private enum ChunkOutcome {
        case delivered
        case dropped
        case requeued
        case withdrawn
    }

    private func sendChunk(
        events: [QueuedAnalyticsEvent], body: String?, refusal: DeliveryErrorReason?
    ) -> ChunkOutcome {
        lock.lock()
        let withdrawn = inFlightWithdrawnLocked
        lock.unlock()
        if withdrawn || body == nil {
            acknowledge(events.count)
            reportDiscarded(events, reason: withdrawn ? .collectionDisabled : (refusal ?? .notSerializable))
            outcomes.drop(
                status: 0, count: events.count,
                reason: withdrawn ? .collectionDisabled : (refusal ?? .notSerializable))
            return .dropped
        }
        guard let body else { return .dropped }
        switch transport.sendCapture(body) {
        case .retryable(let hint):
            transportFailed()
            return requeue(hint, uncertainEvents: events)
        case .response(let status, let raw, let hint):
            transportFailures = 0
            guard let receipt = CaptureAcknowledgement.decode(raw, status: status, events: events.map(\.value)) else {
                return requeue(hint, uncertainEvents: events)
            }
            lock.lock()
            let retained = inFlight.prefix(events.count).enumerated().compactMap {
                index, event -> QueuedAnalyticsEvent? in
                if receipt.retryIndices.contains(index) {
                    event.retryPending = true
                    return event
                }
                storedBytes -= persistedSize(event)
                return nil
            }
            inFlight = retained + inFlight.dropFirst(events.count)
            persistLocked()
            lock.unlock()
            for (index, event) in events.enumerated() where !receipt.retryIndices.contains(index) {
                let reason = receipt.rejectionReasons[index]
                report(
                    [event], outcome: reason == nil ? "queued" : "rejected", reason: reason?.rawValue ?? "",
                    status: status, refusal: receipt.refusals[index])
            }
            outcomes.delivered(receipt.delivered)
            if let first = receipt.rejected.first {
                let reason = receipt.rejected.allSatisfy { $0 == first } ? first : .mixedRejection
                outcomes.drop(status: status, count: receipt.rejected.count, reason: reason)
            }
            if !receipt.retryIndices.isEmpty { return requeue(hint) }
            retryNotBeforeMs = 0
            retryDelayMs = 0
            return receipt.rejected.isEmpty ? .delivered : .dropped
        }
    }

    private func transportFailed() {
        guard transportFailures <= AnalyticsClient.unreachableAfterFailures else { return }
        transportFailures += 1
        if transportFailures == AnalyticsClient.unreachableAfterFailures {
            outcomes.unreachable(failures: transportFailures)
        }
    }

    private func requeue(_ hint: Int64?, uncertainEvents: [QueuedAnalyticsEvent] = []) -> ChunkOutcome {
        locked(lock) { for event in uncertainEvents { event.retryPending = true } }
        retryDelayMs = min(max(retryDelayMs * 2, 1000), 60000)
        let base = min(max(retryDelayMs, hint ?? 0), 60000)
        let delay = RetryBackoff.withJitter(base, random: random)
        let (deadline, overflow) = now().addingReportingOverflow(delay)
        retryNotBeforeMs = overflow ? Int64.max : deadline
        let retry = retryInFlight()
        reportDiscarded(retry.events, reason: retry.disabled ? .collectionDisabled : .queueOverflow)
        outcomes.drop(
            status: 0, count: retry.events.count, reason: retry.disabled ? .collectionDisabled : .queueOverflow)
        return retry.disabled ? .withdrawn : .requeued
    }

    private func splitBatch(
        _ batch: [QueuedAnalyticsEvent]
    ) -> [(events: [QueuedAnalyticsEvent], body: String?, refusal: DeliveryErrorReason?)] {
        guard let body = envelope(batch.map(\.value)) else {
            if batch.count <= 1 {
                return [(batch, nil, .notSerializable)]
            }
            let mid = batch.count / 2
            return splitBatch(Array(batch[0..<mid])) + splitBatch(Array(batch[mid...]))
        }
        let bytes = body.utf8.count
        if bytes <= AnalyticsClient.splitThresholdBytes {
            return [(batch, body, nil)]
        }
        if batch.count == 1 {
            if bytes > AnalyticsClient.singleEventMaxBytes {
                AnecticoLog.w("capture event serialized size \(bytes) exceeds the server's 1 MiB cap")
                return [(batch, nil, .payloadTooLarge)]
            }
            return [(batch, body, nil)]
        }
        let mid = batch.count / 2
        return splitBatch(Array(batch[0..<mid])) + splitBatch(Array(batch[mid...]))
    }

    private func envelope(_ batch: [[String: Any]]) -> String? {
        Json.string(["events": batch])
    }

    private func baseEvent(_ event: String, _ distinctId: String) -> [String: Any] {
        [
            "event": event,
            "distinct_id": distinctId,
            "session_id": session.getSessionId(),
            "timestamp": eventTime(),
        ]
    }

    private func withGroups(_ properties: [String: Any]?) -> [String: Any]? {
        let sanitized = properties.map { Json.sanitizeObject($0) }
        let groups = identity.getGroups()
        var merged: [String: Any] = [:]
        for (key, value) in releaseProperties {
            merged[key] = value
        }
        for (key, value) in sanitized ?? [:] {
            merged[key] = value
        }
        if groups.isEmpty || merged["$groups"] != nil {
            return merged.isEmpty ? nil : merged
        }
        var groupMap: [String: Any] = [:]
        for (type, key) in groups {
            groupMap[type] = key
        }
        merged["$groups"] = groupMap
        return merged
    }

    @discardableResult
    private func admit(
        messageId: String? = nil, onAdmitted: () -> Void = {}, condition: () -> Bool = { true },
        _ build: () -> [String: Any]
    ) -> Bool {
        lock.lock()
        guard credentialAvailable, !disabled, !admissionsClosed, condition() else { lock.unlock(); return false }
        var event = build()
        if event["message_id"] == nil { event["message_id"] = messageId ?? newMessageID() }
        outcomes.recorded(1)
        let pending = QueuedAnalyticsEvent(event)
        let body = envelope([event])
        let refusal: DeliveryErrorReason? =
            body == nil
            ? .notSerializable
            : ((body?.utf8.count ?? 0) > Self.singleEventMaxBytes ? .payloadTooLarge : nil)
        if let refusal {
            lock.unlock()
            reportDiscarded([pending], reason: refusal)
            outcomes.drop(status: 0, count: 1, reason: refusal)
            return false
        }
        queue.append(pending)
        storedBytes += persistedSize(pending)
        let evicted = capLocked()
        if !evicted.isEmpty { persistLocked() } else { eventStore?.append(event) }
        onAdmitted()
        lock.unlock()
        reportDiscarded(evicted, reason: .queueOverflow)
        outcomes.drop(status: 0, count: evicted.count, reason: .queueOverflow)
        return true
    }

    func withApplicationSubject<T>(_ body: (ApplicationSubject) throws -> T) rethrows -> T {
        try locked(lock) {
            try body(
                ApplicationSubject(
                    generation: identityGeneration, epoch: applicationEpoch,
                    active: !admissionsClosed, withdrawn: disabled,
                    collectionAvailable: credentialAvailable && !disabled && !admissionsClosed,
                    binding: FlagEvaluationBinding(
                        uncheckedID: identity.getDistinctId(), properties: personProperties,
                        groups: Dictionary(uniqueKeysWithValues: identity.getGroups())),
                    sessionID: session.peekSessionId))
        }
    }

    func observeApplicationChanges(_ name: String, _ invalidate: @escaping (_ withdrawn: Bool) -> Void) {
        locked(lock) { applicationInvalidators[name] = invalidate }
    }

    private func invalidateApplicationLocked() {
        applicationEpoch &+= 1
        clearFlagExposuresLocked()
        for invalidate in applicationInvalidators.values { invalidate(disabled) }
    }

    func clearFlagExposuresLocked() { flagExposures.removeAll() }

    @discardableResult
    func admitFlagExposure(
        subject: ApplicationSubject, binding: FlagEvaluationBinding,
        key: String, decision: FlagDecision, testCaseID: String?, isCurrent: () -> Bool = { true }
    ) -> Bool {
        guard let value = decision.value else { return false }
        let dedup = try? ApplicationWire.encode([
            binding.distinctID, key, value.foundationValue,
            decision.definitionVersion as Any? ?? NSNull(),
        ])
        guard let dedup else { return false }
        let admitted = admit(
            onAdmitted: { flagExposures.insert(dedup) },
            condition: {
                identityGeneration == subject.generation && applicationEpoch == subject.epoch && isCurrent()
                    && identity.getDistinctId().utf8.elementsEqual(binding.distinctID.utf8)
                    && !flagExposures.contains(dedup) && flagExposures.count < 10_000
            }
        ) {
            var event = baseEvent("$feature_flag_called", binding.distinctID)
            var props: [String: Any] = [
                "$feature_flag": key, "$feature_flag_response": value.foundationValue,
                "$feature_flag_evaluation_status": decision.state.rawValue, "$feature_flag_evaluation": "remote",
                "$feature_flag_input_context": decision.inputContext.toDictionary(),
            ]
            if let fallback = decision.reportedFallback { props["$feature_flag_is_fallback"] = fallback }
            if let version = decision.definitionVersion { props["$feature_flag_version"] = version }
            if let testCaseID { props["$feature_flag_test_case_id"] = testCaseID }
            event["properties"] = withGroups(props)
            return event
        }
        if admitted && size() >= flushAt { flushAsync() }
        return admitted
    }

    private func size() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return queue.count
    }

    private func takeBatch() -> [QueuedAnalyticsEvent]? {
        lock.lock()
        defer { lock.unlock() }
        guard !disabled, !queue.isEmpty else { return nil }
        let count = min(retryPrefixCount > 0 ? retryPrefixCount : AnalyticsClient.maxEventsPerBatch, queue.count)
        retryPrefixCount = 0
        let batch = Array(queue.prefix(count))
        queue.removeFirst(count)
        inFlight = batch
        inFlightConsentEpoch = consentEpoch
        persistLocked()
        return batch
    }

    private func acknowledge(_ count: Int) {
        lock.lock()
        let acknowledgedCount = min(count, inFlight.count)
        storedBytes -= inFlight.prefix(acknowledgedCount).reduce(0) { $0 + persistedSize($1) }
        inFlight.removeFirst(acknowledgedCount)
        persistLocked()
        lock.unlock()
    }

    private func retryInFlight() -> (events: [QueuedAnalyticsEvent], disabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if inFlightWithdrawnLocked {
            let dropped = inFlight
            storedBytes -= inFlight.reduce(0) { $0 + persistedSize($1) }
            inFlight.removeAll()
            persistLocked()
            return (dropped, true)
        }
        queue.insert(contentsOf: inFlight, at: 0)
        retryPrefixCount = inFlight.count
        inFlight.removeAll()
        let evicted = capLocked()
        persistLocked()
        return (evicted, false)
    }

    private func capLocked() -> [QueuedAnalyticsEvent] {
        var evicted: [QueuedAnalyticsEvent] = []
        while !queue.isEmpty && (queue.count > maxQueueSize || storedBytes > AnalyticsClient.maxQueueBytes) {
            let event = queue.removeFirst()
            storedBytes -= persistedSize(event)
            evicted.append(event)
            retryPrefixCount = max(0, retryPrefixCount - 1)
        }
        return evicted
    }

    private func persistedSize(_ event: QueuedAnalyticsEvent) -> Int {
        (Json.string(event.value)?.utf8.count ?? 0) + 1
    }

    private var inFlightWithdrawnLocked: Bool { disabled || inFlightConsentEpoch != consentEpoch }

    private func persistLocked() {
        guard !disabled else { return }
        let owned = inFlightConsentEpoch == consentEpoch ? inFlight : []
        eventStore?.save(
            (owned + queue).map(\.value), retryPrefixCount: owned.isEmpty ? retryPrefixCount : owned.count)
    }

    func queueSize() -> Int {
        size()
    }
}

final class QueuedAnalyticsEvent {
    let value: [String: Any]
    var retryPending = false
    var messageId: String { value["message_id"] as? String ?? "" }
    var name: String { value["event"] as? String ?? "" }

    init(_ value: [String: Any]) { self.value = value }
}
