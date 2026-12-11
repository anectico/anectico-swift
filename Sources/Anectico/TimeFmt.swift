import Foundation

enum TimeFmt {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return formatter
    }()

    private static let lock = NSLock()

    static func rfc3339(_ epochMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(epochMs) / 1000.0)
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

func nowMillis() -> Int64 {
    Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
}
