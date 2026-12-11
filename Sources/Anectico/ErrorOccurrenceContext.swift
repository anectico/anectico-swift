import Foundation

struct ErrorSemantics {
    let level: String
    let handled: Bool?
    let mechanism: String?

    static let caughtSwift = ErrorSemantics(
        level: "error", handled: true, mechanism: "swift.caught_error")
    static let caughtNSException = ErrorSemantics(
        level: "error", handled: true, mechanism: "objc.caught_exception")
    static let uncaughtNSException = ErrorSemantics(
        level: "fatal", handled: false, mechanism: "objc.uncaught_exception")
    static let fatalSignal = ErrorSemantics(
        level: "fatal", handled: false, mechanism: "native.signal")

    static func bridge(fatal: Bool, mechanism: String?) -> ErrorSemantics {
        ErrorSemantics(
            level: fatal ? "fatal" : "error",
            handled: !fatal,
            mechanism: mechanism.flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    static func message(level: String) -> ErrorSemantics {
        ErrorSemantics(level: level, handled: nil, mechanism: nil)
    }
}

enum ErrorOccurrenceContext {
    static let reservedKeys: Set<String> = [
        "level",
        "error.level",
        "error.handled",
        "error.mechanism",
        "release",
        "dist",
        "sdk.name",
        "sdk.version",
        "sdk.platform",
        "device.model.identifier",
        "device.model.name",
        "device.name",
        "os.name",
        "os.version",
        "os.type",
        "app.version",
        "app.build",
        "app.build_id",
        "telemetry.sdk.name",
        "telemetry.sdk.version",
        "telemetry.sdk.language",
        "device.id",
        "device.idfv",
        "device.serial_number",
        "device.installation.id",
        "ios.idfv",
    ]

    static func merge(
        user: [(String, String)],
        internalTags: [(String, String)],
        resource: ResourceAttributes,
        release: String?,
        dist: String?,
        semantics: ErrorSemantics?
    ) -> [(String, String)] {
        var tags = user.filter { !reservedKeys.contains($0.0) }
        tags.append(contentsOf: internalTags.filter { !reservedKeys.contains($0.0) })
        append(&tags, "release", release)
        append(&tags, "dist", dist)
        append(&tags, "sdk.name", resource.sdkName)
        append(&tags, "sdk.version", resource.sdkVersion)
        append(&tags, "sdk.platform", resource.sdkLanguage)
        append(&tags, "device.model.identifier", resource.runtime.deviceModelIdentifier)
        append(&tags, "device.model.name", resource.runtime.deviceModelName)
        append(&tags, "os.name", resource.runtime.osName)
        append(&tags, "os.version", resource.runtime.osVersion)
        append(&tags, "app.version", resource.runtime.appVersion)
        append(&tags, "app.build", resource.runtime.appBuild)
        if let semantics {
            append(&tags, "level", semantics.level)
            append(&tags, "error.level", semantics.level)
            if let handled = semantics.handled {
                tags.append(("error.handled", handled ? "true" : "false"))
            }
            append(&tags, "error.mechanism", semantics.mechanism)
        }
        return tags
    }

    private static func append(_ tags: inout [(String, String)], _ key: String, _ value: String?) {
        if let value, !value.isEmpty {
            tags.append((key, value))
        }
    }
}
