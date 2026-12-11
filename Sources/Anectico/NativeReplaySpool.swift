import Foundation

struct NativeReplayChunkSummary: Codable, Equatable {
    let eventCount: Int, frameCount: Int
    let labels: [NativeReplayLabel]
    init(eventCount: Int, frameCount: Int, labels: [NativeReplayLabel]) {
        self.eventCount = eventCount; self.frameCount = frameCount; self.labels = labels
    }
    init(_ events: [NativeReplayEvent]) {
        eventCount = events.count; frameCount = events.filter(\.isFrame).count; labels = events.compactMap(\.label)
    }
}

final class NativeReplayChunk: Codable {
    let id: String
    let recipient: String
    let admittedAt: Int64
    fileprivate(set) var header: Data
    fileprivate(set) var events: Data
    var summary: NativeReplayChunkSummary? = nil
    var headerRecord: NativeReplayChunkHeader? = nil
    private enum CodingKeys: String, CodingKey { case id, recipient, admittedAt, header, events, summary }
    init(
        id: String, recipient: String, admittedAt: Int64, header: Data, events: Data,
        summary: NativeReplayChunkSummary? = nil, headerRecord: NativeReplayChunkHeader? = nil
    ) {
        self.id = id; self.recipient = recipient; self.admittedAt = admittedAt
        self.header = header; self.events = events; self.summary = summary; self.headerRecord = headerRecord
    }

    var body: Data {
        var result = header; result.removeLast(); result.append(Data(",\"events\":".utf8))
        result.append(events); result.append(125); return result
    }
    var metadata: [String: Any] { (try? JSONSerialization.jsonObject(with: header) as? [String: Any]) ?? [:] }
    func binding(projectID: String) throws -> NativeReplayReceiptBinding {
        let m = metadata
        guard let session = m["session_id"] as? String, NativeReplayDocument.uuid(session),
            let index = ApplicationWire.integer(m["chunk_index"]), (0...999).contains(index)
        else { throw NativeReplayValidation.invalid }
        return try NativeReplayReceiptBinding(
            projectID: projectID, sessionID: session, chunkIndex: Int(index), events: events, summary: summary)
    }
}

final class NativeReplaySpool {
    private let directory: URL
    private let manager: FileManager
    private let encodeChunk: ((NativeReplayChunk) throws -> Data)?
    private let storageEncoder = NativeReplayCanonicalEncoder()
    private(set) var items: [NativeReplayChunk] = []
    private(set) var bytes = 0
    private(set) var available = true
    private(set) var hadUnverifiableRecovery = false
    private var sizes: [String: Int] = [:]
    private struct Open { var chunk: NativeReplayChunk; let started: Int64;  }
    private var open: Open?
    private var marker: URL { directory.appendingPathComponent("open.marker") }
    var hasOpenChunk: Bool { open != nil }
    var openDeadline: Int64? { open.map { $0.started + 2000 } }
    var openID: String? { open?.chunk.id }
    var durableItems: [NativeReplayChunk] { items.filter { $0.id != open?.chunk.id } }
    init(
        directory: URL, limits: NativeReplayLimits = .hard, manager: FileManager = .default,
        encodeChunk: ((NativeReplayChunk) throws -> Data)? = nil
    ) {
        self.directory = directory; self.manager = manager; self.encodeChunk = encodeChunk
        do {
            try prepareDirectory()
            guard
                let enumerator = manager.enumerator(
                    at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                    options: [.skipsSubdirectoryDescendants])
            else {
                throw NativeReplayValidation.invalid
            }
            while let file = enumerator.nextObject() as? URL {
                if file.lastPathComponent == "open.marker" {
                    hadUnverifiableRecovery = true; try manager.removeItem(at: file); continue
                }
                guard items.count < limits.spoolChunks, file.pathExtension == "nr1",
                    NativeReplayDocument.uuid(file.deletingPathExtension().lastPathComponent)
                else { throw NativeReplayValidation.invalid }
                let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values.isRegularFile == true, let count = values.fileSize, count > 0,
                    count <= limits.spoolBytes - bytes
                else { throw NativeReplayValidation.invalid }
                let data = try Data(contentsOf: file)
                guard data.count == count else { throw NativeReplayValidation.invalid }
                let item = try JSONDecoder().decode(NativeReplayChunk.self, from: data)
                guard item.id == file.deletingPathExtension().lastPathComponent, item.header.count <= 4096,
                    item.events.count <= 262_144
                else { throw NativeReplayValidation.invalid }
                let recovered = try NativeReplayDocument.records(item.events)
                let encoded = NativeReplayCanonicalEncoder().encode(recovered)
                guard encoded.eventBytes.allSatisfy({ $0 <= 65_536 }),
                    item.summary == nil || item.summary == NativeReplayChunkSummary(recovered)
                else {
                    throw NativeReplayValidation.invalid
                }
                items.append(item); sizes[item.id] = count; bytes += count
            }
            items.sort {
                if $0.admittedAt != $1.admittedAt { return $0.admittedAt < $1.admittedAt }
                if $0.metadata["session_id"] as? String == $1.metadata["session_id"] as? String {
                    return ($0.metadata["chunk_index"] as? Int ?? 0) < ($1.metadata["chunk_index"] as? Int ?? 0)
                }
                return ($0.metadata["origin_ms"] as? Int64 ?? 0) < ($1.metadata["origin_ms"] as? Int64 ?? 0)
            }
        } catch { hadUnverifiableRecovery = true; available = false; _ = purge() }
    }
    private func prepareDirectory() throws {
        try manager.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #if !os(Linux)
        var directory = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        #endif
    }
    func hasCapacity(limits: NativeReplayLimits, reservation: Int = 0) -> Bool {
        available && items.count < limits.spoolChunks && reservation <= limits.spoolBytes - bytes
    }
    @discardableResult
    func append(
        _ item: NativeReplayChunk, limits: NativeReplayLimits, coalescing: Bool = false, now: Int64 = 0
    ) throws -> Bool {
        guard available else { throw NativeReplayValidation.invalid }
        try persistIfDue(now: now, limits: limits)
        if coalescing, let existing = open, let plan = try mergePlan(existing.chunk, item, limits: limits) {
            let current = existing.chunk
            let count = encodedReservation(
                current,
                eventsCount: current.events.count + item.events.count - 1,
                headerCount: plan.header.count, summary: plan.summary)
            let oldSize = sizes[current.id] ?? 0
            guard count - oldSize <= limits.spoolBytes - bytes else {
                throw NativeReplayValidation.limit(.spoolLimit)
            }
            current.events.removeLast(); current.events.append(44); current.events.append(item.events.dropFirst())
            current.header = plan.header; current.summary = plan.summary; current.headerRecord = plan.record
            sizes[current.id] = count; bytes += count - oldSize
            if plan.summary.frameCount >= 8 || plan.summary.eventCount >= 64 {
                try persistOpen(limits: limits)
            }
            return false
        }
        try persistOpen(limits: limits)
        let data = coalescing ? Data() : try encode(item)
        let count = coalescing ? encodedReservation(item) : data.count
        guard hasCapacity(limits: limits, reservation: count + (coalescing ? 1 : 0)) else {
            throw NativeReplayValidation.limit(.spoolLimit)
        }
        do {
            if coalescing {
                try write(Data([1]), to: marker)
                item.events.reserveCapacity(
                    min(limits.chunkBytes, max(min(65_536, limits.chunkBytes), item.events.count * 4)))
                open = Open(chunk: item, started: now)
            } else {
                try write(data, to: directory.appendingPathComponent(item.id + ".nr1"))
            }
            sizes[item.id] = count; bytes += count + (coalescing ? 1 : 0); items.append(item)
            if coalescing, (item.summary?.frameCount ?? 0) >= 8 || (item.summary?.eventCount ?? 0) >= 64 {
                try persistOpen(limits: limits)
            }
            return true
        } catch { available = false; throw error }
    }
    private func encode(_ item: NativeReplayChunk) throws -> Data {
        if let encodeChunk { return try encodeChunk(item) }
        return storageEncoder.encodeStorage(item)
    }
    private func encodedReservation(
        _ item: NativeReplayChunk, eventsCount: Int? = nil,
        headerCount: Int? = nil, summary: NativeReplayChunkSummary? = nil
    ) -> Int {
        var labelBytes = 0
        for label in (summary ?? item.summary)?.labels ?? [] {
            labelBytes += 48 + 6 * (label.key.utf8.count + label.text.utf8.count)
        }
        let eventBase64 = ((eventsCount ?? item.events.count) + 2) / 3
        let headerBase64 = ((headerCount ?? item.header.count) + 2) / 3
        return 4096 + 8 * (eventBase64 + headerBase64)
            + 6 * (item.id.utf8.count + item.recipient.utf8.count) + labelBytes
    }
    private struct MergePlan {
        let header: Data, summary: NativeReplayChunkSummary
        let record: NativeReplayChunkHeader?
    }
    private func mergePlan(
        _ first: NativeReplayChunk, _ next: NativeReplayChunk, limits: NativeReplayLimits
    ) throws -> MergePlan? {
        guard first.recipient == next.recipient, let a = first.summary, let b = next.summary,
            a.eventCount + b.eventCount <= 64, a.frameCount + b.frameCount <= 8,
            first.events.count + next.events.count - 1 <= min(limits.chunkBytes, 262_144)
        else { return nil }
        let encodedHeader: Data, record: NativeReplayChunkHeader?
        if let x = first.headerRecord, let y = next.headerRecord {
            guard x.sessionID == y.sessionID, x.owner == y.owner, x.revision == y.revision,
                x.adapter == y.adapter, x.source == y.source, x.origin == y.origin
            else { return nil }
            let merged = NativeReplayChunkHeader(
                sessionID: x.sessionID, owner: x.owner, index: x.index,
                origin: x.origin, start: x.start, end: y.end,
                adapter: x.adapter, source: x.source, revision: x.revision)
            encodedHeader = storageEncoder.encodeHeader(merged); record = merged
        } else {
            var header = first.metadata
            let other = next.metadata
            for key in ["session_id", "distinct_id", "settings_revision", "adapter_id", "source_mode", "origin_ms"] {
                guard String(describing: header[key]) == String(describing: other[key]) else { return nil }
            }
            header["end_ms"] = other["end_ms"]
            encodedHeader = try ApplicationWire.encode(header); record = nil
        }
        return MergePlan(
            header: encodedHeader,
            summary: NativeReplayChunkSummary(
                eventCount: a.eventCount + b.eventCount,
                frameCount: a.frameCount + b.frameCount, labels: a.labels + b.labels), record: record)
    }
    private func write(_ data: Data, to file: URL) throws {
        #if os(Linux)
        try data.write(to: file, options: [.atomic])
        #else
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        #endif
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    func persistIfDue(now: Int64, limits: NativeReplayLimits) throws {
        if let deadline = openDeadline, now >= deadline { try persistOpen(limits: limits) }
    }
    func persistOpen(limits: NativeReplayLimits) throws {
        guard let pending = open else { return }
        guard available, pending.chunk.events.count <= limits.chunkBytes, bytes <= limits.spoolBytes else {
            throw NativeReplayValidation.limit(.spoolLimit)
        }
        do {
            let reserved = sizes[pending.chunk.id] ?? 0
            let file = directory.appendingPathComponent(pending.chunk.id + ".nr1")
            let count: Int
            if let encodeChunk {
                let data = try encodeChunk(pending.chunk)
                guard data.count <= reserved else { throw NativeReplayValidation.limit(.spoolLimit) }
                try write(data, to: file); count = data.count
            } else {
                count = try NativeReplayStorageWriter(encoder: storageEncoder).write(
                    pending.chunk, to: file, maximumBytes: reserved, manager: manager)
            }
            try manager.removeItem(at: marker)
            sizes[pending.chunk.id] = count; bytes += count - reserved - 1
            open = nil
        } catch { available = false; throw error }
    }
    func remove(_ item: NativeReplayChunk) -> Bool {
        guard open?.chunk.id != item.id, items.contains(where: { $0.id == item.id }) else { return false }
        do {
            try manager.removeItem(at: directory.appendingPathComponent(item.id + ".nr1"))
            bytes -= sizes.removeValue(forKey: item.id) ?? 0; items.removeAll { $0.id == item.id }; return true
        } catch { available = false; return false }
    }
    @discardableResult
    func purge() -> Bool {
        storageEncoder.reset()
        do {
            if manager.fileExists(atPath: directory.path) { try manager.removeItem(at: directory) }
            items.removeAll(); open = nil; sizes.removeAll(); bytes = 0
            try prepareDirectory(); available = true; return true
        } catch { items.removeAll(); open = nil; sizes.removeAll(); bytes = 0; available = false; return false }
    }
}
