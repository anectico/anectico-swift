import Foundation

private let nanosPerMilli: Int64 = 1_000_000

final class ErrorReporter {
    private let config: ResolvedConfig
    private let identity: IdentityManager
    private let session: SessionManager
    private let breadcrumbs: BreadcrumbBuffer
    private let transport: Transport
    private let execute: AsyncExecutor
    private let pending: PendingErrorStore
    private let now: () -> Int64
    private let errorIdGen: () -> String
    private let traceIdGen: () -> String
    private let spanIdGen: () -> String
    private let rng: () -> Double
    private let outcomes: OtlpDeliveryOutcomes

    private let userLock = NSLock()
    private var globalUser: AnecticoUser?

    init(
        config: ResolvedConfig,
        identity: IdentityManager,
        session: SessionManager,
        breadcrumbs: BreadcrumbBuffer,
        transport: Transport,
        execute: @escaping AsyncExecutor,
        pending: PendingErrorStore,
        now: @escaping () -> Int64 = nowMillis,
        errorIdGen: @escaping () -> String = Ids.errorId,
        traceIdGen: @escaping () -> String = Ids.traceId,
        spanIdGen: @escaping () -> String = Ids.spanId,
        rng: @escaping () -> Double = { Double.random(in: 0..<1) },
        outcomes: OtlpDeliveryOutcomes = OtlpDeliveryOutcomes()
    ) {
        self.config = config
        self.identity = identity
        self.session = session
        self.breadcrumbs = breadcrumbs
        self.transport = transport
        self.execute = execute
        self.pending = pending
        self.now = now
        self.errorIdGen = errorIdGen
        self.traceIdGen = traceIdGen
        self.spanIdGen = spanIdGen
        self.rng = rng
        self.outcomes = outcomes
    }

    func setUser(_ user: AnecticoUser) {
        userLock.lock()
        defer { userLock.unlock() }
        globalUser = user
    }

    func clearUser() {
        userLock.lock()
        defer { userLock.unlock() }
        globalUser = nil
    }

    func currentUser() -> AnecticoUser? {
        userLock.lock()
        defer { userLock.unlock() }
        return globalUser
    }

    func captureError(_ error: Error, options: ErrorCaptureOptions? = nil) -> ErrorCaptureResult {
        let errorId = errorIdGen()
        if isSampledOut() { return sampled(errorId) }
        let frames = MachO.framesFromReturnAddresses(
            Thread.callStackReturnAddresses, maxFrames: config.maxStackTraceFrames)
        let report = buildReport(
            errorId: errorId,
            errorType: errorTypeName(error),
            message: errorMessage(error),
            frames: frames,
            options: options,
            extraTags: [],
            semantics: .caughtSwift
        )
        breadcrumbs.clear()
        return sendAsync(report)
    }

    func captureException(_ exception: NSException, options: ErrorCaptureOptions? = nil) -> ErrorCaptureResult {
        let errorId = errorIdGen()
        if isSampledOut() { return sampled(errorId) }
        let frames = MachO.framesFromReturnAddresses(
            exception.callStackReturnAddresses,
            maxFrames: config.maxStackTraceFrames
        )
        let report = buildReport(
            errorId: errorId,
            errorType: exception.name.rawValue,
            message: exception.reason ?? "",
            frames: frames,
            options: options,
            extraTags: [],
            semantics: .caughtNSException
        )
        breadcrumbs.clear()
        return sendAsync(report)
    }

    func captureRawError(
        type: String,
        message: String,
        framesJson: String,
        fatal: Bool,
        mechanism: String?,
        tags: [String: String]? = nil,
        options: ErrorCaptureOptions? = nil
    ) -> ErrorCaptureResult {
        let errorId = errorIdGen()
        if !fatal && isSampledOut() { return sampled(errorId) }
        let report = buildReport(
            errorId: errorId,
            errorType: type,
            message: message,
            rawFrames: parseRawFrames(framesJson),
            options: options,
            extraTags: sortedPairs(tags ?? [:]),
            semantics: .bridge(fatal: fatal, mechanism: mechanism)
        )
        breadcrumbs.clear()
        return sendAsync(report)
    }

    func captureFatalReactNativeErrorSynchronously(
        type: String,
        message: String,
        framesJson: String,
        tags: [String: String]? = nil
    ) -> ErrorCaptureResult {
        ReactNativeFatalErrorMarker.reset()
        let errorId = errorIdGen()
        let report = buildReport(
            errorId: errorId,
            errorType: type,
            message: message,
            rawFrames: parseRawFrames(framesJson),
            options: nil,
            extraTags: sortedPairs(tags ?? [:]),
            semantics: .bridge(fatal: true, mechanism: "rn.globalHandler")
        )
        guard pending.save(serialize(report)) else {
            outcomes.reject("spool_write_failed")
            return ErrorCaptureResult(errorId: errorId, outcome: .rejected, reason: .spoolWriteFailed)
        }
        breadcrumbs.clear()
        ReactNativeFatalErrorMarker.arm()
        return ErrorCaptureResult(errorId: errorId, outcome: .queued, reason: .durableSpool)
    }

    func captureMessage(
        _ message: String, level: String = "info", options: ErrorCaptureOptions? = nil
    ) -> ErrorCaptureResult {
        let errorId = errorIdGen()
        if message.isEmpty {
            outcomes.reject("empty_message")
            return ErrorCaptureResult(errorId: errorId, outcome: .rejected, reason: .emptyMessage)
        }
        if isSampledOut() { return sampled(errorId) }
        let resolvedLevel = options?.level?.rawValue ?? level
        let report = buildReport(
            errorId: errorId,
            errorType: "Message",
            message: message,
            frames: [],
            options: options,
            extraTags: [],
            shape: SpanShape.forMessageLevel(resolvedLevel),
            semantics: .message(level: resolvedLevel)
        )
        breadcrumbs.clear()
        return sendAsync(report)
    }

    func serialize(_ report: ErrorReport) -> String {
        OtlpErrorSerializer.serializeString(report)
    }

    func buildReport(
        errorId: String,
        errorType: String,
        message: String,
        frames: [ErrorFrame],
        options: ErrorCaptureOptions?,
        extraTags: [(String, String)],
        shape: SpanShape = .error,
        semantics: ErrorSemantics? = nil
    ) -> ErrorReport {
        buildReport(
            errorId: errorId,
            errorType: errorType,
            message: message,
            rawFrames: toRawFrames(frames),
            options: options,
            extraTags: extraTags,
            shape: shape,
            semantics: semantics
        )
    }

    func buildReport(
        errorId: String,
        errorType: String,
        message: String,
        rawFrames: RawFrames?,
        options: ErrorCaptureOptions?,
        extraTags: [(String, String)],
        shape: SpanShape = .error,
        semantics: ErrorSemantics? = nil
    ) -> ErrorReport {
        let nanos = now() * nanosPerMilli
        let user = options?.user ?? currentUser()
        let tags = ErrorOccurrenceContext.merge(
            user: sortedPairs(options?.tags ?? [:]),
            internalTags: extraTags,
            resource: config.resource,
            release: config.release,
            dist: config.dist,
            semantics: semantics
        )
        let extra = sortedPairs((options?.extra ?? [:]).mapValues { String(describing: $0) })
        return ErrorReport(
            traceId: traceIdGen(),
            spanId: spanIdGen(),
            errorId: errorId,
            startNanos: nanos,
            endNanos: nanos,
            exceptionNanos: nanos,
            errorType: errorType,
            message: message,
            stackTrace: rawFrames?.stackTrace ?? "",
            framesJson: rawFrames?.framesJson,
            distinctId: identity.getDistinctId(),
            sessionId: session.peekSessionId(),
            release: config.release.isEmpty ? nil : config.release,
            dist: config.dist.isEmpty ? nil : config.dist,
            fingerprint: resolveFingerprint(options),
            userId: user?.id,
            userEmail: user?.email,
            username: user?.username,
            userIpAddress: user?.ipAddress,
            userSegment: user?.segment,
            tags: tags,
            extra: extra,
            breadcrumbsJson: breadcrumbs.isEmpty() ? nil : breadcrumbs.serialize(),
            resource: config.resource,
            spanName: shape.name,
            statusCode: shape.statusCode,
            messageEventLevel: shape.messageEventLevel
        )
    }

    struct SpanShape {
        let name: String
        let statusCode: Int
        let messageEventLevel: String?

        static let error = SpanShape(
            name: OtlpErrorSerializer.spanName,
            statusCode: OtlpErrorSerializer.statusCodeError,
            messageEventLevel: nil
        )

        static func forMessageLevel(_ level: String) -> SpanShape {
            if level == "error" || level == "fatal" {
                return SpanShape(
                    name: OtlpErrorSerializer.messageSpanName,
                    statusCode: OtlpErrorSerializer.statusCodeError,
                    messageEventLevel: nil
                )
            }
            return SpanShape(
                name: OtlpErrorSerializer.messageSpanName,
                statusCode: OtlpErrorSerializer.statusCodeUnset,
                messageEventLevel: level
            )
        }
    }

    private func resolveFingerprint(_ options: ErrorCaptureOptions?) -> String? {
        guard let parts = options?.fingerprint else { return nil }
        let joined = parts.joined(separator: ",")
        return joined.isEmpty ? nil : joined
    }

    private func isSampledOut() -> Bool {
        config.errorSampleRate < 1.0 && rng() >= config.errorSampleRate
    }

    private func errorTypeName(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain.hasPrefix("com.anectico") || nsError.domain.isEmpty {
            return String(reflecting: type(of: error))
        }
        return nsError.domain
    }

    private func errorMessage(_ error: Error) -> String {
        let nsError = error as NSError
        return nsError.localizedDescription
    }

    private func sortedPairs(_ map: [String: String]) -> [(String, String)] {
        map.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private func sampled(_ id: String) -> ErrorCaptureResult {
        outcomes.recordSampled()
        return ErrorCaptureResult(errorId: id, outcome: .sampled, reason: .clientSampling)
    }

    private func sendAsync(_ report: ErrorReport) -> ErrorCaptureResult {
        let json = serialize(report)
        guard !json.isEmpty, json.utf8.count <= PendingErrorStore.maxPayloadBytes else {
            outcomes.reject("invalid_error_payload")
            return ErrorCaptureResult(errorId: report.errorId, outcome: .rejected, reason: .invalidErrorPayload)
        }
        outcomes.enqueue()
        execute { [self] in
            defer { self.outcomes.completed() }
            if case .retryable = self.transport.sendOtlp(json) {
                if !self.pending.save(json) { self.outcomes.record(.unknown(reason: "spool_write_failed"), count: 1) }
            }
        }
        return ErrorCaptureResult(errorId: report.errorId, outcome: .queued)
    }
}
