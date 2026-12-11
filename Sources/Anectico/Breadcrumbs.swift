import Foundation

struct Breadcrumb {
    let timestamp: String
    let category: String
    let message: String
    let level: String
    let data: [String: Any]?

    init(
        timestamp: String,
        category: String,
        message: String,
        level: String,
        data: [String: Any]? = nil
    ) {
        self.timestamp = timestamp
        self.category = category
        self.message = message
        self.level = level
        self.data = data
    }

    func asJsonObject() -> [String: Any] {
        var object: [String: Any] = [
            "timestamp": timestamp,
            "category": category,
            "message": message,
            "level": level,
        ]
        if let data, !data.isEmpty {
            object["data"] = data
        }
        return object
    }
}

func serializeBreadcrumbs(_ crumbs: [Breadcrumb]) -> String {
    let objects = crumbs.compactMap { crumb -> [String: Any]? in
        let object = crumb.asJsonObject()
        guard JSONSerialization.isValidJSONObject(object) else {
            AnecticoLog.w("dropping unserializable breadcrumb (category=\(crumb.category))")
            return nil
        }
        return object
    }
    return Json.string(objects) ?? "[]"
}

final class BreadcrumbBuffer {
    static let defaultCapacity = 100
    static let levelDebug = "debug"
    static let levelInfo = "info"
    static let levelWarning = "warning"
    static let levelError = "error"
    static let allowedLevels: Set<String> = [levelDebug, levelInfo, levelWarning, levelError]

    private let capacity: Int
    private let now: () -> Int64
    private let lock = NSLock()
    private var entries: [Breadcrumb] = []

    init(capacity: Int = BreadcrumbBuffer.defaultCapacity, now: @escaping () -> Int64 = nowMillis) {
        self.capacity = capacity
        self.now = now
    }

    func add(_ category: String, _ message: String, level: String = levelInfo, data: [String: Any]? = nil) {
        let snapshot = (data?.isEmpty == false) ? data.map { Json.sanitizeObject($0) } : nil
        let crumb = Breadcrumb(
            timestamp: TimeFmt.rfc3339(now()),
            category: category,
            message: message,
            level: normalizeLevel(level),
            data: snapshot
        )
        lock.lock()
        defer { lock.unlock() }
        entries.append(crumb)
        while entries.count > capacity {
            entries.removeFirst()
        }
    }

    func isEmpty() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.isEmpty
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func snapshot() -> [Breadcrumb] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func serialize() -> String {
        serializeBreadcrumbs(snapshot())
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }

    private func normalizeLevel(_ level: String) -> String {
        BreadcrumbBuffer.allowedLevels.contains(level) ? level : BreadcrumbBuffer.levelInfo
    }
}
