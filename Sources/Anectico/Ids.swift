import Foundation

enum Ids {
    static func uuid() -> String { UUID().uuidString.lowercased() }

    static func errorId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    static func traceId() -> String { randomHex(16) }

    static func spanId() -> String { randomHex(8) }

    private static func randomHex(_ numBytes: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: numBytes)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: UInt8.min...UInt8.max)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
