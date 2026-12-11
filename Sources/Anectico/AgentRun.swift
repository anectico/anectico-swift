import Foundation

public struct AgentRunOptions: Equatable, Sendable {
    public let agentId: String?
    public let agentVersion: String?
    public let conversationId: String?

    public init(
        agentId: String? = nil,
        agentVersion: String? = nil,
        conversationId: String? = nil
    ) {
        self.agentId = agentId
        self.agentVersion = agentVersion
        self.conversationId = conversationId
    }
}

public enum AgentRunTerminalStatus: String, Sendable {
    case completed
    case failed
    case timedOut = "timed_out"
    case cancelled
    case maxSteps = "max_steps"
}

public final class AgentRun: @unchecked Sendable {
    private let emit: (AgentRunTerminalStatus, String) -> Bool
    private let lock = NSLock()
    private var ended = false

    init(emit: @escaping (AgentRunTerminalStatus, String) -> Bool) {
        self.emit = emit
    }

    @discardableResult
    public func end(
        _ status: AgentRunTerminalStatus = .completed,
        terminalReason: String? = nil
    ) -> Bool {
        let reason = (terminalReason ?? Self.defaultReason(status))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard reason.range(of: #"^[a-z][a-z0-9_]{0,63}$"#, options: .regularExpression) != nil else {
            return false
        }

        lock.lock()
        defer { lock.unlock() }
        if ended { return true }
        guard emit(status, reason) else { return false }
        ended = true
        return true
    }

    private static func defaultReason(_ status: AgentRunTerminalStatus) -> String {
        switch status {
        case .timedOut:
            return "timeout"
        case .cancelled:
            return "user_cancelled"
        default:
            return status.rawValue
        }
    }
}

final class AgentRunClient {
    private let transport: Transport
    private let identity: IdentityManager
    private let session: SessionManager
    private let resource: ResourceAttributes
    private let execute: AsyncExecutor
    private let nowNanos: () -> Int64
    private let outcomes: OtlpDeliveryOutcomes
    private let pending: PendingErrorStore?

    init(
        transport: Transport,
        identity: IdentityManager,
        session: SessionManager,
        resource: ResourceAttributes,
        execute: @escaping AsyncExecutor,
        nowNanos: @escaping () -> Int64 = { nowMillis() * 1_000_000 },
        outcomes: OtlpDeliveryOutcomes = OtlpDeliveryOutcomes(),
        pending: PendingErrorStore? = nil
    ) {
        self.transport = transport
        self.identity = identity
        self.session = session
        self.resource = resource
        self.execute = execute
        self.nowNanos = nowNanos
        self.outcomes = outcomes
        self.pending = pending
    }

    func start(
        _ agent: String,
        options: AgentRunOptions = AgentRunOptions(),
        startTimeUnixNano: Int64? = nil
    ) -> AgentRun {
        let distinctId = identity.getDistinctId()
        let sessionId = session.peekSessionId()
        let startNanos = startTimeUnixNano ?? nowNanos()
        return AgentRun { [self] status, reason in
            self.outcomes.enqueue()
            self.execute { [self] in
                defer { self.outcomes.completed() }
                let export = AgentRunExport(
                    agent: agent,
                    options: options,
                    status: status,
                    terminalReason: reason,
                    distinctId: distinctId,
                    sessionId: sessionId,
                    resource: self.resource,
                    startNanos: startNanos,
                    endNanos: self.nowNanos()
                )
                let body = OtlpAgentRunSerializer.serializeString(export)
                if case .retryable = self.transport.sendOtlp(body), self.pending?.save(body) != true {
                    self.outcomes.record(.unknown(reason: "agent_run_not_spooled"), count: 1)
                }
            }
            return true
        }
    }

    func record(
        agent: String,
        options: AgentRunOptions,
        status: String,
        terminalReason: String,
        startTimeUnixNano: String
    ) -> Bool {
        let normalizedStatus = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let terminalStatus = AgentRunTerminalStatus(rawValue: normalizedStatus),
            let startNanos = Int64(startTimeUnixNano), startNanos > 0
        else {
            return false
        }
        return start(agent, options: options, startTimeUnixNano: startNanos)
            .end(terminalStatus, terminalReason: terminalReason)
    }
}

private struct AgentRunExport {
    let agent: String
    let options: AgentRunOptions
    let status: AgentRunTerminalStatus
    let terminalReason: String
    let distinctId: String
    let sessionId: String
    let resource: ResourceAttributes
    let startNanos: Int64
    let endNanos: Int64
}

private enum OtlpAgentRunSerializer {
    static func serializeString(_ export: AgentRunExport) -> String {
        Json.string(serialize(export)) ?? "{\"resourceSpans\":[]}"
    }

    private static func serialize(_ export: AgentRunExport) -> [String: Any] {
        [
            "resourceSpans": [
                [
                    "resource": ["attributes": resourceAttributes(export.resource)],
                    "scopeSpans": [
                        [
                            "scope": [
                                "name": export.resource.sdkName,
                                "version": export.resource.sdkVersion,
                            ],
                            "spans": [span(export)],
                        ]
                    ],
                ]
            ]
        ]
    }

    private static func span(_ export: AgentRunExport) -> [String: Any] {
        var attributes: [[String: Any]] = [
            stringAttribute("gen_ai.operation.name", "invoke_agent"),
            stringAttribute("gen_ai.agent.name", export.agent),
        ]
        appendIfPresent(&attributes, "gen_ai.agent.id", export.options.agentId)
        appendIfPresent(&attributes, "gen_ai.agent.version", export.options.agentVersion)
        appendIfPresent(&attributes, "gen_ai.conversation.id", export.options.conversationId)
        appendIfPresent(&attributes, "anectico.distinct_id", export.distinctId)
        appendIfPresent(&attributes, "session.id", export.sessionId)
        attributes.append(stringAttribute("anectico.agent.run.status", export.status.rawValue))
        attributes.append(stringAttribute("anectico.agent.run.terminal_reason", export.terminalReason))

        return [
            "traceId": Ids.traceId(),
            "spanId": Ids.spanId(),
            "name": "invoke_agent \(export.agent)",
            "kind": 1,
            "startTimeUnixNano": String(export.startNanos),
            "endTimeUnixNano": String(export.endNanos),
            "status": ["code": statusCode(export.status)],
            "attributes": attributes,
        ]
    }

    private static func statusCode(_ status: AgentRunTerminalStatus) -> Int {
        switch status {
        case .completed:
            return 1
        case .failed, .timedOut:
            return 2
        case .cancelled, .maxSteps:
            return 0
        }
    }

    private static func resourceAttributes(_ resource: ResourceAttributes) -> [[String: Any]] {
        var attributes = [stringAttribute("service.name", resource.serviceName)]
        appendIfPresent(&attributes, "service.version", resource.serviceVersion)
        appendIfPresent(&attributes, "deployment.environment", resource.environment)
        appendIfPresent(&attributes, "release", resource.release)
        appendIfPresent(&attributes, "dist", resource.dist)
        attributes.append(stringAttribute("telemetry.sdk.name", resource.sdkName))
        attributes.append(stringAttribute("telemetry.sdk.version", resource.sdkVersion))
        attributes.append(stringAttribute("telemetry.sdk.language", resource.sdkLanguage))
        appendIfPresent(&attributes, "telemetry.distro.name", resource.runtime.distroName)
        appendIfPresent(&attributes, "telemetry.distro.version", resource.runtime.distroVersion)
        attributes.append(stringAttribute("os.type", resource.osType))
        appendIfPresent(&attributes, "device.model.identifier", resource.runtime.deviceModelIdentifier)
        appendIfPresent(&attributes, "device.model.name", resource.runtime.deviceModelName)
        appendIfPresent(&attributes, "os.name", resource.runtime.osName)
        appendIfPresent(&attributes, "os.version", resource.runtime.osVersion)
        appendIfPresent(&attributes, "app.version", resource.runtime.appVersion)
        appendIfPresent(&attributes, "app.build_id", resource.runtime.appBuild)
        return attributes
    }

    private static func appendIfPresent(
        _ attributes: inout [[String: Any]],
        _ key: String,
        _ value: String?
    ) {
        if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            attributes.append(stringAttribute(key, value))
        }
    }

    private static func stringAttribute(_ key: String, _ value: String) -> [String: Any] {
        ["key": key, "value": ["stringValue": value]]
    }
}
