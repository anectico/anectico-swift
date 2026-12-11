import Foundation

@_spi(Experimental) public enum NativeReplayRecordingState: String { case disabled, recording, paused, refused }
@_spi(Experimental) public struct NativeReplayStatus {
    public let state: NativeReplayRecordingState
    public let refusal: NativeReplayRefusal?
    public let format = "native_structural"
    public let formatVersion = 1
    public let settingsRevision: String?
}
@_spi(Experimental) public enum NativeReplayRetryReason: String {
    case transport, uncertainReceipt = "uncertain_receipt", backoff, busy
}
@_spi(Experimental) public enum NativeReplayUploadOutcome: Equatable {
    case acceptedRetentionUnknown, idle, cancelled
    case refused(status: Int?), retry(reason: NativeReplayRetryReason, retryAfterMs: Int64)
}
@_spi(Experimental) public struct NativeReplayDiagnostics {
    public let pendingChunks: Int, spoolBytes: Int
    public let localLossChunks: Int, acceptedChunksRetentionUnknown: Int
    public let losses: [NativeReplayGapReason: Int]
    public let spoolAvailable: Bool
}

@_spi(Experimental) public final class NativeReplayController: @unchecked Sendable {
    private struct Context {
        let token: String, generation: UInt64, expires: Int64; let stamp: [UInt64]; var frameOffer: Int64?
    }
    private struct Recording {
        let id: String, originWall: Int64, originMono: Int64
        var index = 0, sourceSequence: UInt32 = 1
        var lastFingerprint: UInt64?
        var buffered = false
        var stream = NativeReplayStream()
        var extractor = NativeReplayExtractor()
    }
    private struct Loss {
        var from: Int, to: Int, events: Int, frames: Int, known: Bool, saturated: Bool
        func event(_ reason: NativeReplayGapReason, at: Int) -> NativeReplayEvent {
            NativeReplayEvent(
                at: at,
                content: .gap(
                    NativeReplayGap(
                        reason: reason, from: min(from, at), to: at,
                        events: known ? events : 0, frames: known ? frames : 0, known: known, saturated: saturated)))
        }
    }
    private let performance = NativeReplayPerformance()
    private let encoder = NativeReplayCanonicalEncoder()
    #if ANECTICO_REPLAY_PROFILE
    @_spi(AnecticoBridge) public func performanceCounters() -> [String: Double] { fenced { performance.counters() } }
    #endif
    #if ANECTICO_REPLAY_PROFILE || ANECTICO_REPLAY_QUALIFICATION
    private var profileObservationMono: Int64?
    @_spi(AnecticoBridge) public func performanceCaptureUptimeMs() -> Int64? { fenced { profileObservationMono } }
    #endif
    private let lock = NSRecursiveLock()
    private let instance = UUID().uuidString.lowercased()
    private var generation: UInt64 = 1
    private var ownerGeneration: UInt64 = 0, consentGeneration: UInt64 = 0, sessionGeneration: UInt64 = 0
    private var configGeneration: UInt64 = 0, policyGeneration: UInt64 = 0
    private var options: NativeReplayOptions
    private var recipient: String
    private let captureEndpoint: String, captureApiKey: String
    private var transport: NativeReplayTransport
    private let wallClock: () -> Int64, monotonicClock: () -> Int64, telemetrySession: () -> String
    private let random: () -> Double
    private var lastTelemetrySession: String
    private let spool: NativeReplaySpool
    private var owner: String?, consent = false, foreground = true, closed = false, shuttingDown = false
    private var policy: NativeReplayPolicy?, context: Context?, recording: Recording?
    private var cancellation = ApplicationCancellation(), policyCancellation = ApplicationCancellation()
    private var inFlight: String?, policyFetching = false
    private var nextAttempt: Int64 = 0, nextPolicyFetch: Int64 = 0
    private var retryCount = 0, accepted = 0, lostChunks = 0
    private var transportFailures = 0, deliveryNotice: DeliveryError?
    private var deliveryErrors: ((DeliveryError) -> Void)?
    private var pendingLoss: [NativeReplayGapReason: Loss] = [:], lossCounts: [NativeReplayGapReason: Int] = [:]
    private var timer: DispatchSourceTimer?
    private var persistenceDeadline: DispatchWorkItem?
    private var recoveryGapPending = false
    private let automaticWorker: Bool
    private final class PendingSnapshot {
        let id = UUID()
        var events: [NativeReplayEvent]
        var endedEpisodes = Set<String>()
        var fingerprint: UInt64?
        var buffered: Bool
        var raw: [NativeReplayRawNode] = []
        var screen: String?
        var viewport: NativeReplayViewport?
        var observedAt: Int?
        init(_ events: [NativeReplayEvent], fingerprint: UInt64? = nil, buffered: Bool = false) {
            self.events = events; self.fingerprint = fingerprint; self.buffered = buffered
        }
    }
    private var pendingNative: PendingSnapshot?
    private var traversalTimes: [Int64] = []
    private let nativeExecutor: AsyncExecutor?
    private var storageFailed = false
    private let workerQueue = DispatchQueue(
        label: "com.anectico.native-replay", qos: .utility, autoreleaseFrequency: .workItem)

    @_spi(Testing) public convenience init(
        options: NativeReplayOptions, captureEndpoint: String, captureApiKey: String, spoolDirectory: URL
    ) throws {
        try self.init(
            options: options, captureEndpoint: captureEndpoint, captureApiKey: captureApiKey,
            spoolDirectory: spoolDirectory,
            transport: options.transport ?? HTTPNativeReplayTransport(), wallClock: nowMillis,
            monotonicClock: { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }, startWorker: true)
    }
    init(
        options: NativeReplayOptions, captureEndpoint: String, captureApiKey: String, spoolDirectory: URL,
        transport: NativeReplayTransport, wallClock: @escaping () -> Int64, monotonicClock: @escaping () -> Int64,
        telemetrySession: @escaping () -> String = { "" }, nativeExecutor: AsyncExecutor? = nil,
        random: @escaping () -> Double = { Double.random(in: 0..<1) }, startWorker: Bool
    ) throws {
        try options.validate(captureEndpoint: captureEndpoint, captureApiKey: captureApiKey)
        var normalized = options; normalized.endpoint = try NativeReplayOptions.origin(options.endpoint)
        self.options = normalized; recipient = normalized.recipient;
        self.captureEndpoint = try NativeReplayOptions.origin(captureEndpoint);
        self.captureApiKey = captureApiKey
        self.transport = transport; self.wallClock = wallClock; self.monotonicClock = monotonicClock;
        self.telemetrySession = telemetrySession; self.random = random
        lastTelemetrySession = telemetrySession();
        spool = NativeReplaySpool(directory: spoolDirectory, limits: normalized.limits);
        self.nativeExecutor = nativeExecutor;
        automaticWorker = startWorker
        storageFailed = !spool.available
        if spool.hadUnverifiableRecovery { lossCounts[.spoolLimit] = 1; recoveryGapPending = true }
        let pin = recipient
        if !spool.items.allSatisfy({ $0.recipient == pin }) {
            lostChunks = spool.items.count; storageFailed = !spool.purge()
        }
        if startWorker { startWorkerTimer() }
    }
    deinit {
        pendingExternal?.finish(.cancelled); pendingNative?.events.removeAll(); pendingNative?.raw.removeAll();
        pendingNative?.endedEpisodes.removeAll(); timer?.cancel(); persistenceDeadline?.cancel();
        cancellation.cancel(); policyCancellation.cancel()
    }
    private var sourceInvalidationObserver: (() -> Void)?
    @_spi(AnecticoBridge) public func observeReplayInvalidation(_ observer: (() -> Void)?) {
        fenced { sourceInvalidationObserver = observer }
    }
    private func publishReplayInvalidation() {
        guard let observer = sourceInvalidationObserver else { return }
        DispatchQueue.main.async(execute: observer)
    }
    private var policyReadyObserver: ((Bool) -> Void)?
    private var reportedPolicyReady: Bool?
    @_spi(AnecticoBridge) public func observeReplayPolicyReady(_ observer: ((Bool) -> Void)?) {
        fenced {
            policyReadyObserver = observer; reportedPolicyReady = nil
        }
    }
    private func publishPolicyReadiness() {
        guard let observer = policyReadyObserver else { return }
        let ready =
            !closed && !shuttingDown && options.enabled && foreground && owner != nil && consent
            && policy?.enabled == true && policy?.adapters.contains(options.adapter.rawValue) == true
        if ready != reportedPolicyReady {
            reportedPolicyReady = ready
            DispatchQueue.main.async { observer(ready) }
        }
    }
    func onDeliveryError(_ handler: ((DeliveryError) -> Void)?) {
        fenced { deliveryErrors = handler }
    }
    private func announceDeliveryNotice() {
        let (notice, handler) = fenced { () -> (DeliveryError?, ((DeliveryError) -> Void)?) in
            defer { deliveryNotice = nil }
            return (deliveryNotice, deliveryErrors)
        }
        guard let notice, let handler else { return }
        handler(notice)
    }
    private func unanswered() {
        guard transportFailures <= AnalyticsClient.unreachableAfterFailures else { return }
        transportFailures += 1
        guard transportFailures == AnalyticsClient.unreachableAfterFailures else { return }
        AnecticoLog.w(
            "replay upload endpoint unreachable after \(transportFailures) consecutive attempts "
                + "with no HTTP response; chunks stay spooled and keep retrying")
        deliveryNotice = DeliveryError(status: 0, dropped: 0, reason: .unreachable)
    }
    private func noteRefusal(status: Int) {
        let reason = DeliveryErrorReason.forStatus(status)
        AnecticoLog.w(
            "replay chunk refused with HTTP \(status) (\(reason.rawValue)); "
                + "the recording stopped and its unsent chunks were discarded")
        deliveryNotice = DeliveryError(status: status, dropped: 1, reason: reason)
    }
    private func fenced<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { publishPolicyReadiness(); lock.unlock() }; return try body()
    }
    private func startWorkerTimer() {
        let timer = DispatchSource.makeTimerSource(queue: workerQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                await self.refreshPolicyIfDue()
                _ = await self.flush(final: false, sealOpen: false)
            }
        }
        self.timer = timer; timer.resume()
    }
    private func invalidate(purge: Bool, rotate: Bool = true) {
        publishReplayInvalidation()
        generation &+= 1; context = nil; recording?.lastFingerprint = nil;
        let external = pendingExternal; pendingExternal = nil; external?.finish(.cancelled); cancellation.cancel();
        cancellation = ApplicationCancellation()
        policyCancellation.cancel(); policyCancellation = ApplicationCancellation(); policyFetching = false
        inFlight = nil; pendingNative?.events.removeAll(); pendingNative?.raw.removeAll();
        pendingNative?.endedEpisodes.removeAll();
        pendingNative = nil; nextAttempt = 0; retryCount = 0
        if purge {
            encoder.reset()
            persistenceDeadline?.cancel(); persistenceDeadline = nil
            lostChunks = min(10_000, lostChunks + spool.items.count)
            if !spool.purge() { storageFailed = true }
        }
        if rotate { recording = nil; pendingLoss.removeAll() }
    }
    private func loss(_ reason: NativeReplayGapReason, at: Int, events: Int = 0, frames: Int = 0, known: Bool = true) {
        publishReplayInvalidation()
        lossCounts[reason] = min(10_000, (lossCounts[reason] ?? 0) + max(1, events))
        var value = pendingLoss[reason] ?? Loss(from: at, to: at, events: 0, frames: 0, known: known, saturated: false)
        value.to = at; value.known = value.known && known
        value.saturated = value.saturated || value.events + events > 10_000 || value.frames + frames > 1200
        value.events = min(10_000, value.events + events); value.frames = min(1200, value.frames + frames)
        pendingLoss[reason] = value
        recording?.lastFingerprint = nil
        recording?.stream.frameID = nil; recording?.stream.nodes.removeAll();
        recording?.stream.inputEpisodes.removeAll()
    }
    private var limits: NativeReplayLimits { options.limits.narrowed(by: policy?.limits ?? .hard) }
    private var privacy: NativeReplayPrivacy {
        var p = options.privacy; p.maskRules += policy?.masks ?? []; p.blockRules += policy?.blocks ?? []; return p
    }
    private func elapsed() -> Int {
        max(0, min(600_000, Int(monotonicClock() - (recording?.originMono ?? monotonicClock()))))
    }
    private func housekeeping() {
        let wall = wallClock(), mono = monotonicClock()
        if (lastObservedWall.map { wall < $0 } ?? false) || (lastObservedMono.map { mono < $0 } ?? false) {
            invalidate(purge: true); policy = nil; expiredPolicy = true; policyGeneration &+= 1
        }
        lastObservedWall = wall; lastObservedMono = mono
        if let policy, !policy.valid(wall: wallClock(), mono: monotonicClock()) {
            invalidate(purge: true); self.policy = nil; policyGeneration &+= 1
            expiredPolicy = true
        }
        if let first = spool.items.first,
            wallClock() < first.admittedAt || wallClock() - first.admittedAt >= Int64(limits.spoolAgeMs)
        {
            loss(.spoolLimit, at: elapsed(), known: false); invalidate(purge: true)
        }
        let session = telemetrySession()
        if session != lastTelemetrySession {
            sessionGeneration &+= 1; invalidate(purge: true); lastTelemetrySession = session
        }
        if let r = recording,
            monotonicClock() < r.originMono || monotonicClock() - r.originMono >= 600_000 || r.index >= 1000
                || r.stream.eventCount >= 10_000 || r.stream.frameCount >= 1200 || r.extractor.handlesExhausted
        {
            sessionGeneration &+= 1; invalidate(purge: true)
        }
    }
    private var currentStamp: [UInt64] {
        [ownerGeneration, consentGeneration, sessionGeneration, configGeneration, policyGeneration]
    }
    private var expiredPolicy = false
    private var lastObservedWall: Int64?
    private var lastObservedMono: Int64?
    private func refusal(upload: Bool = false) -> NativeReplayRefusal? {
        housekeeping()
        if closed || !options.enabled || (!upload && shuttingDown) { return .disabled }
        if owner == nil { return .noOwner }
        if !consent { return .noConsent }
        guard let policy else { return expiredPolicy ? .policyExpired : .policyUnavailable }
        if !policy.enabled || !policy.adapters.contains(options.adapter.rawValue) || !limits.permitsWork {
            return .policyUnavailable
        }
        if !foreground && !upload { return .disabled }
        if storageFailed || !spool.available { return .spoolUnavailable }
        return nil
    }
    private func ensureRecording() {
        if recording == nil {
            recording = Recording(id: Ids.uuid(), originWall: wallClock(), originMono: monotonicClock())
            if recoveryGapPending { recoveryGapPending = false; loss(.spoolLimit, at: 0, known: false) }
        }
    }
    @discardableResult
    public func start() -> NativeReplayStatus {
        fenced {
            let reason = refusal()
            let state: NativeReplayRecordingState =
                closed || !options.enabled ? .disabled : !foreground ? .paused : reason == nil ? .recording : .refused
            if reason == nil { ensureRecording() }
            return NativeReplayStatus(state: state, refusal: reason, settingsRevision: policy?.revision)
        }
    }
    @discardableResult
    public func bindReplayOwner(_ ownerID: String) throws -> NativeReplayStatus {
        try fenced {
            guard ApplicationWire.identifier(ownerID) else { throw NativeReplayValidation.invalid }
            guard !closed && !shuttingDown else { return start() }
            if owner?.utf8.elementsEqual(ownerID.utf8) != true {
                ownerGeneration &+= 1
                if owner != nil { consentGeneration &+= 1; consent = false }
                invalidate(purge: owner != nil); owner = ownerID
            }
            return start()
        }
    }
    @discardableResult
    public func grantReplayConsent() -> NativeReplayStatus {
        fenced {
            guard !closed && !shuttingDown else { return start() }
            if !consent { consentGeneration &+= 1; invalidate(purge: false); consent = true }
            if automaticWorker && timer == nil { startWorkerTimer() }
            return start()
        }
    }
    @discardableResult
    public func withdrawReplayConsent() -> Bool {
        fenced {
            consentGeneration &+= 1; consent = false; invalidate(purge: true)
            timer?.cancel(); timer = nil; return spool.available
        }
    }
    func reset() {
        fenced {
            ownerGeneration &+= 1; consentGeneration &+= 1; sessionGeneration &+= 1; owner = nil; consent = false;
            invalidate(purge: true)
        }
    }
    func identityControlRequested(_ distinctID: String) {
        fenced {
            guard let owner, !owner.utf8.elementsEqual(distinctID.utf8), !distinctID.isEmpty else {
                return
            }
            reset()
        }
    }
    @_spi(AnecticoBridge) public func sourcePrivacyChanged() {
        fenced {
            configGeneration &+= 1; invalidate(purge: true)
        }
    }
    @_spi(AnecticoBridge) public func sessionChanged() {
        fenced {
            sessionGeneration &+= 1; invalidate(purge: true)
        }
    }
    @_spi(AnecticoBridge) public func setForeground(_ value: Bool) {
        fenced {
            guard !closed, foreground != value else { return }
            if !value {
                do { try persistPendingChunk() } catch { storageFailed = true; invalidate(purge: true) }
                loss(.paused, at: elapsed(), known: false)
            } else if pendingLoss[.paused] != nil {
                pendingLoss[.paused]?.to = elapsed()
            }
            foreground = value; invalidate(purge: false, rotate: false)
        }
    }
    @_spi(AnecticoBridge) public func selectReplaySource(
        _ mode: NativeReplaySourceMode, adapter: NativeReplayAdapter
    ) throws {
        try fenced {
            var next = options; next.sourceMode = mode; next.adapter = adapter
            try next.validate(captureEndpoint: captureEndpoint, captureApiKey: captureApiKey)
            if mode != options.sourceMode || adapter != options.adapter {
                configGeneration &+= 1; invalidate(purge: true); storageFailed = !spool.available; options = next;
                recipient = next.recipient
            }
        }
    }
    @_spi(AnecticoBridge) public func reconfigure(_ next: NativeReplayOptions) throws {
        try fenced {
            try next.validate(captureEndpoint: captureEndpoint, captureApiKey: captureApiKey)
            guard !closed && !shuttingDown else { throw NativeReplayValidation.cancelled }
            configGeneration &+= 1; invalidate(purge: true); storageFailed = !spool.available; options = next;
            recipient = next.recipient
            options.endpoint = try NativeReplayOptions.origin(next.endpoint); recipient = options.recipient
            if let transport = next.transport { self.transport = transport }
        }
    }
    func installPolicy(_ data: Data) throws {
        try fenced {
            do {
                let next = try NativeReplayPolicy.decode(
                    data, projectID: options.projectID, wall: wallClock(), mono: monotonicClock())
                guard !closed && !shuttingDown else { throw NativeReplayValidation.cancelled }
                if policy?.fingerprint == next.fingerprint { publishReplayInvalidation() }
                if policy?.fingerprint != next.fingerprint {
                    policyGeneration &+= 1; invalidate(purge: policy != nil || !next.enabled)
                }
                policy = next; expiredPolicy = false
                if spool.bytes > limits.spoolBytes || spool.items.count > limits.spoolChunks
                    || !spool.items.allSatisfy({ item in
                        item.recipient == recipient && ownerMatches(item.metadata["distinct_id"] as? String)
                            && item.metadata["settings_revision"] as? String == next.revision
                            && item.metadata["adapter_id"] as? String == options.adapter.rawValue
                            && item.metadata["source_mode"] as? String == options.sourceMode.rawValue
                            && wallClock() >= item.admittedAt
                            && wallClock() - item.admittedAt < Int64(limits.spoolAgeMs)
                    })
                {
                    invalidate(purge: true)
                }
            } catch {
                policyGeneration &+= 1; invalidate(purge: true); policy = nil; expiredPolicy = false; throw error
            }
        }
    }
    public func refreshPolicy() async { await refreshPolicyIfDue(force: true) }
    private func refreshPolicyIfDue(force: Bool = false) async {
        let work: (NativeReplayRequest, ApplicationCancellation, UInt64, NativeReplayTransport)? = fenced {
            housekeeping()
            guard !closed, !shuttingDown, options.enabled, foreground, !policyFetching,
                force || monotonicClock() >= nextPolicyFetch
            else { return nil }
            nextPolicyFetch = monotonicClock() + 15_000; policyFetching = true
            let request = NativeReplayRequest(
                url: URL(string: captureEndpoint + "/api/v1/capture/config")!, method: "GET", apiKey: captureApiKey,
                body: nil)
            return (request, policyCancellation, generation, transport)
        }
        guard let (request, cancel, gen, transport) = work else { return }
        let result = await transport.send(request, cancellation: cancel)
        fenced {
            guard generation == gen, !cancel.isCancelled, !closed, !shuttingDown else { return }
            policyFetching = false
            guard case .response(let status, let data, _) = result, status == 200 else {
                policyGeneration &+= 1; invalidate(purge: true); policy = nil; return
            }
            try? installPolicy(data)
        }
    }
    @_spi(AnecticoBridge) public func measureReplaySource<T>(_ body: () throws -> T) rethrows -> T {
        try performance.measure("bridge-source", body)
    }
    @_spi(AnecticoBridge) public func nextReplayAdmissionAt() -> Int64 {
        fenced {
            let now = monotonicClock(), interval = Int64((1000 + limits.framesPerSecond - 1) / limits.framesPerSecond)
            var next = now
            func deadline(_ times: [Int64], limit: Int, evenly: Bool) -> Int64 {
                let recent = times.filter { $0 > now - 1000 && $0 <= now }
                var value = now
                if evenly, let last = recent.last { value = max(value, last + interval) }
                if recent.count >= limit { value = max(value, recent[recent.count - limit] + 1000) }
                return value
            }
            next = max(next, deadline(traversalTimes, limit: limits.framesPerSecond, evenly: true))
            if let r = recording {
                next = max(
                    next,
                    deadline(
                        r.stream.frameTimes.map { r.originMono + Int64($0) }, limit: limits.framesPerSecond,
                        evenly: true))
                next = max(
                    next,
                    deadline(
                        r.stream.eventTimes.map { r.originMono + Int64($0) }, limit: limits.eventsPerSecond,
                        evenly: false))
            }
            return next
        }
    }
    @_spi(AnecticoBridge) public func acquireReplayCaptureContext(
        forFrame: Bool = false, reusingToken: String? = nil
    ) -> NativeReplayContextResult {
        fenced {
            if let reason = refusal() { return .refused(reason) }
            ensureRecording()
            if forFrame && !spool.hasCapacity(limits: limits, reservation: reservation) {
                return .refused(.spoolUnavailable)
            }
            if forFrame {
                let now = monotonicClock()
                traversalTimes.removeAll { $0 <= now - 1000 || $0 > now }
                guard traversalTimes.count < limits.framesPerSecond else { return .refused(.limit) }
                traversalTimes.append(now)
            }
            let lifetime = min(5000, policy!.remaining(wall: wallClock(), mono: monotonicClock()))
            let reuse = reusingToken != nil && context?.token == reusingToken && contextFailure(reusingToken!) == nil
            let token =
                reuse ? context!.token : instance + "." + String(generation) + "." + UUID().uuidString.lowercased()
            let expires = reuse ? context!.expires : monotonicClock() + lifetime
            context = Context(
                token: token, generation: generation, expires: expires, stamp: currentStamp,
                frameOffer: forFrame ? monotonicClock() : nil)
            return .context(
                NativeReplayCaptureContext(
                    token: token, remainingLifetimeMs: max(1, expires - monotonicClock()), recordingID: recording!.id,
                    elapsedMs: Int64(elapsed()), nextSourceSequence: recording!.sourceSequence,
                    monotonicNow: monotonicClock(), nextAdmissionAt: nextReplayAdmissionAt(), authorityEpoch: generation
                ))
        }
    }
    @_spi(AnecticoBridge) public func replayUnchanged(token: String, fingerprint: String) -> String {
        fenced {
            housekeeping()
            if let failure = contextFailure(token) {
                if case .cancelled = failure { return "cancelled" }; return "stale_context"
            }
            if let reason = refusal() { return reason.rawValue }
            guard fingerprint.utf8.count == 16, fingerprint.allSatisfy({ "0123456789abcdef".contains($0) }),
                let value = UInt64(fingerprint, radix: 16)
            else { return "invalid_structure" }
            guard pendingLoss.isEmpty, recording?.stream.frameID != nil, recording?.lastFingerprint == value
            else { return "resend" }
            if let offered = context?.frameOffer, traversalTimes.last == offered { traversalTimes.removeLast() }
            context?.frameOffer = nil
            return "unchanged"
        }
    }
    @_spi(AnecticoBridge) public func sourcePrivacy(token: String) -> NativeReplaySourcePrivacy? {
        fenced {
            guard refusal() == nil, contextFailure(token) == nil, options.sourceMode == .externalStructural else {
                return nil
            }
            let keys = Set(privacy.declaredLabels.keys).intersection(policy!.labelKeys)
            let labels = keys.reduce(into: [String: String]()) { result, key in
                if let text = privacy.label(key: key, eligible: keys)?["text"] as? String { result[key] = text }
            }
            return NativeReplaySourcePrivacy(
                adapter: options.adapter, settingsRevision: policy!.revision,
                maskRules: privacy.maskRules, blockRules: privacy.blockRules,
                declaredLabelKeys: keys, declaredLabels: labels, limits: limits)
        }
    }
    private final class PendingExternal {
        var bytes: Data?
        var nodeKeys: [String: String] = [:]
        var completion: ((NativeReplaySubmission) -> Void)?
        init(_ bytes: Data, _ completion: @escaping (NativeReplaySubmission) -> Void) {
            self.bytes = bytes; self.completion = completion
        }
        func finish(_ result: NativeReplaySubmission) {
            bytes = nil; nodeKeys.removeAll(); let reply = completion; completion = nil; reply?(result)
        }
    }
    private var pendingExternal: PendingExternal?
    @_spi(AnecticoBridge) public func submitReplayStructureAsync(
        token: String, sourceSequence: UInt32, events: Data, nodeKeys: [String: String] = [:],
        completion: @escaping (NativeReplaySubmission) -> Void
    ) {
        fenced {
            guard events.count <= 65_536 else { completion(.refused(.limit)); return }
            guard pendingExternal == nil else { completion(.refused(.limit)); return }
            guard nodeKeys.count <= 256,
                nodeKeys.allSatisfy({
                    $0.key.utf8.count == 17 && $0.value.utf8.count <= 64 && NativeReplayDocument.token($0.value)
                })
            else { completion(.refused(.limit)); return }
            let pending = PendingExternal(events, completion); pending.nodeKeys = nodeKeys; pendingExternal = pending
            let work = { [weak self, pending] in
                guard let self else { pending.finish(.cancelled); return }
                self.fenced {
                    guard self.pendingExternal === pending, let bytes = pending.bytes else { return }
                    self.pendingExternal = nil
                    pending.finish(
                        nativeReplayAllocationScope {
                            self.submitReplayStructure(
                                token: token, sourceSequence: sourceSequence, events: bytes, nodeKeys: pending.nodeKeys,
                                buffered: true)
                        })
                }
            }
            if let nativeExecutor { nativeExecutor(work) } else { workerQueue.async(execute: work) }
        }
    }
    private func contextFailure(_ token: String) -> NativeReplaySubmission? {
        guard token.utf8.count <= 128 else { return .refused(.staleContext) }
        let pieces = token.split(separator: ".")
        if pieces.count == 3, pieces[0] == instance, let gen = UInt64(pieces[1]), gen != generation {
            return .cancelled
        }
        guard let context, context.token == token, context.stamp == currentStamp, monotonicClock() < context.expires
        else {
            return .refused(.staleContext)
        }
        return nil
    }
    @_spi(AnecticoBridge) public func isReplayCaptureContextCurrent(_ token: String) -> Bool {
        fenced { refusal() == nil && contextFailure(token) == nil }
    }
    @_spi(AnecticoBridge) public func submitReplayStructure(
        token: String, sourceSequence: UInt32, events: Data, nodeKeys: [String: String] = [:], buffered: Bool = false
    ) -> NativeReplaySubmission {
        fenced {
            housekeeping()
            if let result = contextFailure(token) { return result }
            if let reason = refusal() { return .refused(reason) }
            guard options.sourceMode == .externalStructural else { return .refused(.wrongSource) }
            ensureRecording()
            guard sourceSequence == recording!.sourceSequence, sourceSequence > 0 else { return .refused(.outOfOrder) }
            guard nodeKeys.count <= 256,
                nodeKeys.allSatisfy({
                    $0.key.utf8.count == 17 && $0.value.utf8.count <= 64
                        && ApplicationWire.matches($0.key, "^n[0-9a-f]{16}$") && NativeReplayDocument.token($0.value)
                })
            else { return .refused(.invalidStructure) }
            let gen = generation
            do {
                let candidates = try NativeReplayDocument.records(events, candidates: true)
                var structural = candidates
                for i in structural.indices { structural[i].ordinal = recording!.stream.eventCount + i + 1 }
                var validation = recording!.stream
                try validation.admit(
                    structural, eventBytes: Array(repeating: 0, count: structural.count), limits: limits)
                let sanitized = try sanitize(candidates, nodeKeys: nodeKeys)
                var fingerprint: UInt64?
                if buffered, let frame = sanitized.first(where: \.isFrame), case .frame(_, let nodes) = frame.content {
                    fingerprint = performance.measure("fingerprint") {
                        NativeReplayFingerprint.nodes(
                            nodes, keys: nodeKeys, unsupported: sanitized.contains(where: \.isRegionMarker))
                    }
                    if sanitized.filter({ !$0.isRegionMarker }).count == 1, pendingLoss.isEmpty,
                        recording!.stream.frameID != nil,
                        recording!.lastFingerprint == fingerprint
                    {
                        if let offered = context?.frameOffer, traversalTimes.last == offered {
                            traversalTimes.removeLast()
                        }
                        return .unchanged
                    }
                }
                return commit(
                    sanitized, sequence: sourceSequence, expectedGeneration: gen,
                    fingerprint: fingerprint, coalescing: buffered)
            } catch { return rejected(error, eventCount: 0, known: false) }
        }
    }
    private func sanitize(_ events: [NativeReplayEvent], nodeKeys: [String: String]) throws -> [NativeReplayEvent] {
        var screen = recording?.stream.screen ?? "", nodes = recording?.stream.nodes ?? [:]
        var result: [NativeReplayEvent] = []
        let p = privacy
        for var event in events {
            switch event.content {
            case .screen(let declared, _): screen = declared
            case .frame(let frame, let raw):
                var states: [String: NativeReplayPrivacyState] = [:], filtered: [NativeReplayNodeRecord] = []
                for var node in raw {
                    if let parent = node.parentID, states[parent] == .blocked || states[parent] == .unsupported {
                        states[node.id] = states[parent]; continue
                    }
                    let state = p.state(
                        adapter: options.adapter.rawValue, screen: screen, key: nodeKeys[node.id],
                        primitive: node.primitive, declared: node.privacy,
                        inherited: node.parentID.flatMap { states[$0] } ?? .structural)
                    if node.parentID == nil && (state == .blocked || state == .unsupported) {
                        throw NativeReplayValidation.limit(.unsupportedUI)
                    }
                    node.privacy = state
                    if state == .blocked || state == .unsupported { node.primitive = .placeholder }
                    states[node.id] = state; filtered.append(node)
                }
                event.content = .frame(frame, filtered);
                nodes = Dictionary(uniqueKeysWithValues: filtered.map { ($0.id, $0) })
            case .tap(let frame, let node, let label?):
                let eligible = p.label(key: label.key, eligible: policy!.labelKeys)
                if eligible?["text"] as? String != label.text || nodes[node]?.privacy != .structural {
                    event.content = .tap(frame, node, nil)
                }
            default: break
            }
            result.append(event)
        }
        return result
    }
    private func ownerMatches(_ value: String?) -> Bool {
        guard let value, let owner else { return false }; return value.utf8.elementsEqual(owner.utf8)
    }
    private var reservation: Int { (min(65_536, limits.chunkBytes) + 4096) * 4 / 3 + 1024 }
    private func prepareHierarchy(
        screen: String, viewport: NativeReplayViewport, root: NativeReplaySourceNode, suppressUnchanged: Bool = false
    ) throws -> (UInt64, [NativeReplayEvent], UInt64?) {
        if let reason = refusal() { throw PreparationRefusal(reason) }
        guard options.sourceMode == .nativeHierarchy else { throw PreparationRefusal(.wrongSource) }
        guard NativeReplayDocument.token(screen) else { throw NativeReplayValidation.invalid }
        ensureRecording()
        let gen = generation, at = elapsed()
        guard pendingNative == nil, spool.hasCapacity(limits: limits, reservation: reservation) else {
            throw NativeReplayValidation.limit(.spoolLimit)
        }
        let recent = recording!.stream.frameTimes.filter { $0 > at - 1000 }
        guard recent.count < limits.framesPerSecond else { throw NativeReplayValidation.limit(.rateLimit) }
        let mono = monotonicClock()
        traversalTimes.removeAll { $0 <= mono - 1000 || $0 > mono }
        guard traversalTimes.count < limits.framesPerSecond else { throw NativeReplayValidation.limit(.rateLimit) }
        traversalTimes.append(mono)
        #if ANECTICO_REPLAY_PROFILE || ANECTICO_REPLAY_QUALIFICATION
        profileObservationMono = mono
        #endif
        var events: [NativeReplayEvent] = []
        var fingerprint: UInt64?
        if recording!.stream.screen != screen {
            events.append(NativeReplayEvent(at: at, content: .screen(screen, viewport)))
        } else if recording!.stream.viewport?.0 != viewport.width || recording!.stream.viewport?.1 != viewport.height {
            events.append(NativeReplayEvent(at: at, content: .viewport(viewport)))
        }
        do {
            let snapshot = try performance.measure("extract") {
                try recording!.extractor.extract(
                    root, screen: screen, viewport: viewport, adapter: options.adapter.rawValue,
                    privacy: privacy, limits: limits, cancelled: { self.generation != gen })
            }
            guard gen == generation else { throw NativeReplayValidation.cancelled }
            if snapshot.unsupported { events.append(regionMarker(at: at)) }
            if suppressUnchanged {
                fingerprint = performance.measure("fingerprint") {
                    NativeReplayFingerprint.nodes(
                        snapshot.nodes, keys: snapshot.keys, unsupported: snapshot.unsupported)
                }
                if events.allSatisfy(\.isRegionMarker), pendingLoss.isEmpty, recording!.stream.frameID != nil,
                    fingerprint == recording!.lastFingerprint
                {
                    traversalTimes.removeLast()
                    throw PreparationUnchanged()
                }
            }
            events.append(NativeReplayEvent(at: at, content: .frame(snapshot.id, snapshot.nodes)))
        } catch NativeReplayValidation.limit(.unsupportedUI) {
            guard gen == generation else { throw NativeReplayValidation.cancelled }
            loss(.unsupportedUI, at: at, known: false)
        }
        return (gen, events, fingerprint)
    }
    private func regionMarker(at: Int) -> NativeReplayEvent {
        NativeReplayEvent(
            at: at,
            content: .gap(
                NativeReplayGap(
                    reason: .unsupportedUI, from: at, to: at, events: 0, frames: 0, known: false, saturated: false)))
    }
    private struct PreparationUnchanged: Error {}
    private struct PreparationRefusal: Error {
        let reason: NativeReplayRefusal; init(_ reason: NativeReplayRefusal) { self.reason = reason }
    }
    public func captureHierarchy(
        screen: String, viewport: NativeReplayViewport, root: NativeReplaySourceNode
    ) -> NativeReplaySubmission {
        fenced {
            do {
                let (gen, events, _) = try prepareHierarchy(screen: screen, viewport: viewport, root: root)
                return commit(events, sequence: nil, expectedGeneration: gen)
            } catch let error as PreparationRefusal { return .refused(error.reason) } catch {
                return rejected(error, eventCount: 1, frameCount: 1)
            }
        }
    }
    public func captureHierarchyAsync(
        screen: String, viewport: NativeReplayViewport, root: NativeReplaySourceNode,
        completion: @escaping (NativeReplaySubmission) -> Void
    ) {
        captureHierarchyAsync(screen: screen, source: { (viewport, root) }, completion: completion)
    }
    func captureHierarchyAsync(
        screen: String, source: () throws -> (NativeReplayViewport, NativeReplaySourceNode),
        completion: @escaping (NativeReplaySubmission) -> Void
    ) {
        var immediate: NativeReplaySubmission?
        let work: (PendingSnapshot, UInt64)? = fenced {
            do {
                if let reason = refusal() { throw PreparationRefusal(reason) }
                guard options.sourceMode == .nativeHierarchy else { throw PreparationRefusal(.wrongSource) }
                let (viewport, root) = try source()
                let (gen, events, fingerprint) = try prepareHierarchy(
                    screen: screen, viewport: viewport, root: root, suppressUnchanged: true)
                let snapshot = PendingSnapshot(events, fingerprint: fingerprint, buffered: true);
                pendingNative = snapshot;
                return (snapshot, gen)
            } catch is PreparationUnchanged {
                immediate = .unchanged; return nil
            } catch let error as PreparationRefusal { immediate = .refused(error.reason); return nil } catch {
                immediate = rejected(error, eventCount: 1, frameCount: 1); return nil
            }
        }
        guard let (snapshot, gen) = work else { completion(immediate ?? .cancelled); return }
        enqueueNative(snapshot, generation: gen, completion: completion)
    }
    func captureUIKitHierarchyAsync(
        screen: String,
        source: (NativeReplaySourcePrivacy, () -> Bool) throws -> (NativeReplayViewport, [NativeReplayRawNode]),
        completion: @escaping (NativeReplaySubmission) -> Void
    ) {
        var immediate: NativeReplaySubmission?
        let work: (PendingSnapshot, UInt64)? = fenced {
            do {
                if let reason = refusal() { throw PreparationRefusal(reason) }
                guard options.sourceMode == .nativeHierarchy else { throw PreparationRefusal(.wrongSource) }
                guard NativeReplayDocument.token(screen) else { throw NativeReplayValidation.invalid }
                ensureRecording()
                guard pendingNative == nil, spool.hasCapacity(limits: limits, reservation: reservation) else {
                    throw NativeReplayValidation.limit(.spoolLimit)
                }
                let now = monotonicClock(), at = elapsed()
                traversalTimes.removeAll { $0 <= now - 1000 || $0 > now }
                guard traversalTimes.count < limits.framesPerSecond,
                    recording!.stream.frameTimes.filter({ $0 > at - 1000 }).count < limits.framesPerSecond
                else {
                    throw NativeReplayValidation.limit(.rateLimit)
                }
                traversalTimes.append(now)
                #if ANECTICO_REPLAY_PROFILE || ANECTICO_REPLAY_QUALIFICATION
                profileObservationMono = now
                #endif
                let gen = generation, p = privacy
                let effective = NativeReplaySourcePrivacy(
                    adapter: options.adapter, settingsRevision: policy!.revision,
                    maskRules: p.maskRules, blockRules: p.blockRules, declaredLabelKeys: policy!.labelKeys,
                    declaredLabels: [:], limits: limits)
                let (viewport, raw) = try performance.measure("snapshot") {
                    try source(effective, { self.generation != gen })
                }
                guard generation == gen else { throw NativeReplayValidation.cancelled }
                let snapshot = PendingSnapshot([], buffered: true); snapshot.raw = raw; snapshot.screen = screen;
                snapshot.viewport = viewport; snapshot.observedAt = at
                pendingNative = snapshot; return (snapshot, gen)
            } catch let error as PreparationRefusal { immediate = .refused(error.reason); return nil } catch {
                immediate = rejected(error, eventCount: 1, frameCount: 1); return nil
            }
        }
        guard let (snapshot, gen) = work else { completion(immediate ?? .cancelled); return }
        enqueueNative(snapshot, generation: gen, completion: completion)
    }
    private func prepareRawSnapshot(_ snapshot: PendingSnapshot) throws {
        guard let screen = snapshot.screen, let viewport = snapshot.viewport else { return }
        let at = snapshot.observedAt ?? elapsed()
        if recording!.stream.screen != screen {
            snapshot.events.append(NativeReplayEvent(at: at, content: .screen(screen, viewport)))
        } else if recording!.stream.viewport?.0 != viewport.width || recording!.stream.viewport?.1 != viewport.height {
            snapshot.events.append(NativeReplayEvent(at: at, content: .viewport(viewport)))
        }
        defer { snapshot.raw.removeAll() }
        do {
            let frame = try performance.measure("extract") {
                try recording!.extractor.extract(
                    snapshot.raw, viewport: viewport, screen: screen,
                    adapter: options.adapter.rawValue, privacy: privacy, limits: limits)
            }
            if frame.unsupported { snapshot.events.append(regionMarker(at: at)) }
            snapshot.fingerprint = performance.measure("fingerprint") {
                NativeReplayFingerprint.nodes(frame.nodes, keys: frame.keys, unsupported: frame.unsupported)
            }
            if snapshot.events.allSatisfy(\.isRegionMarker), pendingLoss.isEmpty, recording!.stream.frameID != nil,
                snapshot.fingerprint == recording!.lastFingerprint
            {
                if !traversalTimes.isEmpty { traversalTimes.removeLast() }
                throw PreparationUnchanged()
            }
            snapshot.events.append(NativeReplayEvent(at: at, content: .frame(frame.id, frame.nodes)))
        } catch NativeReplayValidation.limit(.unsupportedUI) { loss(.unsupportedUI, at: at, known: false) }
    }
    private func enqueueNative(
        _ snapshot: PendingSnapshot, generation gen: UInt64,
        completion: @escaping (NativeReplaySubmission) -> Void
    ) {
        let encode = { [weak self, snapshot] in
            guard let self else { completion(.cancelled); return }
            let result = self.fenced { () -> NativeReplaySubmission in
                guard self.pendingNative === snapshot, self.generation == gen else {
                    snapshot.events.removeAll(); snapshot.raw.removeAll(); snapshot.endedEpisodes.removeAll();
                    return .cancelled
                }
                do { try self.prepareRawSnapshot(snapshot) } catch {
                    self.pendingNative = nil; snapshot.events.removeAll(); snapshot.raw.removeAll()
                    if error is PreparationUnchanged { return .unchanged }
                    return self.rejected(error, eventCount: 1, frameCount: 1)
                }
                let events = snapshot.events; snapshot.events.removeAll(); self.pendingNative = nil
                let result = self.commit(
                    events, sequence: nil, expectedGeneration: gen, fingerprint: snapshot.fingerprint,
                    coalescing: snapshot.buffered)
                if case .admitted = result, self.generation == gen {
                    for id in snapshot.endedEpisodes { self.recording?.stream.inputEpisodes.remove(id) }
                }
                snapshot.endedEpisodes.removeAll()
                return result
            }
            completion(result)
        }
        if let nativeExecutor { nativeExecutor(encode) } else { workerQueue.async(execute: encode) }
    }
    public func recordTap(on source: AnyObject, declaredLabelKey: String? = nil) -> NativeReplaySubmission {
        recordAction("tap", on: source, fields: [:], label: declaredLabelKey)
    }
    public func recordInputChange(on source: AnyObject) -> NativeReplaySubmission {
        recordAction("input_change", on: source, fields: ["state": "changed_masked"])
    }
    public func recordScroll(on source: AnyObject, xPoints: Double, yPoints: Double) -> NativeReplaySubmission {
        guard [xPoints, yPoints].allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 32_768 }) else {
            return .refused(.invalidStructure)
        }
        return recordAction(
            "scroll", on: source,
            fields: [
                "x": Int((xPoints * 4).rounded(.toNearestOrAwayFromZero)),
                "y": Int((yPoints * 4).rounded(.toNearestOrAwayFromZero)),
            ])
    }
    public func endInputEpisode(on source: AnyObject) {
        fenced {
            if let id = recording?.extractor.nodeID(for: source) {
                recording?.stream.inputEpisodes.remove(id)
                if pendingNative?.events.contains(where: {
                    if case .inputChange(_, let node) = $0.content { return node == id }; return false
                }) == true {
                    pendingNative?.endedEpisodes.insert(id)
                }
            }
        }
    }
    @discardableResult
    @_spi(AnecticoBridge) public func endInputEpisode(token: String, frameID: String, nodeID: String) -> Bool {
        fenced {
            guard frameID.utf8.count == 17, nodeID.utf8.count == 17, refusal() == nil,
                contextFailure(token) == nil, options.sourceMode == .externalStructural,
                recording?.stream.frameID == frameID, let node = recording?.stream.nodes[nodeID],
                [.input, .toggle].contains(node.primitive),
                recording?.stream.inputEpisodes.contains(nodeID) == true
            else { return false }
            recording?.stream.inputEpisodes.remove(nodeID); return true
        }
    }
    private func prepareAction(
        _ kind: String, on source: AnyObject, fields: [String: Any], label: String?,
        observe: () throws -> (NativeReplayPrivacyState, [String: Any]) = { (.structural, [:]) }
    ) throws -> (UInt64, NativeReplayEvent) {
        if let reason = refusal() { throw PreparationRefusal(reason) }
        guard options.sourceMode == .nativeHierarchy else { throw PreparationRefusal(.wrongSource) }
        guard pendingNative == nil, spool.hasCapacity(limits: limits, reservation: reservation) else {
            throw NativeReplayValidation.limit(.spoolLimit)
        }
        guard let r = recording, let frame = r.stream.frameID, let id = r.extractor.nodeID(for: source),
            let node = r.stream.nodes[id]
        else { throw PreparationRefusal(.invalidStructure) }
        if kind == "input_change", r.stream.inputEpisodes.contains(id) { throw PreparationRefusal(.invalidStructure) }
        let gen = generation
        let (state, observed) = try observe()
        guard gen == generation else { throw NativeReplayValidation.cancelled }
        guard state != .blocked && state != .unsupported else { throw PreparationRefusal(.invalidStructure) }
        var extras = fields
        for (key, value) in observed { extras[key] = value }
        extras["frame_id"] = frame; extras["node_id"] = id
        if kind == "tap", state == .structural, node.privacy == .structural,
            let label = privacy.label(key: label, eligible: policy!.labelKeys)
        {
            extras["declared_label"] = label
        }
        guard gen == generation else { throw NativeReplayValidation.cancelled }
        let content: NativeReplayEventContent
        switch kind {
        case "tap":
            let raw = extras["declared_label"] as? [String: String]
            let declaration = raw.flatMap { l in
                l["key"].flatMap { key in l["text"].map { NativeReplayLabel(key: key, text: $0) } }
            }
            content = .tap(frame, id, declaration)
        case "input_change": content = .inputChange(frame, id)
        case "scroll":
            guard let x = extras["x"] as? Int, let y = extras["y"] as? Int else { throw NativeReplayValidation.invalid }
            content = .scroll(frame, id, x, y)
        default: throw NativeReplayValidation.invalid
        }
        return (gen, NativeReplayEvent(at: elapsed(), content: content))
    }
    private func recordAction(
        _ kind: String, on source: AnyObject, fields: [String: Any], label: String? = nil
    ) -> NativeReplaySubmission {
        fenced {
            do {
                let (gen, event) = try prepareAction(kind, on: source, fields: fields, label: label)
                return commit([event], sequence: nil, expectedGeneration: gen)
            } catch let error as PreparationRefusal { return .refused(error.reason) } catch {
                return rejected(error, eventCount: 1)
            }
        }
    }
    func recordActionAsync(
        _ kind: String, on source: AnyObject, label: String? = nil,
        observe: () throws -> (NativeReplayPrivacyState, [String: Any]),
        completion: @escaping (NativeReplaySubmission) -> Void
    ) {
        var immediate: NativeReplaySubmission?
        let work: (PendingSnapshot, UInt64)? = fenced {
            do {
                let (gen, event) = try prepareAction(kind, on: source, fields: [:], label: label, observe: observe)
                let snapshot = PendingSnapshot([event], buffered: recording?.buffered ?? false);
                pendingNative = snapshot; return (snapshot, gen)
            } catch let error as PreparationRefusal { immediate = .refused(error.reason); return nil } catch {
                immediate = rejected(error, eventCount: 1); return nil
            }
        }
        guard let (snapshot, gen) = work else { completion(immediate ?? .cancelled); return }
        enqueueNative(snapshot, generation: gen, completion: completion)
    }
    private func rejected(
        _ error: Error, eventCount: Int, frameCount: Int = 0, known: Bool = true
    ) -> NativeReplaySubmission {
        if case NativeReplayValidation.cancelled = error { return .cancelled }
        if case NativeReplayValidation.limit(let reason) = error {
            loss(
                reason, at: elapsed(), events: eventCount, frames: frameCount, known: known && reason != .unsupportedUI);
            return .refused(.limit)
        }
        return .refused(.invalidStructure)
    }
    private func commit(
        _ candidates: [NativeReplayEvent], sequence: UInt32?, expectedGeneration: UInt64, fingerprint: UInt64? = nil,
        coalescing: Bool = false
    ) -> NativeReplaySubmission {
        guard expectedGeneration == generation else { return .cancelled }
        guard let r = recording, let policy, let owner else { return .cancelled }
        guard pendingNative == nil, spool.hasCapacity(limits: limits, reservation: reservation) else {
            loss(.spoolLimit, at: elapsed(), events: candidates.count); return .refused(.limit)
        }
        do {
            var batch = candidates
            let gaps = pendingLoss.sorted {
                $0.value.from < $1.value.from || ($0.value.from == $1.value.from && $0.key.rawValue < $1.key.rawValue)
            }
            if !gaps.isEmpty {
                let index = batch.first?.content.kind == "screen" ? 1 : 0
                let at = batch.first?.at ?? elapsed()
                batch.insert(contentsOf: gaps.map { $0.value.event($0.key, at: at) }, at: index)
            }
            guard batch.count <= 64, batch.filter(\.isFrame).count <= 8 else {
                throw NativeReplayValidation.limit(.rateLimit)
            }
            for i in batch.indices {
                batch[i].ordinal = r.stream.eventCount + i + 1
            }
            let encoded = performance.measure("encode") { encoder.encode(batch) }
            let data = encoded.data
            var next = r
            try performance.measure("admit") {
                try next.stream.admit(batch, eventBytes: encoded.eventBytes, limits: limits)
            }
            guard data.count <= limits.chunkBytes, data.count <= 262_144, let first = batch.first, let last = batch.last
            else { throw NativeReplayValidation.limit(.byteLimit) }
            let headerRecord = NativeReplayChunkHeader(
                sessionID: r.id, owner: owner, index: r.index,
                origin: r.originWall, start: r.originWall + Int64(first.at), end: r.originWall + Int64(last.at),
                adapter: options.adapter, source: options.sourceMode, revision: policy.revision)
            let header = performance.measure("encode-header") {
                encoder.encodeHeader(headerRecord)
            }
            guard refusal() == nil, expectedGeneration == generation else { return .cancelled }
            let chunk = NativeReplayChunk(
                id: Ids.uuid(), recipient: recipient, admittedAt: wallClock(), header: header, events: data,
                summary: NativeReplayChunkSummary(batch), headerRecord: headerRecord)
            let created = try performance.measure("spool") {
                try spool.append(chunk, limits: limits, coalescing: coalescing, now: monotonicClock())
            }
            if batch.contains(where: { $0.content.kind == "gap" }) { try persistPendingChunk() }
            if created { next.index += 1 } else { next.stream.decodedBytes -= 1 }
            if batch.contains(where: \.isFrame) { next.buffered = coalescing }
            scheduleOpenPersistence()
            if sequence != nil { next.sourceSequence += 1 }
            if batch.contains(where: { ["screen", "viewport", "gap"].contains($0.content.kind) }) {
                next.lastFingerprint = nil
            }
            next.lastFingerprint = fingerprint ?? next.lastFingerprint
            recording = next; pendingLoss.removeAll()
            if batch.contains(where: \.isFrame) { context?.frameOffer = nil }
            return .admitted(
                firstOrdinal: r.stream.eventCount + 1, lastOrdinal: next.stream.eventCount, eventCount: batch.count,
                frameCount: batch.filter(\.isFrame).count)
        } catch {
            if !spool.available {
                storageFailed = true; loss(.spoolLimit, at: elapsed(), known: false); invalidate(purge: true);
                return .refused(.spoolUnavailable)
            }
            return rejected(
                error, eventCount: candidates.count,
                frameCount: candidates.filter(\.isFrame).count)
        }
    }
    private func persistPendingChunk() throws {
        persistenceDeadline?.cancel(); persistenceDeadline = nil
        try performance.measure("spool") { try spool.persistOpen(limits: limits) }
    }
    private func scheduleOpenPersistence() {
        persistenceDeadline?.cancel(); persistenceDeadline = nil
        guard let deadline = spool.openDeadline, let id = spool.openID else { return }
        let task = DispatchWorkItem { [weak self] in
            self?.fenced {
                guard let self, self.spool.openID == id else { return }
                self.housekeeping()
                do { try self.persistPendingChunk() } catch {
                    self.storageFailed = true; self.loss(.spoolLimit, at: self.elapsed(), known: false);
                    self.invalidate(purge: true)
                }
            }
        }
        persistenceDeadline = task
        workerQueue.asyncAfter(
            deadline: .now() + .milliseconds(Int(max(0, deadline - monotonicClock()))), execute: task)
    }
    public func diagnostics() -> NativeReplayDiagnostics {
        fenced {
            housekeeping();
            return NativeReplayDiagnostics(
                pendingChunks: spool.items.count + (pendingNative == nil ? 0 : 1),
                spoolBytes: spool.bytes + (pendingNative == nil ? 0 : reservation), localLossChunks: lostChunks,
                acceptedChunksRetentionUnknown: accepted, losses: lossCounts,
                spoolAvailable: !storageFailed && spool.available)
        }
    }
    public func flush() async -> NativeReplayUploadOutcome { await flush(final: false) }
    private func flush(final: Bool, sealOpen: Bool = true) async -> NativeReplayUploadOutcome {
        var early: NativeReplayUploadOutcome = .idle
        let work:
            (
                NativeReplayChunk, NativeReplayRequest, ApplicationCancellation, UInt64, NativeReplayTransport,
                NativeReplayReceiptBinding
            )? = fenced {
                guard refusal(upload: final) == nil else { early = closed ? .cancelled : .idle; return nil }
                do {
                    if sealOpen {
                        try persistPendingChunk()
                    } else {
                        try performance.measure("spool") {
                            try spool.persistIfDue(now: monotonicClock(), limits: limits)
                        }
                    }
                } catch {
                    storageFailed = true; invalidate(purge: true); early = .refused(status: nil); return nil
                }
                if inFlight != nil { early = .retry(reason: .busy, retryAfterMs: 500); return nil }
                if monotonicClock() < nextAttempt {
                    early = .retry(reason: .backoff, retryAfterMs: nextAttempt - monotonicClock()); return nil
                }
                guard let item = spool.durableItems.first else { return nil }
                guard item.recipient == recipient, ownerMatches(item.metadata["distinct_id"] as? String),
                    item.metadata["settings_revision"] as? String == policy?.revision,
                    let binding = performance.measure(
                        "upload-binding", { try? item.binding(projectID: options.projectID) })
                else {
                    invalidate(purge: true); early = .refused(status: nil); return nil
                }
                let gen = generation
                let labels = performance.measure("upload-validate") {
                    item.summary?.labels ?? ((try? NativeReplayDocument.records(item.events)) ?? []).compactMap(\.label)
                }
                for label in labels {
                    let allowed =
                        privacy.label(key: label.key, eligible: policy?.labelKeys ?? [])?["text"] as? String
                        == label.text
                    guard generation == gen else { early = .cancelled; return nil }
                    if !allowed { invalidate(purge: true); early = .refused(status: nil); return nil }
                }
                guard refusal(upload: final) == nil, generation == gen else { early = .cancelled; return nil }
                var url = URLComponents(string: options.endpoint + "/api/v1/replay/chunks")!
                url.queryItems = [URLQueryItem(name: "project_id", value: options.projectID)]
                let request = NativeReplayRequest(
                    url: url.url!, method: "POST", apiKey: options.replayApiKey, body: item.body)
                inFlight = item.id; return (item, request, cancellation, generation, transport, binding)
            }
        guard let (item, request, cancel, gen, transport, binding) = work else { return early }
        let result = await transport.send(request, cancellation: cancel)
        let outcome: NativeReplayUploadOutcome = fenced {
            guard generation == gen, !cancel.isCancelled, inFlight == item.id,
                spool.items.contains(where: { $0.id == item.id })
            else { return .cancelled }
            guard refusal(upload: final) == nil, generation == gen, inFlight == item.id else { return .cancelled }
            inFlight = nil
            switch result {
            case .response(let status, let data, let advice):
                transportFailures = 0
                if status == 200 {
                    if performance.measure("upload-receipt", { binding.matches(data) }) {
                        guard spool.remove(item) else {
                            storageFailed = true; invalidate(purge: true); return .refused(status: nil)
                        }
                        accepted = min(10_000, accepted + 1); retryCount = 0; nextAttempt = 0;
                        return .acceptedRetentionUnknown
                    }
                    return retry(.uncertainReceipt, advice: advice)
                }
                if status == 408 || status == 429 || status >= 500 { return retry(.transport, advice: advice) }
                noteRefusal(status: status)
                invalidate(purge: true); policy = nil; nextPolicyFetch = 0; return .refused(status: status)
            case .failure(let failure):
                if failure.kind == .cancelled { return .cancelled }
                if failure.kind == .transportError && failure.status == nil {
                    unanswered()
                } else {
                    transportFailures = 0
                }
                if failure.retryable { return retry(.transport, advice: failure.retryAfterMs) }
                if let status = failure.status { noteRefusal(status: status) }
                invalidate(purge: true); policy = nil; nextPolicyFetch = 0; return .refused(status: failure.status)
            }
        }
        announceDeliveryNotice()
        return outcome
    }
    private func retry(_ reason: NativeReplayRetryReason, advice: Int64?) -> NativeReplayUploadOutcome {
        retryCount = min(6, retryCount + 1)
        let delay = RetryBackoff.withJitter(
            max(Int64(500 * (1 << (retryCount - 1))), min(max(advice ?? 0, 0), BackoffGate.maxDelayMs)),
            random: random)
        nextAttempt = monotonicClock() + delay; return .retry(reason: reason, retryAfterMs: delay)
    }
    func beginShutdown() {
        fenced {
            guard !shuttingDown && !closed else { return }
            do { try persistPendingChunk() } catch { storageFailed = true; invalidate(purge: true) }
            shuttingDown = true; invalidate(purge: false, rotate: false); timer?.cancel(); timer = nil
        }
    }
    @_spi(AnecticoBridge) public func shutdown() async -> NativeReplayUploadOutcome {
        beginShutdown()
        let outcome = await flush(final: true)
        fenced {
            closed = true; consent = false; owner = nil; invalidate(purge: true)
        }
        return outcome
    }
}

private func nativeReplayAllocationScope<T>(_ body: () -> T) -> T {
    #if canImport(ObjectiveC)
    return autoreleasepool(invoking: body)
    #else
    return body()
    #endif
}
