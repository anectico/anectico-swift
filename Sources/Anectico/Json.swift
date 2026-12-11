import Foundation

enum Json {
    static func string(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func parse(_ string: String) -> Any? {
        guard let data = string.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    static func byteCount(_ value: Any) -> Int {
        (string(value)?.utf8.count) ?? 0
    }

    static func sanitizeObject(_ object: [String: Any]) -> [String: Any] {
        object.mapValues { sanitize($0) }
    }

    static func sanitize(_ value: Any) -> Any { sanitize(value, depth: 0) }

    private static func sanitize(_ value: Any, depth: Int) -> Any {
        guard depth < 32 else { return "[MaxDepth]" }
        switch value {
        case let dict as [String: Any]:
            return dict.mapValues { sanitize($0, depth: depth + 1) }
        case let array as [Any]:
            return array.map { sanitize($0, depth: depth + 1) }
        case let string as String:
            return string
        case is NSNull:
            return value
        case let number as NSNumber:
            let double = number.doubleValue
            return (double.isNaN || double.isInfinite) ? String(describing: number) : number
        default:
            return String(describing: value)
        }
    }
}
