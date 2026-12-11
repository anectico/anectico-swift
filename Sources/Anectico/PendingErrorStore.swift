import Foundation

final class PendingErrorStore {
    static let staleTmpMs: Int64 = 60000
    static let defaultMaxFiles = 100
    static let defaultMaxAgeMs: Int64 = 7 * 24 * 60 * 60 * 1000
    static let maxPayloadBytes = 4 * 1024 * 1024
    private static let fileSuffix = "json"
    private static let tmpSuffix = "tmp"
    private static let sendingSuffix = "sending"

    private let dir: URL
    private let fileManager: FileManager
    private let maxFiles: Int
    private let maxAgeMs: Int64
    private let outcomes: OtlpDeliveryOutcomes
    private let lock = NSLock()
    private var reported = Set<String>()
    private var active: [String: Int] = [:]
    private let drainLock = NSLock()

    init(
        dir: URL,
        fileManager: FileManager = .default,
        maxFiles: Int = PendingErrorStore.defaultMaxFiles,
        maxAgeMs: Int64 = PendingErrorStore.defaultMaxAgeMs,
        outcomes: OtlpDeliveryOutcomes = OtlpDeliveryOutcomes()
    ) {
        self.dir = dir
        self.fileManager = fileManager
        self.maxFiles = max(1, maxFiles)
        self.maxAgeMs = max(0, maxAgeMs)
        self.outcomes = outcomes
    }

    func size() -> Int {
        lock.lock(); defer { lock.unlock() }
        do {
            var count = active.values.reduce(0, +)
            for file in try files() where file.pathExtension == Self.fileSuffix {
                guard let json = read(file), let records = otlpSpanCount(json) else {
                    outcomes.uncertain("pending_error_unreadable")
                    continue
                }
                count += records
            }
            return count
        } catch {
            outcomes.unavailable("pending_error_listing_failed")
            return 0
        }
    }

    @discardableResult
    func save(_ json: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        do {
            guard json.utf8.count <= Self.maxPayloadBytes else { return false }
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            _ = try prune(files(), reservedSlots: 1)
            let tmp = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(Self.tmpSuffix)
            try json.write(to: tmp, atomically: false, encoding: .utf8)
            let target = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(Self.fileSuffix)
            try fileManager.moveItem(at: tmp, to: target)
            return true
        } catch {
            outcomes.unavailable("pending_error_write_failed")
            AnecticoLog.d("pending-error save failed: \(error.localizedDescription)")
            return false
        }
    }

    func drain(_ transport: Transport) {
        guard drainLock.try() else { return }
        defer { drainLock.unlock() }
        do {
            let ready: [URL] = try withMutationLock {
                let listed = try files()
                outcomes.unavailable(nil)
                sweep(listed)
                return try prune(listed)
            }
            for file in ready {
                guard let claimed = withMutationLock({ claim(file) }) else { continue }
                let result = transport.sendOtlp(claimed.json)
                try withMutationLock { try settle(claimed, result: result) }
            }
        } catch {
            outcomes.unavailable("pending_error_listing_failed")
        }
    }

    private func withMutationLock<T>(_ action: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try action()
    }

    private struct Claim {
        let ready: URL
        let sending: URL
        let json: String
    }

    private func claim(_ file: URL) -> Claim? {
        guard fileManager.fileExists(atPath: file.path) else { return nil }
        guard let json = read(file), !json.isEmpty, let count = otlpSpanCount(json) else {
            _ = discard(file, reason: "pending_error_unreadable")
            return nil
        }
        let sending = file.deletingPathExtension().appendingPathExtension(Self.sendingSuffix)
        do { try fileManager.moveItem(at: file, to: sending) } catch {
            outcomes.unavailable("pending_error_claim_failed")
            return nil
        }
        active[sending.lastPathComponent] = count
        return Claim(ready: file, sending: sending, json: json)
    }

    private func settle(_ claim: Claim, result: TransportResult) throws {
        defer { active.removeValue(forKey: claim.sending.lastPathComponent) }
        switch result {
        case .retryable:
            do { try fileManager.moveItem(at: claim.sending, to: claim.ready) } catch {
                outcomes.unavailable("pending_error_retry_restore_failed")
                return
            }
            _ = try prune(files())
        case .success, .partialSuccess, .unknown, .dropped:
            reported.insert(claim.sending.lastPathComponent)
            cleanup(claim.sending)
        }
    }

    private func cleanup(_ file: URL) {
        do {
            if fileManager.fileExists(atPath: file.path) { try fileManager.removeItem(at: file) }
            reported.remove(file.lastPathComponent)
        } catch { outcomes.unavailable("pending_error_cleanup_failed") }
    }

    private func files() throws -> [URL] {
        guard fileManager.fileExists(atPath: dir.path) else { return [] }
        return try fileManager.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
    }

    private func read(_ file: URL) -> String? {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            size <= Self.maxPayloadBytes
        else { return nil }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    private func modified(_ file: URL) -> Date {
        (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func sweep(_ files: [URL]) {
        reported.formIntersection(Set(files.map(\.lastPathComponent)))
        let cutoff = Date(timeIntervalSinceNow: -Double(Self.staleTmpMs) / 1000)
        for file in files {
            if file.pathExtension == Self.tmpSuffix && modified(file) < cutoff {
                try? fileManager.removeItem(at: file)
            }
            guard file.pathExtension == Self.sendingSuffix, active[file.lastPathComponent] == nil else { continue }
            if reported.insert(file.lastPathComponent).inserted {
                if let json = read(file), let count = otlpSpanCount(json) {
                    outcomes.record(.unknown(reason: "pending_error_interrupted_send"), count: count)
                }
                outcomes.uncertain("pending_error_interrupted_send")
            }
            cleanup(file)
        }
    }

    private func prune(_ files: [URL], reservedSlots: Int = 0) throws -> [URL] {
        let cutoff = Date(timeIntervalSinceNow: -Double(maxAgeMs) / 1000)
        var ready = files.filter { $0.pathExtension == Self.fileSuffix }.sorted { modified($0) < modified($1) }
        for file in ready.filter({ modified($0) < cutoff }) {
            guard discard(file, reason: "pending_error_expired") else { throw CocoaError(.fileWriteUnknown) }
            ready.removeAll { $0 == file }
        }
        let allowed = max(0, maxFiles - reservedSlots)
        for file in ready.prefix(max(0, ready.count - allowed)) {
            guard discard(file, reason: "pending_error_overflow") else { throw CocoaError(.fileWriteUnknown) }
            ready.removeAll { $0 == file }
        }
        return ready
    }

    private func discard(_ file: URL, reason: String) -> Bool {
        let count = read(file).flatMap(otlpSpanCount)
        let retired = file.deletingPathExtension().appendingPathExtension(Self.sendingSuffix)
        do { try fileManager.moveItem(at: file, to: retired) } catch {
            outcomes.unavailable("pending_error_claim_failed")
            return false
        }
        reported.insert(retired.lastPathComponent)
        if let count { outcomes.reject(reason, count: count) } else { outcomes.uncertain("pending_error_unreadable") }
        cleanup(retired)
        return true
    }
}
