import Foundation

enum ApiKey {
    private static let format =
        try! NSRegularExpression(pattern: "^an_[a-z]{2}[0-9]?_[A-Za-z0-9]{43}$")

    static func isValid(_ key: String) -> Bool {
        let range = NSRange(key.startIndex..., in: key)
        return format.firstMatch(in: key, range: range) != nil
    }
}
