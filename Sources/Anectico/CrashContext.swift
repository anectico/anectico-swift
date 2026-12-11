import Foundation

struct CrashContext {
    var distinctId: String
    var anonId: String
    var sessionId: String
    var sessionStartMs: Int64?
    var sessionLastMs: Int64?
    var groups: [(String, String)]
    var user: AnecticoUser?
    var breadcrumbsJson: String
    var release: String
    var dist: String
    var environment: String
    var serviceName: String
    var serviceVersion: String
    var deviceModelIdentifier: String = ""
    var deviceModelName: String = ""
    var osName: String = ""
    var osVersion: String = ""
    var appVersion: String = ""
    var appBuild: String = ""
    var distroName: String = ""
    var distroVersion: String = ""

    var runtimeContext: MobileRuntimeContext {
        MobileRuntimeContext(
            deviceModelIdentifier: deviceModelIdentifier,
            deviceModelName: deviceModelName,
            osName: osName,
            osVersion: osVersion,
            appVersion: appVersion,
            appBuild: appBuild,
            distroName: distroName,
            distroVersion: distroVersion
        )
    }

    func toJsonObject() -> [String: Any] {
        var groupMap: [String: Any] = [:]
        for (type, key) in groups { groupMap[type] = key }
        var object: [String: Any] = [
            "distinct_id": distinctId,
            "anon_id": anonId,
            "session_id": sessionId,
            "groups": groupMap,
            "breadcrumbs": breadcrumbsJson,
            "release": release,
            "dist": dist,
            "environment": environment,
            "service_name": serviceName,
            "service_version": serviceVersion,
            "device_model_identifier": deviceModelIdentifier,
            "device_model_name": deviceModelName,
            "os_name": osName,
            "os_version": osVersion,
            "app_version": appVersion,
            "app_build": appBuild,
            "distro_name": distroName,
            "distro_version": distroVersion,
        ]
        if let sessionStartMs { object["session_start"] = Int(sessionStartMs) }
        if let sessionLastMs { object["session_last"] = Int(sessionLastMs) }
        if let user {
            var userObject: [String: Any] = [:]
            if let value = user.id { userObject["id"] = value }
            if let value = user.email { userObject["email"] = value }
            if let value = user.username { userObject["username"] = value }
            if let value = user.ipAddress { userObject["ip_address"] = value }
            if let value = user.segment { userObject["segment"] = value }
            object["user"] = userObject
        }
        return object
    }

    static func fromJsonObject(_ object: [String: Any]) -> CrashContext? {
        guard let distinctId = object["distinct_id"] as? String else { return nil }
        var user: AnecticoUser?
        if let userObject = object["user"] as? [String: Any] {
            user = AnecticoUser(
                id: userObject["id"] as? String,
                email: userObject["email"] as? String,
                username: userObject["username"] as? String,
                ipAddress: userObject["ip_address"] as? String,
                segment: userObject["segment"] as? String
            )
        }
        var groups: [(String, String)] = []
        if let groupMap = object["groups"] as? [String: String] {
            groups = groupMap.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        }
        return CrashContext(
            distinctId: distinctId,
            anonId: object["anon_id"] as? String ?? "",
            sessionId: object["session_id"] as? String ?? "",
            sessionStartMs: (object["session_start"] as? NSNumber)?.int64Value,
            sessionLastMs: (object["session_last"] as? NSNumber)?.int64Value,
            groups: groups,
            user: user,
            breadcrumbsJson: object["breadcrumbs"] as? String ?? "[]",
            release: object["release"] as? String ?? "",
            dist: object["dist"] as? String ?? "",
            environment: object["environment"] as? String ?? "",
            serviceName: object["service_name"] as? String ?? "",
            serviceVersion: object["service_version"] as? String ?? "",
            deviceModelIdentifier: object["device_model_identifier"] as? String ?? "",
            deviceModelName: object["device_model_name"] as? String ?? "",
            osName: object["os_name"] as? String ?? "",
            osVersion: object["os_version"] as? String ?? "",
            appVersion: object["app_version"] as? String ?? "",
            appBuild: object["app_build"] as? String ?? "",
            distroName: object["distro_name"] as? String ?? "",
            distroVersion: object["distro_version"] as? String ?? ""
        )
    }
}

final class CrashContextWriter {
    private let fileURL: URL
    private let tmpURL: URL
    private let queue: DispatchQueue
    private let snapshotProvider: () -> CrashContext
    private let fileManager: FileManager
    private let debounceMs: Int

    private let lock = NSLock()
    private var scheduled = false
    private var enabled: Bool

    init(
        fileURL: URL,
        queue: DispatchQueue,
        fileManager: FileManager = .default,
        debounceMs: Int = 1000,
        initiallyEnabled: Bool = true,
        snapshotProvider: @escaping () -> CrashContext
    ) {
        self.fileURL = fileURL
        tmpURL = fileURL.appendingPathExtension("tmp")
        self.queue = queue
        self.fileManager = fileManager
        self.debounceMs = debounceMs
        self.snapshotProvider = snapshotProvider
        enabled = initiallyEnabled
    }

    func enable() {
        lock.lock()
        enabled = true
        lock.unlock()
    }

    func freeze() {
        lock.lock()
        enabled = false
        lock.unlock()
    }

    func scheduleSnapshot() {
        lock.lock()
        if !enabled || scheduled {
            lock.unlock()
            return
        }
        scheduled = true
        lock.unlock()
        queue.asyncAfter(deadline: .now() + .milliseconds(debounceMs)) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.scheduled = false
            self.lock.unlock()
            self.writeNow()
        }
    }

    func writeNow() {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        let context = snapshotProvider()
        guard let json = Json.string(context.toJsonObject()) else { return }
        do {
            try fileManager.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try json.write(to: tmpURL, atomically: false, encoding: .utf8)
            if fileManager.fileExists(atPath: fileURL.path) {
                _ = try fileManager.replaceItemAt(fileURL, withItemAt: tmpURL)
            } else {
                try fileManager.moveItem(at: tmpURL, to: fileURL)
            }
        } catch {
            AnecticoLog.d("crash-context write failed: \(error.localizedDescription)")
        }
    }
}
