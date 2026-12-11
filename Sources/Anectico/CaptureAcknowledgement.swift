import CoreFoundation
import Foundation

struct CaptureAcknowledgement {
    static let maxBytes = 64 * 1024
    var delivered = 0
    var rejected: [DeliveryErrorReason] = []
    var retryIndices: Set<Int> = []
    var rejectionReasons: [Int: DeliveryErrorReason] = [:]
    var refusals: [Int: (field: String, rule: String)] = [:]

    private enum Invalid: Error { case receipt }

    private static func object(_ value: Any?, _ keys: Set<String>) throws -> [String: Any] {
        guard let object = value as? [String: Any], keys.isSubset(of: object.keys) else { throw Invalid.receipt }
        return object
    }

    private static func integer(_ value: Any?) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            !["f", "d"].contains(String(cString: number.objCType)),
            number.int64Value >= 0, number.int64Value <= 100
        else { throw Invalid.receipt }
        return number.intValue
    }

    private static func optionalString(_ value: Any?) throws -> String {
        guard let value else { return "" }
        guard let text = value as? String else { throw Invalid.receipt }
        return text
    }

    static func refusalRule(_ rule: String) -> String {
        let prefix = "CAPTURE_REFUSAL_RULE_"
        guard rule != prefix + "UNSPECIFIED" else { return "" }
        return (rule.hasPrefix(prefix) ? String(rule.dropFirst(prefix.count)) : rule).lowercased()
    }

    static func decode(_ raw: Data, status: Int, events: [[String: Any]]) -> Self? {
        try? parse(raw, status: status, events: events)
    }

    private static func parse(_ raw: Data, status: Int, events: [[String: Any]]) throws -> Self {
        guard raw.count <= maxBytes, (1...100).contains(events.count),
            String(data: raw, encoding: .utf8) != nil
        else { throw Invalid.receipt }
        let value = try JSONSerialization.jsonObject(with: raw)
        let failure = (value as? [String: Any])?["failure"] != nil
        let root = try object(value, ["version", "request_id", failure ? "failure" : "batch"])
        guard !failure || root["batch"] == nil else { throw Invalid.receipt }
        guard try integer(root["version"]) == 1,
            let id = root["request_id"] as? String, let uuid = UUID(uuidString: id),
            uuid.uuidString.lowercased() == id, id != "00000000-0000-0000-0000-000000000000"
        else { throw Invalid.receipt }
        if failure { return try requestFailure(root["failure"], status: status, count: events.count) }
        let batch = try object(root["batch"], ["received", "queued", "rejected", "unknown", "items"])
        guard status == 200, try integer(batch["received"]) == events.count,
            let items = batch["items"] as? [Any], items.count == events.count
        else { throw Invalid.receipt }
        var receipt = Self()
        for (index, value) in items.enumerated() {
            let item = try object(value, ["index", "delivery", "code", "retry"])
            guard try integer(item["index"]) == index,
                let delivery = item["delivery"] as? String,
                let code = item["code"] as? String, let retry = item["retry"] as? String
            else { throw Invalid.receipt }
            let field = try optionalString(item["field"])
            let rule = try optionalString(item["rule"])
            switch delivery {
            case "CAPTURE_DELIVERY_QUEUED":
                guard code == "CAPTURE_FAILURE_CODE_UNSPECIFIED", retry == "CAPTURE_RETRY_NONE"
                else { throw Invalid.receipt }
                receipt.delivered += 1
            case "CAPTURE_DELIVERY_REJECTED":
                guard retry == "CAPTURE_RETRY_AFTER_CHANGE" else { throw Invalid.receipt }
                if code == "CAPTURE_FAILURE_CODE_INVALID_EVENT" {
                    receipt.rejected.append(.invalidEvent)
                    receipt.rejectionReasons[index] = .invalidEvent
                    receipt.refusals[index] = (field, refusalRule(rule))
                } else if code == "CAPTURE_FAILURE_CODE_QUOTA_EXCEEDED",
                    !["identify", "$groupidentify"].contains(events[index]["event"] as? String ?? "")
                {
                    receipt.rejected.append(.quotaExceeded)
                    receipt.rejectionReasons[index] = .quotaExceeded
                } else {
                    throw Invalid.receipt
                }
            case "CAPTURE_DELIVERY_UNKNOWN":
                guard code == "CAPTURE_FAILURE_CODE_PUBLISH_UNCERTAIN",
                    retry == "CAPTURE_RETRY_SAME_MESSAGE_ID",
                    let id = events[index]["message_id"] as? String, !id.isEmpty
                else { throw Invalid.receipt }
                receipt.retryIndices.insert(index)
            default: throw Invalid.receipt
            }
        }
        guard try integer(batch["queued"]) == receipt.delivered,
            try integer(batch["rejected"]) == receipt.rejected.count,
            try integer(batch["unknown"]) == receipt.retryIndices.count
        else { throw Invalid.receipt }
        return receipt
    }

    private static func requestFailure(_ value: Any?, status: Int, count: Int) throws -> Self {
        let failure = try object(value, ["code", "retry"])
        let codes: [String: Int] = [
            "CAPTURE_FAILURE_CODE_INVALID_REQUEST": 400,
            "CAPTURE_FAILURE_CODE_UNAUTHENTICATED": 401,
            "CAPTURE_FAILURE_CODE_FORBIDDEN": 403,
            "CAPTURE_FAILURE_CODE_PROXY_SIGNATURE_INVALID": 403,
            "CAPTURE_FAILURE_CODE_PROXY_SIGNATURE_STALE": 403,
            "CAPTURE_FAILURE_CODE_TOO_LARGE": 413,
            "CAPTURE_FAILURE_CODE_RATE_LIMITED": 429,
            "CAPTURE_FAILURE_CODE_DEPENDENCY_UNAVAILABLE": 503,
        ]
        let retryable = status == 429 || status == 503
        guard let code = failure["code"] as? String, codes[code] == status,
            failure["retry"] as? String == (retryable ? "CAPTURE_RETRY_BACKOFF" : "CAPTURE_RETRY_AFTER_CHANGE")
        else { throw Invalid.receipt }
        return Self(
            rejected: retryable ? [] : Array(repeating: .forStatus(status), count: count),
            retryIndices: retryable ? Set(0..<count) : [],
            rejectionReasons: retryable
                ? [:] : Dictionary(uniqueKeysWithValues: (0..<count).map { ($0, .forStatus(status)) }))
    }
}
