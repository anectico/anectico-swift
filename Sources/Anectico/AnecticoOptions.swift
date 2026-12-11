import Foundation

public struct AnecticoError: Error, LocalizedError, Equatable, Sendable {
    public struct Code: RawRepresentable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let invalidOptions = Code(rawValue: "invalid_options")
        public static let invalidArgument = Code(rawValue: "invalid_argument")
        public static let shutdownPending = Code(rawValue: "shutdown_pending")
        public static let storageUnavailable = Code(rawValue: "storage_unavailable")
    }

    public let code: Code
    public let message: String

    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }

    static func options(_ message: String) -> AnecticoError { AnecticoError(code: .invalidOptions, message: message) }
}

public struct AnecticoLogLevel: RawRepresentable, Hashable, Comparable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let debug = AnecticoLogLevel(rawValue: "debug")
    public static let info = AnecticoLogLevel(rawValue: "info")
    public static let warn = AnecticoLogLevel(rawValue: "warn")
    public static let error = AnecticoLogLevel(rawValue: "error")
    public static let off = AnecticoLogLevel(rawValue: "off")

    var rank: Int {
        switch rawValue {
        case "debug": return 0
        case "info": return 1
        case "warn": return 2
        case "error": return 3
        default: return 4
        }
    }

    public static func < (lhs: AnecticoLogLevel, rhs: AnecticoLogLevel) -> Bool { lhs.rank < rhs.rank }
}

public struct AnecticoOptions {
    public var apiKey: String
    public var captureApiKey: String?
    public var deliveryApiKey: String?
    public var projectId: String?
    public var endpoint: String?
    public var environment: String?
    public var release: String?
    public var dist: String?
    public var serviceName: String?
    public var flushAt: Int
    public var flushInterval: TimeInterval
    public var maxQueueSize: Int
    public var maxStackTraceFrames: Int
    public var breadcrumbCapacity: Int
    public var errorsSampleRate: Double
    public var enableCrashReporting: Bool
    public var logLevel: AnecticoLogLevel
    @_spi(Experimental) public var replayApiKey: String?
    @_spi(Experimental) public var nativeReplay: NativeReplayOptions?
    @_spi(Testing) public var applicationTransport: ApplicationTransport?
    @_spi(AnecticoBridge) public var distribution: SdkDistribution?

    public init(
        apiKey: String,
        captureApiKey: String? = nil,
        deliveryApiKey: String? = nil,
        projectId: String? = nil,
        endpoint: String? = nil,
        environment: String? = nil,
        release: String? = nil,
        dist: String? = nil,
        serviceName: String? = nil,
        flushAt: Int = 20,
        flushInterval: TimeInterval = 5,
        maxQueueSize: Int = 10000,
        maxStackTraceFrames: Int = 50,
        breadcrumbCapacity: Int = 100,
        errorsSampleRate: Double = 1.0,
        enableCrashReporting: Bool = true,
        logLevel: AnecticoLogLevel = .warn
    ) {
        self.apiKey = apiKey
        self.captureApiKey = captureApiKey
        self.deliveryApiKey = deliveryApiKey
        self.projectId = projectId
        self.endpoint = endpoint
        self.environment = environment
        self.release = release
        self.dist = dist
        self.serviceName = serviceName
        self.flushAt = flushAt
        self.flushInterval = flushInterval
        self.maxQueueSize = maxQueueSize
        self.maxStackTraceFrames = maxStackTraceFrames
        self.breadcrumbCapacity = breadcrumbCapacity
        self.errorsSampleRate = errorsSampleRate
        self.enableCrashReporting = enableCrashReporting
        self.logLevel = logLevel
    }

    static let keyPattern = "^an_[a-z]{2}[0-9]?_[A-Za-z0-9]{43}$"

    static func region(of key: String) -> String? {
        guard ApplicationWire.matches(key, keyPattern) else { return nil }
        let parts = key.split(separator: "_", maxSplits: 2)
        return parts.count == 3 ? String(parts[1]) : nil
    }

    static func regionEndpoint(_ region: String) -> String {
        region == "eu" ? "https://ingest.anectico.com" : "https://ingest.\(region).anectico.com"
    }

    func resolvedEndpoint() throws -> String {
        if let endpoint {
            guard let components = URLComponents(string: endpoint),
                let scheme = components.scheme?.lowercased(),
                scheme == "http" || scheme == "https",
                components.host?.isEmpty == false,
                components.user == nil,
                components.password == nil,
                components.query == nil,
                components.fragment == nil
            else {
                throw AnecticoError.options(
                    "endpoint must be an absolute HTTP(S) URL without userinfo, query, or fragment")
            }
            return ResolvedConfig.trimTrailingSlash(endpoint)
        }
        let keys = [apiKey, captureApiKey, deliveryApiKey, replayApiKey].compactMap { $0 }
        let regions = Set(keys.compactMap(Self.region(of:)))
        guard regions.count == 1, let region = regions.first else {
            throw AnecticoError.options(
                regions.isEmpty
                    ? "endpoint is required when no key carries a region prefix (an_<region>_)"
                    : "keys name different regions; pass endpoint explicitly")
        }
        return Self.regionEndpoint(region)
    }

    func validate() throws {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AnecticoError.options("apiKey is required")
        }
        let endpoint = try resolvedEndpoint()
        if let captureApiKey {
            guard ApplicationWire.matches(captureApiKey, Self.keyPattern) else {
                throw AnecticoError.options("captureApiKey must be an issued Anectico API key")
            }
            guard captureApiKey != apiKey else {
                throw AnecticoError.options("captureApiKey must differ from apiKey")
            }
        }
        if let deliveryApiKey {
            guard ApplicationWire.matches(deliveryApiKey, Self.keyPattern),
                deliveryApiKey != apiKey, deliveryApiKey != captureApiKey
            else {
                throw AnecticoError.options(
                    "deliveryApiKey must be a valid, separately issued client delivery key")
            }
            guard let projectId else {
                throw AnecticoError.options("deliveryApiKey requires projectId")
            }
            try ApplicationConfiguration.validate(endpoint: endpoint, projectID: projectId)
            if let environment, environment.utf8.count > 200 {
                throw AnecticoError.options("environment must be at most 200 UTF-8 bytes")
            }
        }
        if let nativeReplay {
            guard let captureApiKey, let replayApiKey, let projectId,
                replayApiKey != apiKey, replayApiKey != deliveryApiKey
            else {
                throw AnecticoError.options(
                    "native replay needs projectId, replayApiKey and a separate captureApiKey")
            }
            try nativeReplay.validate(
                endpoint: endpoint, projectID: projectId, replayApiKey: replayApiKey, captureApiKey: captureApiKey)
        }
        guard flushAt > 0 else {
            throw AnecticoError.options("flushAt must be positive")
        }
        guard flushInterval.isFinite, flushInterval >= 0 else {
            throw AnecticoError.options("flushInterval must be non-negative")
        }
        guard maxStackTraceFrames >= 0 else {
            throw AnecticoError.options("maxStackTraceFrames must be non-negative")
        }
        guard breadcrumbCapacity > 0 else {
            throw AnecticoError.options("breadcrumbCapacity must be positive")
        }
        guard maxQueueSize > 0 else {
            throw AnecticoError.options("maxQueueSize must be positive")
        }
        guard errorsSampleRate.isFinite, (0.0...1.0).contains(errorsSampleRate) else {
            throw AnecticoError.options("errorsSampleRate must be finite and between 0 and 1")
        }
    }
}

struct ResolvedConfig {
    let apiKey: String
    let captureApiKey: String?
    let endpoint: String
    let projectID: String?
    let deliveryApiKey: String?
    let applicationTransport: ApplicationTransport?
    let nativeReplay: NativeReplayOptions?
    let environment: String
    let release: String
    let dist: String
    let serviceName: String
    let serviceVersion: String
    let flushAt: Int
    let flushIntervalMs: Int
    let maxStackTraceFrames: Int
    let breadcrumbCapacity: Int
    let maxQueueSize: Int
    let errorSampleRate: Double
    let enableCrashReporting: Bool
    let logLevel: AnecticoLogLevel
    let runtimeContext: MobileRuntimeContext

    var resource: ResourceAttributes {
        ResourceAttributes(
            serviceName: serviceName,
            serviceVersion: serviceVersion,
            environment: environment,
            release: release,
            dist: dist,
            runtime: runtimeContext
        )
    }

    var lifecycleContext: LifecycleContext {
        LifecycleContext(
            release: release,
            appVersion: runtimeContext.appVersion,
            appBuild: runtimeContext.appBuild.isEmpty ? dist : runtimeContext.appBuild,
            platform: "ios",
            osName: runtimeContext.osName,
            osVersion: runtimeContext.osVersion,
            deviceFamily: runtimeContext.deviceModelIdentifier.isEmpty
                ? runtimeContext.deviceModelName
                : runtimeContext.deviceModelIdentifier
        )
    }

    static func resolve(
        _ options: AnecticoOptions,
        bundleId: String,
        bundleVersion: String?,
        bundleBuild: String? = nil,
        runtimeContext: MobileRuntimeContext? = nil
    ) -> ResolvedConfig {
        let serviceName = nonBlank(options.serviceName) ?? bundleId
        let release = nonBlank(options.release) ?? ""
        var runtime = (runtimeContext ?? MobileRuntimeContext.current())
            .fillingAppDefaults(version: bundleVersion, build: bundleBuild)
        if let distribution = options.distribution {
            runtime.distroName = distribution.name
            runtime.distroVersion = distribution.version
        }
        var replay = options.nativeReplay
        let endpoint = (try? options.resolvedEndpoint()) ?? trimTrailingSlash(options.endpoint ?? "")
        if replay != nil {
            replay?.endpoint = endpoint
            replay?.projectID = options.projectId ?? ""
            replay?.replayApiKey = options.replayApiKey ?? ""
        }
        return ResolvedConfig(
            apiKey: options.apiKey,
            captureApiKey: options.captureApiKey,
            endpoint: endpoint,
            projectID: options.projectId,
            deliveryApiKey: options.deliveryApiKey,
            applicationTransport: options.applicationTransport,
            nativeReplay: replay,
            environment: nonBlank(options.environment) ?? "",
            release: release,
            dist: options.dist ?? "",
            serviceName: serviceName,
            serviceVersion: release,
            flushAt: options.flushAt,
            flushIntervalMs: Int((options.flushInterval * 1000).rounded()),
            maxStackTraceFrames: options.maxStackTraceFrames,
            breadcrumbCapacity: options.breadcrumbCapacity,
            maxQueueSize: options.maxQueueSize,
            errorSampleRate: options.errorsSampleRate,
            enableCrashReporting: options.enableCrashReporting,
            logLevel: options.logLevel,
            runtimeContext: runtime
        )
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return value
    }

    static func trimTrailingSlash(_ value: String) -> String {
        var result = value
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

@_spi(AnecticoBridge) public struct SdkDistribution: Equatable, Sendable {
    public let name: String
    public let version: String
    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

struct ResourceAttributes {
    static let sdkName = AnecticoVersion.name
    static let sdkVersion = AnecticoVersion.version

    let serviceName: String
    let serviceVersion: String
    let environment: String
    let release: String
    let dist: String
    let runtime: MobileRuntimeContext

    let sdkName = ResourceAttributes.sdkName
    let sdkVersion = ResourceAttributes.sdkVersion
    let sdkLanguage = "swift"
    let osType = "ios"

    init(
        serviceName: String,
        serviceVersion: String,
        environment: String,
        release: String,
        dist: String,
        runtime: MobileRuntimeContext = .empty
    ) {
        self.serviceName = serviceName
        self.serviceVersion = serviceVersion
        self.environment = environment
        self.release = release
        self.dist = dist
        self.runtime = runtime
    }
}
