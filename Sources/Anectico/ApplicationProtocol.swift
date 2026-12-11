import CoreFoundation
import Foundation

public indirect enum AnecticoJSON: Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String)
    case array([AnecticoJSON]), object([String: AnecticoJSON])

    public init(_ value: Any) throws {
        do {
            self = try Self.fromWire(value)
        } catch {
            throw AnecticoError(code: .invalidArgument, message: "value is not representable as JSON")
        }
    }

    static func fromWire(_ value: Any) throws -> AnecticoJSON {
        switch value {
        case is NSNull: return .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            guard n.doubleValue.isFinite else { throw ApplicationFailure(.invalidRequest) }
            return .number(n.doubleValue)
        case let s as String: return .string(s)
        case let a as [Any]: return .array(try a.map(fromWire))
        case let d as [String: Any]: return .object(try d.mapValues(fromWire))
        default: throw ApplicationFailure(.invalidRequest)
        }
    }

    public var foundationValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .number(let v): return v
        case .string(let v): return v
        case .array(let v): return v.map(\.foundationValue)
        case .object(let v): return v.mapValues(\.foundationValue)
        }
    }
}

public struct DeliveryStatus: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let accepted = DeliveryStatus(rawValue: "accepted")
    public static let unknown = DeliveryStatus(rawValue: "unknown")
    public static let expired = DeliveryStatus(rawValue: "expired")
    public static let invalidRequest = DeliveryStatus(rawValue: "invalid_request")
    public static let invalidResponse = DeliveryStatus(rawValue: "invalid_response")
    public static let identityUnavailable = DeliveryStatus(rawValue: "identity_unavailable")
    public static let transportError = DeliveryStatus(rawValue: "transport_error")
    public static let refused = DeliveryStatus(rawValue: "refused")
    public static let cancelled = DeliveryStatus(rawValue: "cancelled")
    public static let unconfigured = DeliveryStatus(rawValue: "unconfigured")
    public static let closed = DeliveryStatus(rawValue: "closed")
    public static let busy = DeliveryStatus(rawValue: "busy")
    public static let throttled = DeliveryStatus(rawValue: "throttled")
    public static let capabilityUnavailable = DeliveryStatus(rawValue: "capability_unavailable")
    public static let typeMismatch = DeliveryStatus(rawValue: "type_mismatch")
}

public struct DeliveryFailure: Equatable, Sendable {
    public let status: DeliveryStatus
    public let code: String
    public let httpStatus: Int?
    public let retryable: Bool
    public let retryAfter: TimeInterval?

    init(_ failure: ApplicationFailure, closed: Bool = false) {
        status = closed && failure.kind == .cancelled ? .closed : failure.deliveryStatus
        let raw = failure.code ?? (failure.kind == .identityCoverageUnsupported ? "identity_coverage_unsupported" : "")
        code = raw.isEmpty ? status.rawValue : raw.lowercased()
        httpStatus = failure.status
        retryable = failure.retryable
        retryAfter = failure.retryAfterMs.map { Double($0) / 1000 }
    }
}

@_spi(AnecticoBridge) public struct ApplicationFailure: Error, Equatable {
    public enum Kind: String {
        case invalidRequest = "invalid_request", invalidResponse = "invalid_response"
        case transportError = "transport_error", refused, cancelled, unconfigured, busy
        case identityUnavailable = "identity_unavailable", rateLimited = "rate_limited"
        case identityCoverageUnsupported = "identity_coverage_unsupported"
    }
    public let kind: Kind
    public let code: String?
    public let status: Int?
    public let retryable: Bool
    public let retryAfterMs: Int64?

    public init(
        _ kind: Kind, code: String? = nil, status: Int? = nil,
        retryable: Bool = false, retryAfterMs: Int64? = nil
    ) {
        self.kind = kind; self.code = code; self.status = status
        self.retryable = retryable; self.retryAfterMs = retryAfterMs
    }

    var deliveryStatus: DeliveryStatus {
        switch kind {
        case .invalidRequest: return .invalidRequest
        case .invalidResponse: return code == "expired" ? .expired : .invalidResponse
        case .transportError: return .transportError
        case .refused, .identityCoverageUnsupported: return .refused
        case .cancelled: return .cancelled
        case .unconfigured: return code == "SURVEY_UNAVAILABLE" ? .capabilityUnavailable : .unconfigured
        case .busy: return .busy
        case .identityUnavailable: return .identityUnavailable
        case .rateLimited: return .throttled
        }
    }
}

struct ApplicationTimestamp {
    let raw: String
    let date: Date
    init(_ raw: String, utc: Bool = false, version: Bool = false) throws {
        let pattern =
            version
            ? "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{6}Z$"
            : "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})$"
        guard ApplicationWire.matches(raw, pattern),
            !utc || raw.hasSuffix("Z")
        else { throw ApplicationFailure(.invalidResponse) }
        let a = Array(raw.utf8)
        func number(_ start: Int, _ end: Int) -> Int { Int(String(bytes: a[start..<end], encoding: .utf8)!)! }
        let y = number(0, 4), m = number(5, 7), d = number(8, 10)
        let h = number(11, 13), minute = number(14, 16), s = number(17, 19)
        let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard y > 0, (1...12).contains(m), (1...days[m - 1]).contains(d),
            h <= 23, minute <= 59, s <= 59
        else { throw ApplicationFailure(.invalidResponse) }
        var offset = 0
        if !raw.hasSuffix("Z") {
            let start = a.count - 6
            let oh = number(start + 1, start + 3), om = number(start + 4, start + 6)
            guard oh <= 23, om <= 59 else { throw ApplicationFailure(.invalidResponse) }
            offset = (oh * 60 + om) * 60 * (a[start] == 45 ? -1 : 1)
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let base = cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: minute, second: s))
        else { throw ApplicationFailure(.invalidResponse) }
        let fraction = raw.dropFirst(19).prefix { $0 != "Z" && $0 != "+" && $0 != "-" }
        self.raw = raw
        date = base.addingTimeInterval((Double("0" + fraction) ?? 0) - Double(offset))
    }
}

enum ApplicationWire {
    static let maxBytes = 1_048_576
    static func encode(_ object: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
    }
    static func object(_ data: Data) throws -> [String: Any] {
        guard data.count <= maxBytes, String(data: data, encoding: .utf8) != nil,
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw ApplicationFailure(.invalidResponse, retryable: true) }
        return object
    }
    static func bool(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
    static func integer(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
            n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue,
            let v = Int64(n.stringValue)
        else { return nil }
        return v
    }
    static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) == value.startIndex..<value.endIndex
    }
    static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 200 && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
            }
    }
    static func deliveryID(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }
    static func refusal(_ status: Int, _ body: Data, _ advice: Int64?) -> ApplicationFailure {
        let object = try? self.object(body)
        let message = object?["message"] as? String ?? ""
        let prefix = String(message.prefix { $0 != ":" && $0 != " " })
        let code = matches(prefix, "^[A-Z][A-Z0-9_]{0,100}$") ? prefix : nil
        let retryable = status == 408 || status == 429 || status >= 500
        return ApplicationFailure(
            code == "SURVEY_IDENTITY_COVERAGE_UNSUPPORTED" && status == 400
                ? .identityCoverageUnsupported
                : (retryable ? .transportError : .refused), code: code, status: status,
            retryable: retryable, retryAfterMs: advice)
    }
}

struct FlagEvaluationBinding {
    let distinctID: String
    let personProperties: [String: AnecticoJSON]
    let groups: [String: String]
    init(distinctID: String, personProperties: [String: AnecticoJSON] = [:], groups: [String: String] = [:]) throws {
        self.distinctID = distinctID; self.personProperties = personProperties; self.groups = groups
        _ = try FlagRequest(binding: self, keys: ["validation"])
    }
    init(uncheckedID: String, properties: [String: AnecticoJSON], groups: [String: String]) {
        distinctID = uncheckedID; personProperties = properties; self.groups = groups
    }
    var wire: [String: Any] {
        var result: [String: Any] = ["distinct_id": distinctID]
        if !personProperties.isEmpty { result["person_properties"] = personProperties.mapValues(\.foundationValue) }
        if !groups.isEmpty { result["groups"] = groups }
        return result
    }
    func exactlyMatches(_ other: Self) -> Bool {
        (try? ApplicationWire.encode(wire)) == (try? ApplicationWire.encode(other.wire))
    }
}

struct FlagRequest {
    let binding: FlagEvaluationBinding
    let keys: [String]
    let body: Data
    init(binding: FlagEvaluationBinding, keys: [String]) throws {
        guard (1...100).contains(keys.count), Set(keys).count == keys.count,
            keys.allSatisfy({ ApplicationWire.matches($0, "^[A-Za-z0-9_-]{1,200}$") }),
            ApplicationWire.identifier(binding.distinctID), binding.groups.count <= 10,
            binding.groups.allSatisfy({ ApplicationWire.identifier($0.key) && ApplicationWire.identifier($0.value) })
        else { throw ApplicationFailure(.invalidRequest) }
        var count = 0
        func visit(_ value: AnecticoJSON, depth: Int) throws {
            count += 1
            guard depth <= 16, count <= 4096 else { throw ApplicationFailure(.invalidRequest) }
            switch value {
            case .number(let n): guard n.isFinite else { throw ApplicationFailure(.invalidRequest) }
            case .object(let object):
                guard object.count <= 250, object.keys.allSatisfy({ $0.utf8.count <= 512 }) else {
                    throw ApplicationFailure(.invalidRequest)
                }
                for v in object.values { try visit(v, depth: depth + 1) }
            case .array(let array):
                guard array.count <= 250 else { throw ApplicationFailure(.invalidRequest) }
                for v in array { try visit(v, depth: depth + 1) }
            default: break
            }
        }
        try visit(.object(binding.personProperties), depth: 0)
        let context = try ApplicationWire.encode(binding.wire)
        guard context.count <= 16 * 1024 else { throw ApplicationFailure(.invalidRequest) }
        var wire = binding.wire; wire["flag_keys"] = keys
        body = try ApplicationWire.encode(wire)
        guard body.count <= 128 * 1024 else { throw ApplicationFailure(.invalidRequest) }
        self.binding = binding; self.keys = keys
    }
    init(wire: [String: Any]) throws {
        guard let id = wire["distinct_id"] as? String, let keys = wire["flag_keys"] as? [String],
            wire["groups"] == nil || wire["groups"] is [String: String],
            wire["person_properties"] == nil || wire["person_properties"] is [String: Any]
        else { throw ApplicationFailure(.invalidRequest) }
        let props = try (wire["person_properties"] as? [String: Any] ?? [:]).mapValues(AnecticoJSON.fromWire)
        try self.init(
            binding: FlagEvaluationBinding(
                uncheckedID: id, properties: props,
                groups: wire["groups"] as? [String: String] ?? [:]), keys: keys)
    }
}

public enum FlagValue: Equatable, Sendable {
    case bool(Bool), string(String)
    public var foundationValue: Any {
        switch self {
        case .bool(let v): return v;
        case .string(let v): return v
        }
    }
}

public struct FlagDecisionState: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let evaluated = FlagDecisionState(rawValue: "evaluated")
    public static let evaluationError = FlagDecisionState(rawValue: "evaluation_error")
    public static let unavailableFlag = FlagDecisionState(rawValue: "unavailable_flag")
    static let known: Set<FlagDecisionState> = [.evaluated, .evaluationError, .unavailableFlag]
}

@_spi(AnecticoBridge) public struct FlagInputContext: Equatable, Sendable {
    public let basis: String
    public let requiredInputsPresent: Bool?
    public let inputBinding: String?
    public func toDictionary() -> [String: Any] {
        var result: [String: Any] = ["basis": basis]
        if let requiredInputsPresent { result["required_inputs_present"] = requiredInputsPresent }
        if let inputBinding { result["input_binding"] = inputBinding }
        return result
    }
}

public struct FlagCoverage: Equatable, Sendable {
    public let complete: Bool
    public let requestedKeyCount: Int
}

public struct FlagDecision: Equatable, Sendable {
    public let key: String
    public let state: FlagDecisionState
    public let value: FlagValue?
    public let payload: AnecticoJSON?
    public let payloadPresent: Bool
    public let isFallback: Bool
    public let decisionContextId: String
    public let coverage: FlagCoverage
    @_spi(AnecticoBridge) public let definitionVersion: String?
    @_spi(AnecticoBridge) public let inputContext: FlagInputContext
    let reportedFallback: Bool?
}

struct FlagDecisionDocument {
    let projectID: String
    let evaluatedAt: String
    let maxAgeSeconds: Int
    let decisionContextID: String
    let decisions: [String: FlagDecision]
    let expiresAt: Date
    let expiresAtTimestamp: String
    let requestedKeyCount: Int
    let complete: Bool
}

enum FlagProtocol {
    static func decode(_ data: Data, request: FlagRequest, projectID: String, now: Date) throws -> FlagDecisionDocument
    {
        let root = try ApplicationWire.object(data)
        guard let project = root["project_id"] as? String, project.utf8.elementsEqual(projectID.utf8),
            let at = root["evaluated_at"] as? String, let time = try? ApplicationTimestamp(at, utc: true),
            time.date <= now, ApplicationWire.integer(root["max_age_seconds"]) == 30,
            let context = root["decision_context_id"] as? String,
            ApplicationWire.matches(context, "^sha256:[a-f0-9]{64}$"),
            let coverage = root["coverage"] as? [String: Any], ApplicationWire.bool(coverage["complete"]) == true,
            ApplicationWire.integer(coverage["requested_key_count"]) == Int64(request.keys.count),
            let raw = root["decisions"] as? [String: Any], Set(raw.keys) == Set(request.keys)
        else { throw ApplicationFailure(.invalidResponse, retryable: true) }
        let coverageValue = FlagCoverage(complete: true, requestedKeyCount: request.keys.count)
        let decisions = try Dictionary(
            uniqueKeysWithValues: raw.map { key, value -> (String, FlagDecision) in
                guard let object = value as? [String: Any], let stateRaw = object["state"] as? String,
                    case let state = FlagDecisionState(rawValue: stateRaw), FlagDecisionState.known.contains(state),
                    let input = object["input_context"] as? [String: Any],
                    let basis = input["basis"] as? String,
                    ["explicit_inputs", "hydrated_context", "unestablished"].contains(basis),
                    ApplicationWire.bool(object["is_fallback"]) != nil,
                    input["required_inputs_present"] == nil
                        || ApplicationWire.bool(input["required_inputs_present"]) != nil,
                    input["input_binding"] == nil || input["input_binding"] is String,
                    object["payload_present"] == nil || ApplicationWire.bool(object["payload_present"]) != nil
                else { throw ApplicationFailure(.invalidResponse, retryable: true) }
                var v: FlagValue?
                if let b = object["bool_value"] {
                    guard let bool = ApplicationWire.bool(b), object["string_value"] == nil else {
                        throw ApplicationFailure(.invalidResponse)
                    }
                    v = .bool(bool)
                } else if let s = object["string_value"] {
                    guard let string = s as? String, !string.isEmpty else { throw ApplicationFailure(.invalidResponse) }
                    v = .string(string)
                }
                let fallback = ApplicationWire.bool(object["is_fallback"])
                let version = object["definition_version"] as? String
                guard object["definition_version"] == nil || version != nil else {
                    throw ApplicationFailure(.invalidResponse)
                }
                let authoritative = version.flatMap { $0.isEmpty ? nil : $0 }
                if let authoritative { _ = try ApplicationTimestamp(authoritative, utc: true, version: true) }
                switch state {
                case .evaluated:
                    guard v != nil, fallback == false, authoritative != nil else {
                        throw ApplicationFailure(.invalidResponse)
                    }
                case .evaluationError:
                    guard authoritative == nil, v == nil || fallback == true else {
                        throw ApplicationFailure(.invalidResponse)
                    }
                default:
                    guard v == nil, authoritative == nil, fallback != true else {
                        throw ApplicationFailure(.invalidResponse)
                    }
                }
                let present = ApplicationWire.bool(object["payload_present"]) ?? false
                guard !present || object["payload"] != nil else { throw ApplicationFailure(.invalidResponse) }
                return (
                    key,
                    FlagDecision(
                        key: key, state: state, value: v,
                        payload: present ? try AnecticoJSON.fromWire(object["payload"]!) : nil,
                        payloadPresent: present, isFallback: fallback ?? false, decisionContextId: context,
                        coverage: coverageValue, definitionVersion: authoritative,
                        inputContext: FlagInputContext(
                            basis: basis, requiredInputsPresent: ApplicationWire.bool(input["required_inputs_present"]),
                            inputBinding: input["input_binding"] as? String),
                        reportedFallback: fallback)
                )
            })
        let whole = try ApplicationTimestamp(String(at.prefix(19)) + "Z", utc: true)
        let formatter = ISO8601DateFormatter()
        let expiry = String(formatter.string(from: whole.date.addingTimeInterval(30)).prefix(19)) + at.dropFirst(19)
        return FlagDecisionDocument(
            projectID: project, evaluatedAt: at, maxAgeSeconds: 30, decisionContextID: context,
            decisions: decisions, expiresAt: time.date.addingTimeInterval(30), expiresAtTimestamp: expiry,
            requestedKeyCount: request.keys.count,
            complete: true)
    }
}
