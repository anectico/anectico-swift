import Foundation

protocol KeyValueStore: AnyObject {
    func getString(_ key: String) -> String?
    func putString(_ key: String, _ value: String)
    func remove(_ key: String)
}

final class InMemoryKeyValueStore: KeyValueStore {
    private var map: [String: String] = [:]
    private let lock = NSLock()

    init() {}

    func getString(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return map[key]
    }

    func putString(_ key: String, _ value: String) {
        lock.lock()
        defer { lock.unlock() }
        map[key] = value
    }

    func remove(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        map.removeValue(forKey: key)
    }
}

final class UserDefaultsStore: KeyValueStore {
    static let suiteName = "anectico_sdk"

    private let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: UserDefaultsStore.suiteName) ?? .standard
    }

    func getString(_ key: String) -> String? {
        defaults.string(forKey: key)
    }

    func putString(_ key: String, _ value: String) {
        defaults.set(value, forKey: key)
    }

    func remove(_ key: String) {
        defaults.removeObject(forKey: key)
    }
}
