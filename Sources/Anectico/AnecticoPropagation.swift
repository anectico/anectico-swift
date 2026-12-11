import Foundation

enum AnecticoPropagation {
    static let baggageDistinctIdKey = "anectico.distinct_id"
    private static let traceparentHeader = "traceparent"
    private static let baggageHeader = "baggage"

    static func newTraceparent() -> String {
        "00-\(Ids.traceId())-\(Ids.spanId())-01"
    }

    static func baggageWithDistinctId(_ distinctId: String, existing: String? = nil) -> String {
        guard !distinctId.trimmingCharacters(in: .whitespaces).isEmpty else {
            return existing ?? ""
        }
        let member = "\(baggageDistinctIdKey)=\(percentEncode(distinctId))"
        let preserved = (existing ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter {
                !$0.isEmpty
                    && $0.split(separator: "=", maxSplits: 1).first.map {
                        $0.trimmingCharacters(in: .whitespaces)
                    } != baggageDistinctIdKey
            }
        return (preserved + [member]).joined(separator: ",")
    }

    static func apply(to request: inout URLRequest) {
        if request.value(forHTTPHeaderField: traceparentHeader)?.isEmpty != false {
            request.setValue(newTraceparent(), forHTTPHeaderField: traceparentHeader)
        }
        guard let distinctId = Anectico.distinctId,
            !distinctId.trimmingCharacters(in: .whitespaces).isEmpty
        else {
            return
        }
        let existing = request.value(forHTTPHeaderField: baggageHeader)
        request.setValue(baggageWithDistinctId(distinctId, existing: existing), forHTTPHeaderField: baggageHeader)
    }

    static func percentEncode(_ value: String) -> String {
        var result = ""
        for byte in value.utf8 {
            let scalar = Unicode.Scalar(byte)
            if unreserved.contains(Character(scalar)) {
                result.unicodeScalars.append(scalar)
            } else {
                result += "%"
                result += String(format: "%02X", byte)
            }
        }
        return result
    }

    private static let unreserved: Set<Character> =
        Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
}
