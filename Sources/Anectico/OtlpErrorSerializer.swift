import Foundation

enum OtlpErrorSerializer {
    static let spanName = "error.capture"
    static let messageSpanName = "message.capture"
    static let statusCodeUnset = 0
    static let statusCodeError = 2
    private static let spanKindInternal = 1

    static func serialize(_ report: ErrorReport) -> [String: Any] {
        ["resourceSpans": [resourceSpan(report)]]
    }

    static func serializeString(_ report: ErrorReport) -> String {
        Json.string(serialize(report)) ?? "{\"resourceSpans\":[]}"
    }

    private static func resourceSpan(_ report: ErrorReport) -> [String: Any] {
        [
            "resource": ["attributes": resourceAttributes(report.resource)],
            "scopeSpans": [
                [
                    "scope": ["name": report.resource.sdkName, "version": report.resource.sdkVersion],
                    "spans": [span(report)],
                ]
            ],
        ]
    }

    private static func resourceAttributes(_ resource: ResourceAttributes) -> [[String: Any]] {
        var attributes: [[String: Any]] = [stringAttr("service.name", resource.serviceName)]
        appendIfPresent(&attributes, "service.version", resource.serviceVersion)
        appendIfPresent(&attributes, "deployment.environment", resource.environment)
        if !resource.release.isEmpty { attributes.append(stringAttr("release", resource.release)) }
        if !resource.dist.isEmpty { attributes.append(stringAttr("dist", resource.dist)) }
        attributes.append(stringAttr("telemetry.sdk.name", resource.sdkName))
        attributes.append(stringAttr("telemetry.sdk.version", resource.sdkVersion))
        attributes.append(stringAttr("telemetry.sdk.language", resource.sdkLanguage))
        appendIfPresent(&attributes, "telemetry.distro.name", resource.runtime.distroName)
        appendIfPresent(&attributes, "telemetry.distro.version", resource.runtime.distroVersion)
        attributes.append(stringAttr("os.type", resource.osType))
        appendIfPresent(&attributes, "device.model.identifier", resource.runtime.deviceModelIdentifier)
        appendIfPresent(&attributes, "device.model.name", resource.runtime.deviceModelName)
        appendIfPresent(&attributes, "os.name", resource.runtime.osName)
        appendIfPresent(&attributes, "os.version", resource.runtime.osVersion)
        appendIfPresent(&attributes, "app.version", resource.runtime.appVersion)
        appendIfPresent(&attributes, "app.build_id", resource.runtime.appBuild)
        return attributes
    }

    private static func span(_ report: ErrorReport) -> [String: Any] {
        var status: [String: Any] = ["code": report.statusCode]
        if report.statusCode == statusCodeError {
            status["message"] = report.errorType
        }
        let event = report.messageEventLevel == nil ? exceptionEvent(report) : messageEvent(report)
        return [
            "traceId": report.traceId,
            "spanId": report.spanId,
            "name": report.spanName,
            "kind": spanKindInternal,
            "startTimeUnixNano": String(report.startNanos),
            "endTimeUnixNano": String(report.endNanos),
            "status": status,
            "attributes": spanAttributes(report),
            "events": [event],
        ]
    }

    private static func spanAttributes(_ report: ErrorReport) -> [[String: Any]] {
        var attributes: [[String: Any]] = []
        appendIfPresent(&attributes, "anectico.distinct_id", report.distinctId)
        appendIfPresent(&attributes, "session.id", report.sessionId)
        let idKey = report.spanName == messageSpanName ? "message.id" : "error.id"
        attributes.append(stringAttr(idKey, report.errorId))
        appendIfPresent(&attributes, "error.fingerprint", report.fingerprint)
        appendIfPresent(&attributes, "release", report.release)
        appendIfPresent(&attributes, "dist", report.dist)
        appendIfPresent(&attributes, "enduser.id", report.userId)
        appendIfPresent(&attributes, "enduser.email", report.userEmail)
        appendIfPresent(&attributes, "enduser.username", report.username)
        appendIfPresent(&attributes, "enduser.ip_address", report.userIpAddress)
        appendIfPresent(&attributes, "enduser.segment", report.userSegment)
        for (key, value) in report.tags { attributes.append(stringAttr("anectico.tag.\(key)", value)) }
        for (key, value) in report.extra { attributes.append(stringAttr("extra.\(key)", value)) }
        appendIfPresent(&attributes, "exception.stacktrace_frames", report.framesJson)
        appendIfPresent(&attributes, "anectico.breadcrumbs", report.breadcrumbsJson)
        return attributes
    }

    private static func exceptionEvent(_ report: ErrorReport) -> [String: Any] {
        [
            "name": "exception",
            "timeUnixNano": String(report.exceptionNanos),
            "attributes": [
                stringAttr("exception.type", report.errorType),
                stringAttr("exception.message", report.message),
                stringAttr("exception.stacktrace", report.stackTrace),
            ],
        ]
    }

    private static func messageEvent(_ report: ErrorReport) -> [String: Any] {
        [
            "name": "message",
            "timeUnixNano": String(report.exceptionNanos),
            "attributes": [
                stringAttr("message.level", report.messageEventLevel ?? ""),
                stringAttr("message.content", report.message),
            ],
        ]
    }

    private static func appendIfPresent(_ attributes: inout [[String: Any]], _ key: String, _ value: String?) {
        if let value, !value.isEmpty {
            attributes.append(stringAttr(key, value))
        }
    }

    private static func stringAttr(_ key: String, _ value: String) -> [String: Any] {
        ["key": key, "value": ["stringValue": value]]
    }
}
