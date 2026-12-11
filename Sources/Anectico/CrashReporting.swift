import Foundation

#if !ANECTICO_CRASH_IN_MODULE
import AnecticoCrash
#endif

enum SignalCrashHandler {
    @discardableResult
    static func install(recordPath: String) -> Bool {
        anectico_crash_install(recordPath)
    }

    static func prepareCurrentThread() -> Bool {
        anectico_crash_prepare_current_thread()
    }

    static func restoreCurrentThread() -> Bool {
        anectico_crash_restore_current_thread()
    }

    static func uninstall() {
        anectico_crash_uninstall()
    }

    static func noteExceptionHandled() {
        anectico_crash_note_exception_handled()
    }
}

enum ReactNativeFatalErrorMarker {
    static let windowSeconds: TimeInterval = 5
    private static let exceptionName = "RCTFatalException"
    private static let lock = NSLock()
    private nonisolated(unsafe) static var deadline: TimeInterval?

    static func arm(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        deadline = now + windowSeconds
        lock.unlock()
    }

    static func consumeIfMatching(
        _ exception: NSException,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        let name = exception.name.rawValue
        guard name == exceptionName || name.hasPrefix(exceptionName + ": ") else {
            return false
        }

        lock.lock()
        defer { lock.unlock() }
        guard let armedDeadline = deadline else { return false }
        deadline = nil
        return now <= armedDeadline
    }

    static func reset() {
        lock.lock()
        deadline = nil
        lock.unlock()
    }
}

enum CrashCombiner {
    static func buildSignalReport(
        record: SignalRecord,
        context: CrashContext,
        images: [BinaryImage],
        errorIdGen: () -> String = Ids.errorId,
        traceIdGen: () -> String = Ids.traceId,
        spanIdGen: () -> String = Ids.spanId
    ) -> ErrorReport {
        let nanos = record.occurredAtUnixNanos
        let frames = MachO.framesFromPCs(record.pcs, images: images)
        let resource = ResourceAttributes(
            serviceName: context.serviceName,
            serviceVersion: context.serviceVersion,
            environment: context.environment,
            release: context.release,
            dist: context.dist,
            runtime: context.runtimeContext
        )
        let breadcrumbsJson =
            (context.breadcrumbsJson.isEmpty || context.breadcrumbsJson == "[]")
            ? nil : context.breadcrumbsJson
        let extra: [(String, String)] =
            MachO.referencedBinaryImagesJson(images, frames: frames)
            .map { [("binary_images", $0)] } ?? []
        return ErrorReport(
            traceId: traceIdGen(),
            spanId: spanIdGen(),
            errorId: errorIdGen(),
            startNanos: nanos,
            endNanos: nanos,
            exceptionNanos: nanos,
            errorType: record.signalName,
            message: "App crashed with signal \(record.signalName)",
            stackTrace: formatStackTrace(frames),
            framesJson: frames.isEmpty ? nil : serializeFrames(frames),
            distinctId: context.distinctId.isEmpty ? nil : context.distinctId,
            sessionId: context.sessionId.isEmpty ? nil : context.sessionId,
            release: context.release.isEmpty ? nil : context.release,
            dist: context.dist.isEmpty ? nil : context.dist,
            fingerprint: "{{default}}",
            userId: context.user?.id,
            userEmail: context.user?.email,
            username: context.user?.username,
            userIpAddress: context.user?.ipAddress,
            userSegment: context.user?.segment,
            tags: ErrorOccurrenceContext.merge(
                user: [],
                internalTags: [],
                resource: resource,
                release: context.release,
                dist: context.dist,
                semantics: .fatalSignal
            ),
            extra: extra,
            breadcrumbsJson: breadcrumbsJson,
            resource: resource
        )
    }
}

private nonisolated(unsafe) var anecticoNSExceptionSink: ((NSException) -> Void)?
private nonisolated(unsafe) var anecticoPreviousNSExceptionHandler: (@convention(c) (NSException) -> Void)?

private func anecticoNSExceptionEntry(_ exception: NSException) {
    anecticoNSExceptionSink?(exception)
    anecticoPreviousNSExceptionHandler?(exception)
}

enum NSExceptionCrashHandler {
    static func install(reporter: ErrorReporter, pending: PendingErrorStore, maxFrames: Int) {
        anecticoNSExceptionSink = { exception in
            spool(exception, reporter: reporter, pending: pending, maxFrames: maxFrames)
        }
        anecticoPreviousNSExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(anecticoNSExceptionEntry)
    }

    static func spool(
        _ exception: NSException,
        reporter: ErrorReporter,
        pending: PendingErrorStore,
        maxFrames: Int,
        images suppliedImages: [BinaryImage]? = nil,
        frames suppliedFrames: [ErrorFrame]? = nil,
        markerNow: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        SignalCrashHandler.noteExceptionHandled()
        if ReactNativeFatalErrorMarker.consumeIfMatching(exception, now: markerNow) {
            return
        }
        let images = suppliedImages ?? MachO.currentImages()
        let frames =
            suppliedFrames
            ?? MachO.framesFromReturnAddresses(exception.callStackReturnAddresses, maxFrames: maxFrames)
        let binaryImages = MachO.referencedBinaryImagesJson(images, frames: frames)
        let report = reporter.buildReport(
            errorId: Ids.errorId(),
            errorType: exception.name.rawValue,
            message: exception.reason ?? "",
            frames: frames,
            options: binaryImages.map { ErrorCaptureOptions(extra: ["binary_images": $0]) },
            extraTags: [],
            semantics: .uncaughtNSException
        )
        pending.save(reporter.serialize(report))
    }

    static func uninstall() {
        NSSetUncaughtExceptionHandler(anecticoPreviousNSExceptionHandler)
        anecticoNSExceptionSink = nil
        anecticoPreviousNSExceptionHandler = nil
    }
}
