import Foundation

final class AnalyticsEventStore {
    private let fileURL: URL
    private let recipient: String?
    private(set) var recoveredRetryPrefixCount = 0
    private(set) var persistenceAvailable = true

    init(fileURL: URL, recipient: String? = nil) {
        self.fileURL = fileURL
        self.recipient = recipient
        guard let recipient else { return }
        let pin = fileURL.appendingPathExtension("recipient")
        let expected = Data(("anectico-capture-recipient-v1:" + recipient + "\n").utf8)
        do {
            if try Data(contentsOf: pin) == expected { return }
        } catch {
            if !Self.isMissing(error) {
                persistenceAvailable = false
                AnecticoLog.w("capture queue recipient pin is unreadable; persistence is off for this process")
                return
            }
        }
        do {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
                AnecticoLog.w("discarded capture queue with a different or missing recipient pin")
            }
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try expected.write(to: pin, options: .atomic)
        } catch { AnecticoLog.w("could not bind capture queue recipient") }
    }

    private var recipientMatches: Bool {
        guard let recipient else { return true }
        return (try? Data(contentsOf: fileURL.appendingPathExtension("recipient")))
            == Data(("anectico-capture-recipient-v1:" + recipient + "\n").utf8)
    }

    private var withdrawalURL: URL { fileURL.appendingPathExtension("disabled") }

    var isDisabled: Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: withdrawalURL.path)
            return true
        } catch {
            return !Self.isMissing(error)
        }
    }

    func disable() -> Bool {
        var marked = false
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("disabled\n".utf8).write(to: withdrawalURL, options: .atomic)
            marked = true
        } catch {
        }
        let cleared = remove(fileURL)
        return marked && cleared
    }

    func prepareForRenewedConsent() -> Bool {
        guard remove(fileURL) else { return false }
        return remove(withdrawalURL)
    }

    private func remove(_ url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch { return Self.isMissing(error) }
    }

    private static func isMissing(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)
    }

    func load(maxEvents: Int) -> [[String: Any]] {
        guard persistenceAvailable, !isDisabled, recipientMatches else { return [] }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            if !Self.isMissing(error) {
                persistenceAvailable = false
                AnecticoLog.w("capture queue is unreadable; persistence is off for this process")
            }
            return []
        }
        let records = data.split(separator: 0x0A).compactMap { line -> [String: Any]? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) else { return nil }
            return object as? [String: Any]
        }
        recoveredRetryPrefixCount = 0
        let events = records.filter { record in
            if ApplicationWire.integer(record["anectico_capture_queue"]) == 1 {
                if let count = ApplicationWire.integer(record["retry_prefix_count"]), (0...100).contains(count) {
                    recoveredRetryPrefixCount = Int(count)
                }
                return false
            }
            return true
        }
        let discarded = max(0, events.count - maxEvents)
        recoveredRetryPrefixCount = max(0, recoveredRetryPrefixCount - discarded)
        return Array(events.suffix(maxEvents))
    }

    func save(_ events: [[String: Any]], retryPrefixCount: Int = 0) {
        guard persistenceAvailable, !isDisabled, recipientMatches else { return }
        do {
            if events.isEmpty {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }
            let records: [[String: Any]] =
                [["anectico_capture_queue": 1, "retry_prefix_count": retryPrefixCount]] + events
            let lines = try records.map { event -> String in
                let data = try JSONSerialization.data(withJSONObject: event)
                guard let line = String(data: data, encoding: .utf8) else { throw StoreError.encoding }
                return line
            }
            let data = Data((lines.joined(separator: "\n") + "\n").utf8)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            AnecticoLog.w("failed to persist capture queue")
        }
    }

    func append(_ event: [String: Any]) {
        guard persistenceAvailable, !isDisabled, recipientMatches else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: event)
            guard var line = String(data: data, encoding: .utf8) else { throw StoreError.encoding }
            line += "\n"
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                _ = FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            AnecticoLog.w("failed to append to persisted capture queue")
        }
    }

    private enum StoreError: Error {
        case encoding
    }
}
