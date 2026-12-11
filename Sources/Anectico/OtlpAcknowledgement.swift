import CoreFoundation
import Foundation

enum OtlpAcknowledgement {
    static let maxBytes = 64 * 1024

    static func parse(_ body: Data) -> TransportResult {
        guard body.count <= maxBytes, String(data: body, encoding: .utf8) != nil,
            let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
            root.keys.allSatisfy({ $0 == "partialSuccess" })
        else { return .unknown(reason: "invalid_otlp_receipt") }
        guard root.keys.contains("partialSuccess") else { return .success }
        guard let partial = root["partialSuccess"] as? [String: Any],
            partial.keys.allSatisfy({ $0 == "rejectedSpans" || $0 == "errorMessage" })
        else { return .unknown(reason: "invalid_otlp_receipt") }
        var rejected: Int64 = 0
        if let raw = partial["rejectedSpans"] {
            let text: String
            if let number = raw as? NSNumber {
                guard CFGetTypeID(number) != CFBooleanGetTypeID() else {
                    return .unknown(reason: "invalid_otlp_receipt")
                }
                text = number.stringValue
            } else if let string = raw as? String {
                text = string
            } else {
                return .unknown(reason: "invalid_otlp_receipt")
            }
            guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let count = Int64(text), count >= 0
            else { return .unknown(reason: "invalid_otlp_receipt") }
            rejected = count
        }
        let warning: String
        if let raw = partial["errorMessage"] {
            guard let value = raw as? String else { return .unknown(reason: "invalid_otlp_receipt") }
            warning = value
        } else {
            warning = ""
        }
        return .partialSuccess(rejected: rejected, warning: warning)
    }
}
