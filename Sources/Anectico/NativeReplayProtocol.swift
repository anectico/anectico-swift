import Foundation

@_spi(Experimental) public enum NativeReplaySourceMode: String {
    case nativeHierarchy = "native_hierarchy", externalStructural = "external_structural"
}
@_spi(Experimental) public enum NativeReplayAdapter: String, CaseIterable {
    case uikit, androidView = "android_view", swiftui, compose, reactNative = "react_native", flutter
}
@_spi(Experimental) public enum NativeReplayGapReason: String, CaseIterable {
    case unsupportedUI = "unsupported_ui", paused, droppedFrames = "dropped_frames", nodeLimit = "node_limit"
    case depthLimit = "depth_limit", rateLimit = "rate_limit", byteLimit = "byte_limit", spoolLimit = "spool_limit"
}
@_spi(Experimental) public enum NativeReplayRefusal: String {
    case disabled, noOwner = "no_owner", noConsent = "no_consent", policyUnavailable = "policy_unavailable"
    case policyExpired = "policy_expired", wrongSource = "wrong_source", staleContext = "stale_context"
    case outOfOrder = "out_of_order", invalidStructure = "invalid_structure", limit, spoolUnavailable =
        "spool_unavailable"
}
@_spi(Experimental) public enum NativeReplaySubmission: Equatable {
    case admitted(firstOrdinal: Int, lastOrdinal: Int, eventCount: Int, frameCount: Int)
    case refused(NativeReplayRefusal), cancelled, unchanged
}
@_spi(Experimental) public struct NativeReplayCaptureContext: Equatable {
    public let token: String
    public let remainingLifetimeMs: Int64
    public let recordingID: String
    public let elapsedMs: Int64
    public let nextSourceSequence: UInt32
    public var monotonicNow: Int64 = 0, nextAdmissionAt: Int64 = 0
    public var authorityEpoch: UInt64 = 0
}
@_spi(Experimental) public enum NativeReplayContextResult: Equatable {
    case context(NativeReplayCaptureContext), refused(NativeReplayRefusal)
}

@_spi(Experimental) public struct NativeReplayLimits: Equatable {
    public var framesPerSecond = 2
    public var eventsPerSecond = 20
    public var nodesPerFrame = 256
    public var nodeDepth = 32
    public var eventBytes = 65_536
    public var chunkBytes = 262_144
    public var spoolBytes = 2_097_152
    public var spoolChunks = 8
    public var spoolAgeMs = 60_000
    public init() {}
    public static var hard: Self { Self() }
    var wire: [String: Any] {
        [
            "frames_per_second": framesPerSecond, "events_per_second": eventsPerSecond,
            "nodes_per_frame": nodesPerFrame, "node_depth": nodeDepth, "event_bytes": eventBytes,
            "chunk_bytes": chunkBytes, "spool_bytes": spoolBytes, "spool_chunks": spoolChunks,
            "spool_age_ms": spoolAgeMs,
        ]
    }
    init(wire: [String: Any]) throws {
        let hard = Self.hard.wire
        guard Set(wire.keys) == Set(hard.keys) else { throw NativeReplayValidation.invalid }
        for (key, maximum) in hard {
            guard let value = ApplicationWire.integer(wire[key]), value >= 0, value <= Int64(maximum as! Int) else {
                throw NativeReplayValidation.invalid
            }
        }
        framesPerSecond = wire["frames_per_second"] as! Int; eventsPerSecond = wire["events_per_second"] as! Int
        nodesPerFrame = wire["nodes_per_frame"] as! Int; nodeDepth = wire["node_depth"] as! Int
        eventBytes = wire["event_bytes"] as! Int; chunkBytes = wire["chunk_bytes"] as! Int
        spoolBytes = wire["spool_bytes"] as! Int; spoolChunks = wire["spool_chunks"] as! Int
        spoolAgeMs = wire["spool_age_ms"] as! Int
    }
    func validated() throws -> Self { try Self(wire: wire) }
    func narrowed(by other: Self) -> Self {
        var result = self
        result.framesPerSecond = min(framesPerSecond, other.framesPerSecond)
        result.eventsPerSecond = min(eventsPerSecond, other.eventsPerSecond)
        result.nodesPerFrame = min(nodesPerFrame, other.nodesPerFrame)
        result.nodeDepth = min(nodeDepth, other.nodeDepth)
        result.eventBytes = min(eventBytes, other.eventBytes)
        result.chunkBytes = min(chunkBytes, other.chunkBytes)
        result.spoolBytes = min(spoolBytes, other.spoolBytes)
        result.spoolChunks = min(spoolChunks, other.spoolChunks)
        result.spoolAgeMs = min(spoolAgeMs, other.spoolAgeMs)
        return result
    }
    var permitsWork: Bool {
        framesPerSecond > 0 && eventsPerSecond > 0 && nodesPerFrame > 0 && nodeDepth > 0 && eventBytes > 0
            && chunkBytes > 0 && spoolBytes > 0 && spoolChunks > 0 && spoolAgeMs > 0
    }

}

enum NativeReplayValidation: Error { case invalid, limit(NativeReplayGapReason), cancelled }

enum NativeReplayJSON {
    static func decode(
        _ data: Data, maxBytes: Int, maxString: Int = 64, rootArray: Int = 64,
        cancelled: @escaping () -> Bool = { false }
    ) throws -> Any {
        guard data.count <= maxBytes else { throw NativeReplayValidation.limit(.byteLimit) }
        guard String(data: data, encoding: .utf8) != nil else { throw NativeReplayValidation.invalid }
        var scan = Scanner(bytes: Array(data), maxString: maxString, rootArray: rootArray, cancelled: cancelled)
        try scan.value(depth: 0, key: ""); scan.space()
        guard scan.index == data.count else { throw NativeReplayValidation.invalid }
        return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
    private struct Scanner {
        let bytes: [UInt8], maxString: Int, rootArray: Int
        let cancelled: () -> Bool
        var index = 0
        mutating func space() { while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 } }
        mutating func take(_ byte: UInt8) throws {
            space(); guard index < bytes.count, bytes[index] == byte else { throw NativeReplayValidation.invalid };
            index += 1
        }
        mutating func string() throws -> String {
            space(); let start = index; try take(34)
            var escaped = false
            while index < bytes.count {
                let b = bytes[index]; index += 1
                guard index - start <= maxString * 6 + 2 else { throw NativeReplayValidation.invalid }
                if escaped { escaped = false; continue }
                if b == 92 { escaped = true; continue }
                if b == 34 {
                    guard
                        let value = try? JSONSerialization.jsonObject(
                            with: Data(bytes[start..<index]), options: [.fragmentsAllowed]) as? String,
                        value.utf8.count <= maxString
                    else { throw NativeReplayValidation.invalid }
                    return value
                }
                guard b >= 32 else { throw NativeReplayValidation.invalid }
            }
            throw NativeReplayValidation.invalid
        }
        mutating func value(depth: Int, key: String) throws {
            if cancelled() { throw NativeReplayValidation.cancelled }
            space(); guard depth <= 16, index < bytes.count else { throw NativeReplayValidation.invalid }
            switch bytes[index] {
            case 123:
                index += 1; space(); var keys = Set<String>()
                if index < bytes.count, bytes[index] == 125 { index += 1; return }
                while true {
                    guard keys.count < 32 else { throw NativeReplayValidation.invalid }
                    let name = try string()
                    guard keys.insert(name).inserted else { throw NativeReplayValidation.invalid }
                    try take(58); try value(depth: depth + 1, key: name); space()
                    if index < bytes.count, bytes[index] == 125 { index += 1; return }; try take(44)
                }
            case 91:
                index += 1; space(); var count = 0
                let maximum = key == "nodes" ? 256 : (depth == 0 ? rootArray : 256)
                if index < bytes.count, bytes[index] == 93 { index += 1; return }
                while true {
                    guard count < maximum else {
                        throw NativeReplayValidation.limit(key == "nodes" ? .nodeLimit : .byteLimit)
                    }
                    space(); let start = index
                    try value(depth: depth + 1, key: "")
                    if depth == 0, index - start > 65_536 { throw NativeReplayValidation.limit(.byteLimit) }
                    count += 1; space()
                    if index < bytes.count, bytes[index] == 93 { index += 1; return }; try take(44)
                }
            case 34: _ = try string()
            case 116, 102, 110:
                let word: [UInt8] =
                    bytes[index] == 116
                    ? Array("true".utf8) : bytes[index] == 102 ? Array("false".utf8) : Array("null".utf8)
                for b in word {
                    guard index < bytes.count, bytes[index] == b else { throw NativeReplayValidation.invalid };
                    index += 1
                }
            default:
                let start = index
                if bytes[index] == 45 { index += 1 }
                let digits = index
                while index < bytes.count, (48...57).contains(bytes[index]) { index += 1 }
                guard index > digits, index - start <= 20,
                    !(index - digits > 1 && bytes[digits] == 48),
                    !(digits > start && bytes[digits] == 48),
                    (Int64(String(bytes: bytes[start..<index], encoding: .utf8)!) != nil
                        || UInt64(String(bytes: bytes[start..<index], encoding: .utf8)!) != nil)
                else { throw NativeReplayValidation.invalid }
            }
        }
    }
}

enum NativeReplayDocument {
    static func token(_ value: String) -> Bool {
        let bytes = value.utf8
        guard (1...64).contains(bytes.count), let first = bytes.first, (97...122).contains(first) else { return false }
        return bytes.dropFirst().allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || [95, 46, 45].contains($0)
        }
    }
    static func uuid(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value && value != "00000000-0000-0000-0000-000000000000"
    }
    static func keys(_ object: [String: Any], _ required: [String], optional: [String] = []) throws {
        guard Set(required).isSubset(of: Set(object.keys)), Set(object.keys).isSubset(of: Set(required + optional))
        else {
            throw NativeReplayValidation.invalid
        }
    }
    static func int(_ object: [String: Any], _ key: String, _ range: ClosedRange<Int> = 0...600_000) throws -> Int {
        guard let value = ApplicationWire.integer(object[key]), value >= Int64(range.lowerBound),
            value <= Int64(range.upperBound)
        else {
            throw NativeReplayValidation.invalid
        }; return Int(value)
    }
    static func str(_ object: [String: Any], _ key: String) throws -> String {
        guard let v = object[key] as? String else { throw NativeReplayValidation.invalid }; return v
    }
    static func object(_ value: Any?) throws -> [String: Any] {
        guard let v = value as? [String: Any] else { throw NativeReplayValidation.invalid }; return v
    }
    static func decode(
        _ data: Data, candidates: Bool = false, cancelled: @escaping () -> Bool = { false }
    ) throws -> [[String: Any]] {
        guard
            let events = try NativeReplayJSON.decode(
                data, maxBytes: candidates ? 65_536 : 262_144,
                rootArray: candidates ? 16 : 64, cancelled: cancelled) as? [[String: Any]],
            !events.isEmpty
        else { throw NativeReplayValidation.invalid }
        for event in events { try validate(event, candidates: candidates) }
        guard events.filter({ $0["kind"] as? String == "frame" }).count <= (candidates ? 1 : 8) else {
            throw NativeReplayValidation.limit(.rateLimit)
        }
        return events
    }
    static func viewport(_ raw: Any?) throws -> (Int, Int) {
        let v = try object(raw); try keys(v, ["width", "height", "orientation"])
        let w = try int(v, "width", 1...32_768), h = try int(v, "height", 1...32_768)
        let orientation = try str(v, "orientation")
        guard (orientation == "portrait" && w <= h) || (orientation == "landscape" && h <= w) else {
            throw NativeReplayValidation.invalid
        }
        return (w, h)
    }
    static func validate(_ e: [String: Any], candidates: Bool) throws {
        let event = try record(e, candidates: candidates)
        guard NativeReplayCanonicalEncoder().encode([event]).eventBytes[0] <= 65_536 else {
            throw NativeReplayValidation.limit(.byteLimit)
        }
    }

}

struct NativeReplayStream {
    var eventCount = 0, frameCount = 0, decodedBytes = 0, lastTime = 0
    var screen: String?, viewport: (Int, Int)?, frameID: String?
    var nodes: [String: NativeReplayNodeRecord] = [:]
    var nodeHandles = Set<String>(), frameIDs = Set<String>()
    var eventTimes: [Int] = [], frameTimes: [Int] = []
    var inputEpisodes = Set<String>()

    mutating func admit(_ events: [[String: Any]], limits: NativeReplayLimits) throws {
        let records = try events.map { try NativeReplayDocument.record($0, candidates: false) }
        let encoded = NativeReplayCanonicalEncoder().encode(records)
        try admit(records, eventBytes: encoded.eventBytes, limits: limits)
    }
    mutating func admit(_ events: [NativeReplayEvent], eventBytes: [Int], limits: NativeReplayLimits) throws {
        guard eventCount + events.count <= 10_000 else { throw NativeReplayValidation.limit(.rateLimit) }
        guard events.count == eventBytes.count else { throw NativeReplayValidation.invalid }
        for (offset, e) in events.enumerated() {
            let at = e.at
            guard e.ordinal == eventCount + 1, (0...600_000).contains(at), at >= lastTime,
                eventCount != 0 || e.content.kind == "screen"
            else { throw NativeReplayValidation.invalid }
            eventTimes.removeAll { $0 <= at - 1000 }; frameTimes.removeAll { $0 <= at - 1000 }
            guard eventTimes.count < limits.eventsPerSecond else { throw NativeReplayValidation.limit(.rateLimit) }
            let encoded = eventBytes[offset]
            guard encoded <= min(65_536, limits.eventBytes) else { throw NativeReplayValidation.limit(.byteLimit) }
            switch e.content {
            case .screen(let name, let v):
                guard NativeReplayDocument.token(name), (1...32_768).contains(v.width), (1...32_768).contains(v.height)
                else { throw NativeReplayValidation.invalid }
                screen = name; viewport = (v.width, v.height); frameID = nil; nodes.removeAll();
                inputEpisodes.removeAll()
            case .viewport(let v):
                guard (1...32_768).contains(v.width), (1...32_768).contains(v.height) else {
                    throw NativeReplayValidation.invalid
                }
                viewport = (v.width, v.height); frameID = nil; nodes.removeAll(); inputEpisodes.removeAll()
            case .frame(let id, let raw):
                guard let (width, height) = viewport, screen != nil, !raw.isEmpty,
                    NativeReplayDocument.handle(id, prefix: 102), !frameIDs.contains(id),
                    frameIDs.max().map({ id > $0 }) ?? true
                else { throw NativeReplayValidation.invalid }
                guard raw.count <= limits.nodesPerFrame else { throw NativeReplayValidation.limit(.nodeLimit) }
                guard frameCount < 1200, frameTimes.count < limits.framesPerSecond else {
                    throw NativeReplayValidation.limit(.rateLimit)
                }
                var next: [String: NativeReplayNodeRecord] = [:], depths: [String: Int] = [:]
                next.reserveCapacity(raw.count); depths.reserveCapacity(raw.count)
                for (i, n) in raw.enumerated() {
                    guard next[n.id] == nil, NativeReplayDocument.handle(n.id, prefix: 110) else {
                        throw NativeReplayValidation.invalid
                    }
                    var depth = 1
                    if i == 0 {
                        guard n.parentID == nil, n.primitive == .container,
                            n.privacy == .structural || n.privacy == .masked
                        else { throw NativeReplayValidation.invalid }
                    } else {
                        guard let parentID = n.parentID, let parent = next[parentID],
                            parent.privacy != .blocked, parent.privacy != .unsupported,
                            parent.privacy != .masked || n.privacy != .structural
                        else { throw NativeReplayValidation.invalid }
                        depth = depths[parentID]! + 1
                    }
                    guard depth <= limits.nodeDepth else { throw NativeReplayValidation.limit(.depthLimit) }
                    guard (n.privacy != .blocked && n.privacy != .unsupported) || n.primitive == .placeholder else {
                        throw NativeReplayValidation.invalid
                    }
                    let r = n.rect
                    guard (0...32_768).contains(r.x), (0...32_768).contains(r.y),
                        (1...32_768).contains(r.width), (1...32_768).contains(r.height),
                        r.x + r.width <= width, r.y + r.height <= height,
                        i != 0 || (r.x == 0 && r.y == 0 && r.width == width && r.height == height)
                    else { throw NativeReplayValidation.invalid }
                    next[n.id] = n; depths[n.id] = depth; nodeHandles.insert(n.id)
                    guard nodeHandles.count <= 10_000 else { throw NativeReplayValidation.limit(.nodeLimit) }
                }
                frameID = id; nodes = next; frameIDs.insert(id); frameCount += 1; frameTimes.append(at)
            case .tap(let frame, let id, let label):
                guard let node = target(frame, id), label == nil || node.privacy == .structural else {
                    throw NativeReplayValidation.invalid
                }
            case .inputChange(let frame, let id):
                guard let node = target(frame, id), [.input, .toggle].contains(node.primitive),
                    !inputEpisodes.contains(id)
                else { throw NativeReplayValidation.invalid }
                inputEpisodes.insert(id)
            case .scroll(let frame, let id, let x, let y):
                guard target(frame, id)?.primitive == .scroll, (0...131_072).contains(x), (0...131_072).contains(y)
                else { throw NativeReplayValidation.invalid }
            case .gap(let gap):
                guard gap.from >= 0, gap.from <= at, gap.to == at, (0...10_000).contains(gap.events),
                    (0...1200).contains(gap.frames), gap.known || (gap.events == 0 && gap.frames == 0)
                else { throw NativeReplayValidation.invalid }
                frameID = nil; nodes.removeAll(); inputEpisodes.removeAll()
            }
            eventCount += 1; eventTimes.append(at); lastTime = at; decodedBytes += encoded + 1
            guard decodedBytes <= 32 * 1024 * 1024 else { throw NativeReplayValidation.limit(.byteLimit) }
        }
        decodedBytes += 1
        guard decodedBytes <= 32 * 1024 * 1024 else { throw NativeReplayValidation.limit(.byteLimit) }
    }
    private func target(_ frame: String, _ id: String) -> NativeReplayNodeRecord? {
        guard frameID == frame, let node = nodes[id], node.privacy != .blocked, node.privacy != .unsupported else {
            return nil
        }
        return node
    }
}

struct NativeReplayReceiptBinding {
    let projectID: String, sessionID: String, chunkIndex: Int, digest: String
    let decodedBytes: Int, eventCount: Int, frameCount: Int
    init(
        projectID: String, sessionID: String, chunkIndex: Int, events: Data, summary: NativeReplayChunkSummary? = nil
    ) throws {
        let summary = try summary ?? NativeReplayChunkSummary(NativeReplayDocument.records(events))
        self.projectID = projectID; self.sessionID = sessionID; self.chunkIndex = chunkIndex
        digest = NativeReplayReceiptDigest.hex(events); decodedBytes = events.count; eventCount = summary.eventCount
        frameCount = summary.frameCount
    }
    func matches(_ data: Data) -> Bool {
        guard let response = try? NativeReplayJSON.decode(data, maxBytes: 16_384, maxString: 200) as? [String: Any],
            let e = response["acknowledgement"] as? [String: Any]
        else {
            return false
        }
        return e["project_id"] as? String == projectID && e["session_id"] as? String == sessionID
            && ApplicationWire.integer(e["chunk_index"]) == Int64(chunkIndex)
            && e["format"] as? String == "native_structural"
            && ApplicationWire.integer(e["format_version"]) == 1 && e["events_sha256"] as? String == digest
            && ApplicationWire.integer(e["decoded_bytes"]) == Int64(decodedBytes)
            && ApplicationWire.integer(e["event_count"]) == Int64(eventCount)
            && ApplicationWire.integer(e["frame_count"]) == Int64(frameCount)
    }
}
