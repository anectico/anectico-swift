import Foundation

public enum Anectico {
    private nonisolated(unsafe) static var state: State?
    private nonisolated(unsafe) static var retiringState: State?
    private nonisolated(unsafe) static var retirementObservers: [@Sendable (FlushResult) -> Void] = []
    private nonisolated(unsafe) static var finalShutdownResult: FlushResult?
    private static let stateLock = NSLock()

    private nonisolated(unsafe) static var eventOutcomeHandler: (@Sendable (EventOutcome) -> Void)?
    private nonisolated(unsafe) static var deliveryErrorHandler: (@Sendable (DeliveryError) -> Void)?

    public static func configure(_ options: AnecticoOptions) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard retiringState == nil else {
            throw AnecticoError(code: .shutdownPending, message: "wait for shutdown completion before configuring")
        }
        guard state == nil else {
            AnecticoLog.w("Anectico.configure() called more than once; ignoring the later call")
            return
        }
        try options.validate()
        AnecticoLog.level = options.logLevel
        if !ApiKey.isValid(options.apiKey) {
            AnecticoLog.w("apiKey does not match the expected an_<opaque-secret> format; sending anyway")
        }
        if options.captureApiKey == nil {
            AnecticoLog.w("captureApiKey is missing; product analytics collection is unavailable")
        }
        let bundleId =
            Bundle.main.bundleIdentifier
            ?? Bundle.main.executableURL?.lastPathComponent
            ?? "unknown-service"
        let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let bundleBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        let config = ResolvedConfig.resolve(
            options,
            bundleId: bundleId,
            bundleVersion: bundleVersion,
            bundleBuild: bundleBuild,
            runtimeContext: MobileRuntimeContext.current()
        )
        let configured = wire(config: config, store: UserDefaultsStore(), baseDir: defaultCrashDir())
        state = configured
        if config.enableCrashReporting && Thread.isMainThread {
            _ = SignalCrashHandler.prepareCurrentThread()
        }
        startDeferredWork(configured)
        AnecticoLog.d("configured (service=\(config.serviceName), env=\(config.environment))")
    }

    static func wire(config: ResolvedConfig, store: KeyValueStore, baseDir: URL) -> State {
        let queue = DispatchQueue(label: "com.anectico.sdk")
        let execute: AsyncExecutor = { work in queue.async(execute: work) }
        let identity = IdentityManager(store: store)
        let session = SessionManager(store: store)
        let breadcrumbs = BreadcrumbBuffer(capacity: config.breadcrumbCapacity)
        let transport = ObservedOtlpTransport(
            GatedTransport(
                HttpTransport(endpoint: config.endpoint, apiKey: config.apiKey, captureApiKey: config.captureApiKey)))
        let analyticsStore = AnalyticsEventStore(
            fileURL: baseDir.appendingPathComponent("analytics/events.json"),
            recipient: config.captureApiKey.map { key in
                ApplicationSHA256.hex(Data((config.endpoint + "\u{0}" + key + "\u{0}" + (config.projectID ?? "")).utf8))
            }
        )
        let analytics = AnalyticsClient(
            transport: transport,
            identity: identity,
            session: session,
            execute: execute,
            flushAt: config.flushAt,
            maxQueueSize: config.maxQueueSize,
            eventStore: analyticsStore,
            release: config.lifecycleContext.release,
            appVersion: config.lifecycleContext.appVersion,
            environment: config.environment,
            credentialAvailable: config.captureApiKey != nil,
            onEventOutcome: eventOutcomeHandler
        )
        analytics.setDeliveryErrorHandler(deliveryErrorHandler)
        let capabilities = ApplicationCapabilities(config: config, analytics: analytics)
        let replay: NativeReplayController?
        if let options = config.nativeReplay, let captureKey = config.captureApiKey {
            replay = try? NativeReplayController(
                options: options, captureEndpoint: config.endpoint, captureApiKey: captureKey,
                spoolDirectory: baseDir.appendingPathComponent("native-replay", isDirectory: true),
                transport: options.transport ?? HTTPNativeReplayTransport(), wallClock: nowMillis,
                monotonicClock: { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) },
                telemetrySession: { session.peekSessionId() }, startWorker: true)
            replay?.onDeliveryError { [analytics] error in analytics.signalDeliveryError(error) }
        } else {
            replay = nil
        }
        let paths = CrashPaths.bound(directory: baseDir, endpoint: config.endpoint, apiKey: config.apiKey)
        let pending = PendingErrorStore(dir: paths.pendingDir, outcomes: transport.traces)
        let reporter = ErrorReporter(
            config: config,
            identity: identity,
            session: session,
            breadcrumbs: breadcrumbs,
            transport: transport,
            execute: execute,
            pending: pending,
            outcomes: transport.traces
        )
        let agentRuns = AgentRunClient(
            transport: transport,
            identity: identity,
            session: session,
            resource: config.resource,
            execute: execute,
            outcomes: transport.traces,
            pending: pending
        )
        let contextWriter = CrashContextWriter(
            fileURL: paths.crashContext,
            queue: queue,
            initiallyEnabled: false,
            snapshotProvider: {
                snapshotContext(
                    config: config, store: store, identity: identity, breadcrumbs: breadcrumbs, reporter: reporter)
            }
        )
        #if canImport(UIKit)
        let initiallyForeground = false
        #else
        let initiallyForeground = true
        #endif
        let periodicFlush = PeriodicFlushController(
            intervalMs: config.flushIntervalMs,
            initiallyForeground: initiallyForeground,
            queue: queue,
            flush: { [weak analytics] in analytics?.flush() }
        )
        let lifecycle = AnecticoLifecycle(
            analytics: analytics,
            context: config.lifecycleContext,
            onForeground: {
                periodicFlush.enteredForeground(); replay?.setForeground(true)
            },
            onBackground: {
                periodicFlush.enteredBackground(); replay?.setForeground(false)
            }
        )

        let state = State(
            config: config,
            queue: queue,
            identity: identity,
            session: session,
            breadcrumbs: breadcrumbs,
            analytics: analytics,
            transport: transport,
            reporter: reporter,
            agentRuns: agentRuns,
            contextWriter: contextWriter,
            lifecycle: lifecycle,
            pending: pending,
            paths: paths,
            periodicFlush: periodicFlush,
            capabilities: capabilities,
            replay: replay
        )

        lifecycle.register()
        periodicFlush.start()
        return state
    }

    private static func startDeferredWork(_ candidate: State) {
        if candidate.config.enableCrashReporting {
            DispatchQueue.main.async {
                stateLock.lock()
                defer { stateLock.unlock() }
                guard state === candidate else { return }
                _ = SignalCrashHandler.prepareCurrentThread()
            }
        }
        candidate.queue.async {
            guard isCurrent(candidate) else { return }
            let paths = candidate.paths
            let pending = candidate.pending
            let config = candidate.config
            guard
                recoverSignalCrashBeforeStartup(
                    paths: paths, pending: pending, config: config, transport: candidate.transport,
                    isCurrent: { isCurrent(candidate) }
                )
            else { return }
            guard isCurrent(candidate) else { return }
            stateLock.lock()
            guard state === candidate else { stateLock.unlock(); return }
            candidate.contextWriter.enable()
            stateLock.unlock()
            writeBinaryImages(to: paths.binaryImages)
            candidate.contextWriter.writeNow()
            guard isCurrent(candidate) else { return }
            stateLock.lock()
            guard state === candidate else {
                stateLock.unlock()
                return
            }
            if config.enableCrashReporting {
                NSExceptionCrashHandler.install(
                    reporter: candidate.reporter, pending: pending, maxFrames: config.maxStackTraceFrames)
                _ = SignalCrashHandler.install(recordPath: paths.pendingSignal.path)
            }
            stateLock.unlock()
            guard isCurrent(candidate) else { return }
            pending.drain(candidate.transport)
        }
    }

    @_spi(Experimental) @discardableResult
    public static func prepareCurrentThreadForCrashReporting() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard state?.config.enableCrashReporting == true else { return false }
        return SignalCrashHandler.prepareCurrentThread()
    }

    @_spi(Experimental) @discardableResult
    public static func restoreCurrentThreadCrashStack() -> Bool {
        SignalCrashHandler.restoreCurrentThread()
    }

    public static var flags: FlagsClient? { currentState()?.flags }

    public static var surveys: SurveysClient? { currentState()?.surveys }

    @_spi(Experimental) public static var replay: NativeReplayController? { currentState()?.replay }

    @discardableResult
    public static func identify(
        _ distinctId: String, properties: [String: Any]? = nil, options: CaptureOptions = CaptureOptions()
    ) -> String {
        let messageId = options.messageId ?? Ids.uuid()
        return withStateReturning("identify", messageId) {
            $0.replay?.identityControlRequested(distinctId)
            let result = $0.analytics.identify(distinctId, properties, messageId: messageId)
            $0.contextWriter.scheduleSnapshot()
            return result
        }
    }

    @discardableResult
    public static func group(
        type: String, key: String, properties: [String: Any]? = nil, options: CaptureOptions = CaptureOptions()
    ) -> String {
        let messageId = options.messageId ?? Ids.uuid()
        return withStateReturning("group", messageId) {
            let result = $0.analytics.group(type, key, properties, messageId: messageId)
            $0.contextWriter.scheduleSnapshot()
            return result
        }
    }

    @discardableResult
    public static func capture(
        _ event: String, properties: [String: Any]? = nil, options: CaptureOptions = CaptureOptions()
    ) -> String {
        let messageId = options.messageId ?? Ids.uuid()
        return withStateReturning("capture", messageId) {
            let result = $0.analytics.capture(event, properties, messageId: messageId)
            $0.contextWriter.scheduleSnapshot()
            return result
        }
    }

    @discardableResult
    public static func screen(
        _ name: String, properties: [String: Any]? = nil, options: CaptureOptions = CaptureOptions()
    ) -> String {
        var props = properties ?? [:]
        props["$screen_name"] = name
        return capture("$screen", properties: props, options: options)
    }

    public static func reset() {
        withState("reset") {
            $0.replay?.reset()
            resetLogoutState(
                analytics: $0.analytics,
                reporter: $0.reporter,
                breadcrumbs: $0.breadcrumbs,
                contextWriter: $0.contextWriter
            )
        }
    }

    public static func startAgentRun(
        _ agent: String,
        options: AgentRunOptions = AgentRunOptions()
    ) -> AgentRun {
        withStateReturning("startAgentRun", AgentRun { _, _ in true }) {
            $0.agentRuns.start(agent, options: options)
        }
    }

    @_spi(AnecticoBridge) @discardableResult
    public static func recordAgentRun(
        agent: String,
        options: AgentRunOptions,
        status: String,
        terminalReason: String,
        startTimeUnixNano: String
    ) -> Bool {
        withStateReturning("recordAgentRun", false) {
            $0.agentRuns.record(
                agent: agent,
                options: options,
                status: status,
                terminalReason: terminalReason,
                startTimeUnixNano: startTimeUnixNano
            )
        }
    }

    @discardableResult
    public static func captureError(_ error: Error, options: ErrorCaptureOptions? = nil) -> ErrorCaptureResult {
        withStateReturning("captureError", ErrorCaptureResult.unavailable()) {
            $0.reporter.captureError(error, options: options)
        }
    }

    @discardableResult
    public static func captureError(
        _ exception: NSException, options: ErrorCaptureOptions? = nil
    ) -> ErrorCaptureResult {
        withStateReturning("captureError", ErrorCaptureResult.unavailable()) {
            $0.reporter.captureException(exception, options: options)
        }
    }

    @_spi(AnecticoBridge) @discardableResult
    public static func captureRawError(
        type: String,
        message: String,
        framesJson: String,
        fatal: Bool,
        mechanism: String? = nil,
        tags: [String: String]? = nil,
        options: ErrorCaptureOptions? = nil
    ) -> ErrorCaptureResult {
        withStateReturning("captureRawError", ErrorCaptureResult.unavailable()) {
            $0.reporter.captureRawError(
                type: type, message: message, framesJson: framesJson, fatal: fatal,
                mechanism: mechanism, tags: tags, options: options)
        }
    }

    @_spi(AnecticoBridge) @discardableResult
    public static func captureFatalReactNativeErrorSynchronously(
        type: String,
        message: String,
        framesJson: String,
        tags: [String: String]? = nil
    ) -> ErrorCaptureResult {
        withStateReturning("captureFatalReactNativeErrorSynchronously", ErrorCaptureResult.unavailable()) {
            $0.reporter.captureFatalReactNativeErrorSynchronously(
                type: type, message: message, framesJson: framesJson, tags: tags)
        }
    }

    @discardableResult
    public static func captureMessage(
        _ message: String, level: CaptureLevel = .info, options: ErrorCaptureOptions? = nil
    ) -> ErrorCaptureResult {
        withStateReturning("captureMessage", ErrorCaptureResult.unavailable()) {
            $0.reporter.captureMessage(message, level: level.rawValue, options: options)
        }
    }

    public static func addBreadcrumb(
        category: String,
        message: String,
        level: CaptureLevel = .info,
        data: [String: Any]? = nil
    ) {
        withState("addBreadcrumb") {
            $0.breadcrumbs.add(category, message, level: level.rawValue, data: data)
            $0.contextWriter.scheduleSnapshot()
        }
    }

    public static func setUser(_ user: AnecticoUser) {
        withState("setUser") {
            $0.reporter.setUser(user)
            $0.contextWriter.scheduleSnapshot()
        }
    }

    public static func clearUser() {
        withState("clearUser") {
            $0.reporter.clearUser()
            $0.contextWriter.scheduleSnapshot()
        }
    }

    public static func onEventOutcome(_ handler: (@Sendable (EventOutcome) -> Void)?) {
        stateLock.lock()
        eventOutcomeHandler = handler
        let analytics = state?.analytics
        stateLock.unlock()
        analytics?.setEventOutcomeHandler(handler)
    }

    public static func onDeliveryError(_ handler: (@Sendable (DeliveryError) -> Void)?) {
        stateLock.lock()
        deliveryErrorHandler = handler
        let analytics = state?.analytics
        stateLock.unlock()
        analytics?.setDeliveryErrorHandler(handler)
    }

    public static func stats() -> AnalyticsStats? {
        currentState()?.analytics.stats()
    }

    @discardableResult
    public static func optOut() -> Bool {
        stateLock.lock()
        guard let current = state else { stateLock.unlock(); return false }
        let result = current.analytics.beginDisable()
        stateLock.unlock()
        current.analytics.reportDisabled(result.dropped, events: result.events)
        return result.persisted
    }

    @discardableResult
    public static func optIn() -> Bool {
        stateLock.lock()
        let current = state
        stateLock.unlock()
        if let current { return current.analytics.enable() }
        let store = AnalyticsEventStore(fileURL: defaultCrashDir().appendingPathComponent("analytics/events.json"))
        return !store.isDisabled || store.prepareForRenewedConsent()
    }

    public static func flush() async -> FlushResult {
        await withCheckedContinuation { continuation in flush { continuation.resume(returning: $0) } }
    }

    @discardableResult
    public static func shutdown() async -> FlushResult {
        await withCheckedContinuation { continuation in shutdown { continuation.resume(returning: $0) } }
    }

    @_spi(AnecticoBridge) public static func flush(completion: (@Sendable (FlushResult) -> Void)?) {
        guard let state = currentState() else {
            AnecticoLog.w("Anectico.flush() called before configure(); no-op")
            completion?(.unavailable())
            return
        }
        flushAllAsync(state, completion: completion)
    }

    @_spi(AnecticoBridge) public static func shutdown(completion: (@Sendable (FlushResult) -> Void)?) {
        stateLock.lock()
        if let retiring = retiringState {
            if let completion { retirementObservers.append(completion) }
            stateLock.unlock()
            retiring.replay?.beginShutdown()
            return
        }
        let previous = state
        previous?.analytics.closeAdmission()
        previous?.capabilities.shutdown()
        previous?.contextWriter.freeze()
        state = nil
        if let previous {
            retiringState = previous
            if let completion { retirementObservers.append(completion) }
        }
        if previous != nil {
            NSExceptionCrashHandler.uninstall()
            SignalCrashHandler.uninstall()
        }
        stateLock.unlock()
        previous?.replay?.beginShutdown()
        if previous != nil {
            DispatchQueue.main.async {
                stateLock.lock()
                defer { stateLock.unlock() }
                guard state == nil else { return }
                _ = SignalCrashHandler.restoreCurrentThread()
            }
        }
        ReactNativeFatalErrorMarker.reset()
        guard let previous else {
            stateLock.lock()
            let cached = finalShutdownResult ?? .unavailable()
            stateLock.unlock()
            completion?(cached)
            return
        }
        previous.periodicFlush.shutdown()
        previous.lifecycle.unregister()
        Task {
            _ = await previous.replay?.shutdown()
            flushAllAsync(previous) { accepted in
                previous.analytics.finish()
                previous.queue.async {
                    stateLock.lock()
                    var observers: [@Sendable (FlushResult) -> Void] = []
                    if retiringState === previous {
                        finalShutdownResult = accepted
                        retiringState = nil
                        observers = retirementObservers
                        retirementObservers.removeAll()
                    }
                    stateLock.unlock()
                    for observer in observers { observer(accepted) }
                }
            }
        }
    }

    public static var distinctId: String? {
        currentState()?.identity.getDistinctId()
    }

    public static var sessionId: String? {
        currentState()?.session.peekSessionId()
    }

    public static func propagationHeaders() -> [String: String] {
        var headers = ["traceparent": AnecticoPropagation.newTraceparent()]
        if let distinctId, !distinctId.trimmingCharacters(in: .whitespaces).isEmpty {
            headers["baggage"] = AnecticoPropagation.baggageWithDistinctId(distinctId)
        }
        return headers
    }

    private static func flushAllAsync(_ current: State, completion: ((FlushResult) -> Void)? = nil) {
        current.queue.async {
            let accepted = current.analytics.flush()
            current.pending.drain(current.transport)
            let stats = current.analytics.stats()
            let product = SignalFlushResult(
                accepted: stats.delivered - current.lastDelivered,
                rejected: stats.dropped - current.lastDropped, pending: stats.queued,
                unavailableReason: !accepted && stats.queued == 0 && stats.dropped == current.lastDropped
                    ? "collection_unavailable" : nil)
            current.lastDelivered = stats.delivered
            current.lastDropped = stats.dropped
            let result = FlushResult(
                productEvents: product,
                traces: current.transport.traces.checkpoint(pending: current.pending.size()))
            completion?(result)
        }
    }

    private static func currentState() -> State? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state
    }

    private static func isCurrent(_ candidate: State) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state === candidate
    }

    private static func withState(_ name: String, _ block: (State) -> Void) {
        guard let state = currentState() else {
            AnecticoLog.w("Anectico.\(name)() called before configure(); no-op")
            return
        }
        block(state)
    }

    private static func withStateReturning<T>(_ name: String, _ fallback: T, _ block: (State) -> T) -> T {
        guard let state = currentState() else {
            AnecticoLog.w("Anectico.\(name)() called before configure(); no-op")
            return fallback
        }
        return block(state)
    }

    private static func defaultCrashDir() -> URL {
        let base = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let root = base ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("anectico", isDirectory: true)
    }

    static func resetForTest() {
        stateLock.lock()
        let previous = state
        previous?.contextWriter.freeze()
        state = nil
        if previous != nil {
            NSExceptionCrashHandler.uninstall()
            SignalCrashHandler.uninstall()
        }
        deliveryErrorHandler = nil
        eventOutcomeHandler = nil
        finalShutdownResult = nil
        stateLock.unlock()
        previous?.periodicFlush.shutdown()
        previous?.lifecycle.unregister()
        previous?.capabilities.shutdown()
        previous?.replay?.beginShutdown()
        if let replay = previous?.replay { Task { _ = await replay.shutdown() } }
        ReactNativeFatalErrorMarker.reset()
    }

    final class State {
        let config: ResolvedConfig
        let queue: DispatchQueue
        let identity: IdentityManager
        let session: SessionManager
        let breadcrumbs: BreadcrumbBuffer
        let analytics: AnalyticsClient
        let transport: ObservedOtlpTransport
        let reporter: ErrorReporter
        let agentRuns: AgentRunClient
        let contextWriter: CrashContextWriter
        let lifecycle: AnecticoLifecycle
        let pending: PendingErrorStore
        let paths: CrashPaths
        let periodicFlush: PeriodicFlushController
        let capabilities: ApplicationCapabilities
        let replay: NativeReplayController?
        var flags: FlagsClient? { capabilities.flags }
        var surveys: SurveysClient? { capabilities.surveys }
        var lastDelivered = 0
        var lastDropped = 0

        init(
            config: ResolvedConfig,
            queue: DispatchQueue,
            identity: IdentityManager,
            session: SessionManager,
            breadcrumbs: BreadcrumbBuffer,
            analytics: AnalyticsClient,
            transport: ObservedOtlpTransport,
            reporter: ErrorReporter,
            agentRuns: AgentRunClient,
            contextWriter: CrashContextWriter,
            lifecycle: AnecticoLifecycle,
            pending: PendingErrorStore,
            paths: CrashPaths,
            periodicFlush: PeriodicFlushController,
            capabilities: ApplicationCapabilities,
            replay: NativeReplayController? = nil
        ) {
            self.config = config
            self.queue = queue
            self.identity = identity
            self.session = session
            self.breadcrumbs = breadcrumbs
            self.analytics = analytics
            self.transport = transport
            self.reporter = reporter
            self.agentRuns = agentRuns
            self.contextWriter = contextWriter
            self.lifecycle = lifecycle
            self.pending = pending
            self.paths = paths
            self.periodicFlush = periodicFlush
            self.capabilities = capabilities
            self.replay = replay
        }
    }
}

func resetLogoutState(
    analytics: AnalyticsClient,
    reporter: ErrorReporter,
    breadcrumbs: BreadcrumbBuffer,
    contextWriter: CrashContextWriter
) {
    guard analytics.reset() else { return }
    reporter.clearUser()
    breadcrumbs.clear()
    contextWriter.writeNow()
}

func snapshotContext(
    config: ResolvedConfig,
    store: KeyValueStore,
    identity: IdentityManager,
    breadcrumbs: BreadcrumbBuffer,
    reporter: ErrorReporter
) -> CrashContext {
    CrashContext(
        distinctId: identity.getDistinctId(),
        anonId: identity.getAnonId(),
        sessionId: store.getString(SessionManager.idKey) ?? "",
        sessionStartMs: store.getString(SessionManager.startKey).flatMap(Int64.init),
        sessionLastMs: store.getString(SessionManager.lastKey).flatMap(Int64.init),
        groups: identity.getGroups(),
        user: reporter.currentUser(),
        breadcrumbsJson: breadcrumbs.serialize(),
        release: config.release,
        dist: config.dist,
        environment: config.environment,
        serviceName: config.serviceName,
        serviceVersion: config.serviceVersion,
        deviceModelIdentifier: config.runtimeContext.deviceModelIdentifier,
        deviceModelName: config.runtimeContext.deviceModelName,
        osName: config.runtimeContext.osName,
        osVersion: config.runtimeContext.osVersion,
        appVersion: config.runtimeContext.appVersion,
        appBuild: config.runtimeContext.appBuild,
        distroName: config.runtimeContext.distroName,
        distroVersion: config.runtimeContext.distroVersion
    )
}

func writeBinaryImages(to url: URL, fileManager: FileManager = .default) {
    let json = MachO.binaryImagesSidecarJson(MachO.currentImages())
    let tmp = url.appendingPathExtension("tmp")
    do {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try json.write(to: tmp, atomically: false, encoding: .utf8)
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: tmp)
        } else {
            try fileManager.moveItem(at: tmp, to: url)
        }
    } catch {
        AnecticoLog.d("binary-images write failed: \(error.localizedDescription)")
    }
}

func recoverSignalCrashBeforeStartup(
    paths: CrashPaths, pending: PendingErrorStore, config: ResolvedConfig, transport: Transport,
    fileManager: FileManager = .default, isCurrent: () -> Bool
) -> Bool {
    let recovered = recoverSignalCrash(paths: paths, pending: pending, config: config, fileManager: fileManager)
    guard isCurrent() else { return false }
    if !recovered { pending.drain(transport) }
    return recovered
}

@discardableResult
func recoverSignalCrash(
    paths: CrashPaths, pending: PendingErrorStore, config: ResolvedConfig, fileManager: FileManager = .default
) -> Bool {
    let data: Data
    do { data = try Data(contentsOf: paths.pendingSignal) } catch {
        let failure = error as NSError
        if failure.domain == NSCocoaErrorDomain
            && (failure.code == NSFileNoSuchFileError || failure.code == NSFileReadNoSuchFileError)
        {
            return true
        }
        AnecticoLog.w("could not read the pending signal crash; preserving it without rearming")
        return false
    }
    guard !data.isEmpty else { return true }
    guard let record = SignalRecord.decode(data) else {
        let unknown = paths.pendingSignal.appendingPathExtension("unknown")
        do {
            if fileManager.fileExists(atPath: unknown.path) { try fileManager.removeItem(at: unknown) }
            try Data(data.prefix(24 + 128 * 8)).write(to: unknown, options: .atomic)
            try fileManager.removeItem(at: paths.pendingSignal)
        } catch {
            AnecticoLog.w("could not quarantine an unreadable signal crash; handlers remain unarmed")
            return false
        }
        AnecticoLog.w("quarantined a signal crash without a usable occurrence timestamp")
        return true
    }
    let images = readBinaryImages(paths.binaryImages)
    let context =
        readCrashContext(paths.crashContext)
        ?? CrashContext(
            distinctId: "",
            anonId: "",
            sessionId: "",
            sessionStartMs: nil,
            sessionLastMs: nil,
            groups: [],
            user: nil,
            breadcrumbsJson: "[]",
            release: config.release,
            dist: config.dist,
            environment: config.environment,
            serviceName: config.serviceName,
            serviceVersion: config.serviceVersion,
            deviceModelIdentifier: config.runtimeContext.deviceModelIdentifier,
            deviceModelName: config.runtimeContext.deviceModelName,
            osName: config.runtimeContext.osName,
            osVersion: config.runtimeContext.osVersion,
            appVersion: config.runtimeContext.appVersion,
            appBuild: config.runtimeContext.appBuild,
            distroName: config.runtimeContext.distroName,
            distroVersion: config.runtimeContext.distroVersion
        )
    let ids = record.recoveryIDs
    let report = CrashCombiner.buildSignalReport(
        record: record, context: context, images: images,
        errorIdGen: { ids.error }, traceIdGen: { ids.trace }, spanIdGen: { ids.span })
    guard pending.save(OtlpErrorSerializer.serializeString(report)) else {
        AnecticoLog.w("could not spool the recovered crash; preserving its original record and sidecars")
        return false
    }
    do { try fileManager.removeItem(at: paths.pendingSignal) } catch {
        AnecticoLog.w("could not retire the recovered signal record; handlers remain unarmed")
        return false
    }
    return true
}

func readBinaryImages(_ url: URL, fileManager: FileManager = .default) -> [BinaryImage] {
    guard let json = try? String(contentsOf: url, encoding: .utf8),
        let array = Json.parse(json) as? [[String: Any]]
    else {
        return []
    }
    return array.compactMap { object in
        guard let uuid = object["uuid"] as? String,
            let loadAddrHex = object["load_addr"] as? String,
            let loadAddr = parseHexAddr(loadAddrHex)
        else {
            return nil
        }
        let size = (object["size"] as? NSNumber)?.uint64Value ?? 0
        return BinaryImage(
            uuid: uuid,
            loadAddr: loadAddr,
            size: size,
            name: object["name"] as? String ?? "",
            path: object["path"] as? String ?? "",
            arch: object["arch"] as? String ?? "unknown"
        )
    }
}

func readCrashContext(_ url: URL, fileManager: FileManager = .default) -> CrashContext? {
    guard let json = try? String(contentsOf: url, encoding: .utf8),
        let object = Json.parse(json) as? [String: Any]
    else {
        return nil
    }
    return CrashContext.fromJsonObject(object)
}

func parseHexAddr(_ string: String) -> UInt64? {
    let trimmed =
        string.hasPrefix("0x") || string.hasPrefix("0X")
        ? String(string.dropFirst(2)) : string
    return UInt64(trimmed, radix: 16)
}
