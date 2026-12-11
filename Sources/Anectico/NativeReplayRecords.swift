import Foundation

struct NativeReplayQuantizedRect: Equatable {
    let x: Int, y: Int, width: Int, height: Int
    var wire: [String: Any] { ["x": x, "y": y, "width": width, "height": height] }
}
struct NativeReplayNodeRecord: Equatable {
    let id: String, parentID: String?
    var primitive: NativeReplayPrimitive
    let rect: NativeReplayQuantizedRect
    var privacy: NativeReplayPrivacyState
    let key: String?
    var wire: [String: Any] {
        [
            "id": id, "parent_id": parentID as Any? ?? NSNull(), "primitive": primitive.rawValue,
            "privacy": privacy.rawValue, "rect": rect.wire,
        ]
    }
}
struct NativeReplayLabel: Equatable, Codable {
    let key: String, text: String
    var wire: [String: Any] { ["key": key, "text": text] }
}
struct NativeReplayGap {
    let reason: NativeReplayGapReason
    let from: Int, to: Int, events: Int, frames: Int
    let known: Bool, saturated: Bool
}
enum NativeReplayEventContent {
    case screen(String, NativeReplayViewport), viewport(NativeReplayViewport)
    case frame(String, [NativeReplayNodeRecord])
    case tap(String, String, NativeReplayLabel?), inputChange(String, String), scroll(String, String, Int, Int)
    case gap(NativeReplayGap)
    var kind: String {
        switch self {
        case .screen: return "screen"
        case .viewport: return "viewport"
        case .frame: return "frame"
        case .tap: return "tap"
        case .inputChange: return "input_change"
        case .scroll: return "scroll"
        case .gap: return "gap"
        }
    }
}
struct NativeReplayEvent {
    let at: Int
    var ordinal: Int?
    var content: NativeReplayEventContent
    var isRegionMarker: Bool {
        if case .gap(let gap) = content {
            return gap.reason == .unsupportedUI && gap.events == 0 && gap.frames == 0 && !gap.known && !gap.saturated
        }
        return false
    }
    var isFrame: Bool { if case .frame = content { return true }; return false }
    var label: NativeReplayLabel? { if case .tap(_, _, let label) = content { return label }; return nil }
    var wire: [String: Any] {
        var fields: [String: Any] = [
            "format": "native_structural", "format_version": 1,
            "kind": content.kind, "timestamp_ms": at,
        ]
        if let ordinal { fields["ordinal"] = ordinal }
        switch content {
        case .screen(let name, let viewport): fields["declared_screen"] = name; fields["viewport"] = viewport.wire
        case .viewport(let viewport): fields["viewport"] = viewport.wire
        case .frame(let id, let nodes): fields["frame_id"] = id; fields["nodes"] = nodes.map(\.wire)
        case .tap(let frame, let node, let label):
            fields["frame_id"] = frame; fields["node_id"] = node
            if let label { fields["declared_label"] = label.wire }
        case .inputChange(let frame, let node):
            fields["frame_id"] = frame; fields["node_id"] = node; fields["state"] = "changed_masked"
        case .scroll(let frame, let node, let x, let y):
            fields["frame_id"] = frame; fields["node_id"] = node; fields["x"] = x; fields["y"] = y
        case .gap(let gap):
            fields["reason"] = gap.reason.rawValue; fields["from_ms"] = gap.from; fields["to_ms"] = gap.to
            fields["lost_events"] = gap.events; fields["lost_frames"] = gap.frames
            fields["counts_known"] = gap.known; fields["counts_saturated"] = gap.saturated
        }
        return fields
    }
}
struct NativeReplayChunkHeader {
    let sessionID: String, owner: String
    let index: Int
    let origin: Int64, start: Int64, end: Int64
    let adapter: NativeReplayAdapter
    let source: NativeReplaySourceMode
    let revision: String
}
struct NativeReplayEncodedBatch {
    let data: Data
    let eventBytes: [Int]
}

enum NativeReplayHandleToken {
    static func node(_ value: Int) -> String { make(110, value) }
    static func frame(_ value: Int) -> String { make(102, value) }
    private static func make(_ prefix: UInt8, _ value: Int) -> String {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 17) { bytes in
            bytes[0] = prefix
            var remaining = UInt64(value)
            for index in stride(from: 16, through: 1, by: -1) {
                let digit = UInt8(remaining & 15)
                bytes[index] = digit < 10 ? digit + 48 : digit + 87
                remaining >>= 4
            }
            return String(decoding: UnsafeBufferPointer(start: bytes.baseAddress!, count: 17), as: UTF8.self)
        }
    }
}

final class NativeReplayCanonicalEncoder {
    private var buffer: [UInt8] = []
    private let base64Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    init() { buffer.reserveCapacity(65_536) }
    private func raw(_ value: String) { buffer.append(contentsOf: value.utf8) }
    private func integer(_ value: Int) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 21) { digits in
            var cursor = digits.count, remaining = value.magnitude
            repeat {
                cursor -= 1; digits[cursor] = UInt8(remaining % 10) + 48
                remaining /= 10
            } while remaining != 0
            if value < 0 { cursor -= 1; digits[cursor] = 45 }
            buffer.append(
                contentsOf: UnsafeBufferPointer(start: digits.baseAddress! + cursor, count: digits.count - cursor))
        }
    }
    private func bool(_ value: Bool) { raw(value ? "true" : "false") }
    private func string(_ value: String) {
        buffer.append(34)
        let copied = value.utf8.withContiguousStorageIfAvailable { bytes in
            var start = 0
            for index in bytes.indices where bytes[index] < 32 || bytes[index] == 34 || bytes[index] == 92 {
                if index > start {
                    buffer.append(
                        contentsOf: UnsafeBufferPointer(start: bytes.baseAddress! + start, count: index - start))
                }
                escaped(bytes[index]); start = index + 1
            }
            if bytes.count > start {
                buffer.append(
                    contentsOf: UnsafeBufferPointer(start: bytes.baseAddress! + start, count: bytes.count - start))
            }
            return true
        }
        if copied == nil { for byte in value.utf8 { escaped(byte) } }
        buffer.append(34)
    }
    private func escaped(_ byte: UInt8) {
        switch byte {
        case 34: raw("\\\"")
        case 92: raw("\\\\")
        case 8: raw("\\b")
        case 9: raw("\\t")
        case 10: raw("\\n")
        case 12: raw("\\f")
        case 13: raw("\\r")
        case 0..<32:
            raw("\\u00")
            let hex = Array("0123456789abcdef".utf8)
            buffer.append(hex[Int(byte >> 4)]); buffer.append(hex[Int(byte & 15)])
        default: buffer.append(byte)
        }
    }
    private func rect(_ r: NativeReplayQuantizedRect) {
        raw("{\"height\":"); integer(r.height); raw(",\"width\":"); integer(r.width)
        raw(",\"x\":"); integer(r.x); raw(",\"y\":"); integer(r.y); buffer.append(125)
    }
    private func viewport(_ v: NativeReplayViewport) {
        raw("{\"height\":"); integer(v.height); raw(",\"orientation\":")
        string(v.orientation.rawValue); raw(",\"width\":"); integer(v.width); buffer.append(125)
    }
    private func node(_ n: NativeReplayNodeRecord) {
        raw("{\"id\":"); string(n.id); raw(",\"parent_id\":")
        if let parent = n.parentID { string(parent) } else { raw("null") }
        raw(",\"primitive\":"); string(n.primitive.rawValue); raw(",\"privacy\":"); string(n.privacy.rawValue)
        raw(",\"rect\":"); rect(n.rect); buffer.append(125)
    }
    private func event(_ e: NativeReplayEvent) {
        buffer.append(123)
        if case .gap(let gap) = e.content {
            raw("\"counts_known\":"); bool(gap.known); raw(",\"counts_saturated\":"); bool(gap.saturated);
            buffer.append(44)
        }
        if case .tap(_, _, let label?) = e.content {
            raw("\"declared_label\":{\"key\":"); string(label.key); raw(",\"text\":"); string(label.text); raw("},")
        }
        if case .screen(let name, _) = e.content { raw("\"declared_screen\":"); string(name); buffer.append(44) }
        raw("\"format\":\"native_structural\",\"format_version\":1")
        switch e.content {
        case .frame(let id, _), .tap(let id, _, _), .inputChange(let id, _), .scroll(let id, _, _, _):
            raw(",\"frame_id\":"); string(id)
        case .gap(let gap): raw(",\"from_ms\":"); integer(gap.from)
        default: break
        }
        raw(",\"kind\":"); string(e.content.kind)
        if case .gap(let gap) = e.content {
            raw(",\"lost_events\":"); integer(gap.events); raw(",\"lost_frames\":"); integer(gap.frames)
        }
        switch e.content {
        case .tap(_, let id, _), .inputChange(_, let id), .scroll(_, let id, _, _): raw(",\"node_id\":"); string(id)
        case .frame(_, let nodes):
            raw(",\"nodes\":[")
            for (i, n) in nodes.enumerated() { if i > 0 { buffer.append(44) }; node(n) }
            buffer.append(93)
        default: break
        }
        if let ordinal = e.ordinal { raw(",\"ordinal\":"); integer(ordinal) }
        if case .gap(let gap) = e.content { raw(",\"reason\":"); string(gap.reason.rawValue) }
        if case .inputChange = e.content { raw(",\"state\":\"changed_masked\"") }
        raw(",\"timestamp_ms\":"); integer(e.at)
        switch e.content {
        case .screen(_, let v), .viewport(let v): raw(",\"viewport\":"); viewport(v)
        case .scroll(_, _, let x, let y): raw(",\"x\":"); integer(x); raw(",\"y\":"); integer(y)
        case .gap(let gap): raw(",\"to_ms\":"); integer(gap.to)
        default: break
        }
        buffer.append(125)
    }
    func encode(_ events: [NativeReplayEvent]) -> NativeReplayEncodedBatch {
        buffer.removeAll(keepingCapacity: true); buffer.append(91)
        var sizes: [Int] = []; sizes.reserveCapacity(events.count)
        for (i, e) in events.enumerated() {
            if i > 0 { buffer.append(44) }
            let start = buffer.count; event(e); sizes.append(buffer.count - start)
        }
        buffer.append(93)
        return NativeReplayEncodedBatch(data: Data(buffer), eventBytes: sizes)
    }
    func encodeHeader(_ h: NativeReplayChunkHeader) -> Data {
        buffer.removeAll(keepingCapacity: true)
        raw("{\"adapter_id\":"); string(h.adapter.rawValue)
        raw(",\"chunk_index\":"); integer(h.index)
        raw(",\"distinct_id\":"); string(h.owner)
        raw(",\"end_ms\":"); integer(Int(h.end))
        raw(",\"format\":\"native_structural\",\"format_version\":1,\"origin_ms\":"); integer(Int(h.origin))
        raw(",\"session_id\":"); string(h.sessionID)
        raw(",\"settings_revision\":"); string(h.revision)
        raw(",\"source_mode\":"); string(h.source.rawValue)
        raw(",\"start_ms\":"); integer(Int(h.start)); buffer.append(125)
        return Data(buffer)
    }
    private func base64(_ data: Data) {
        buffer.reserveCapacity(buffer.count + 4 * ((data.count + 2) / 3))
        NativeReplayBase64.writeChunks(data, alphabet: base64Alphabet) { buffer.append(contentsOf: $0) }
    }
    func reset() { buffer.removeAll(keepingCapacity: false) }
    func encodeStorage(_ item: NativeReplayChunk) -> Data {
        defer { reset() }
        buffer.removeAll(keepingCapacity: true); storagePrefix(item)
        base64(item.events); raw("\",\"header\":\""); base64(item.header); storageSuffix(item)
        return Data(buffer)
    }
    func storageParts(_ item: NativeReplayChunk) -> (prefix: Data, suffix: Data) {
        defer { reset() }
        buffer.removeAll(keepingCapacity: true); storagePrefix(item)
        let prefix = Data(buffer)
        buffer.removeAll(keepingCapacity: true); storageSuffix(item)
        return (prefix, Data(buffer))
    }
    private func storagePrefix(_ item: NativeReplayChunk) {
        raw("{\"admittedAt\":"); raw(String(item.admittedAt)); raw(",\"events\":\"")
    }
    private func storageSuffix(_ item: NativeReplayChunk) {
        raw("\",\"id\":"); string(item.id); raw(",\"recipient\":"); string(item.recipient)
        if let summary = item.summary {
            raw(",\"summary\":{\"eventCount\":"); integer(summary.eventCount)
            raw(",\"frameCount\":"); integer(summary.frameCount); raw(",\"labels\":[")
            for (index, label) in summary.labels.enumerated() {
                if index > 0 { buffer.append(44) }
                raw("{\"key\":"); string(label.key); raw(",\"text\":"); string(label.text); buffer.append(125)
            }
            raw("]}")
        }
        buffer.append(125)
    }
    func encodeJSON(_ value: Any) throws -> Data {
        buffer.removeAll(keepingCapacity: true); try json(value); return Data(buffer)
    }
    private func json(_ value: Any) throws {
        if let object = value as? [String: Any] {
            buffer.append(123)
            for (i, key) in object.keys.sorted().enumerated() {
                if i > 0 { buffer.append(44) }; string(key); buffer.append(58); try json(object[key]!)
            }
            buffer.append(125)
        } else if let array = value as? [Any] {
            buffer.append(91)
            for (i, item) in array.enumerated() { if i > 0 { buffer.append(44) }; try json(item) }
            buffer.append(93)
        } else if value is NSNull {
            raw("null")
        } else if let value = value as? String {
            string(value)
        } else if let value = ApplicationWire.bool(value) {
            bool(value)
        } else if let value = ApplicationWire.integer(value), let exact = Int(exactly: value) {
            integer(exact)
        } else {
            let encoded = try ApplicationWire.encode([value]); buffer.append(contentsOf: encoded.dropFirst().dropLast())
        }
    }
}
