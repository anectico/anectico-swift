import Foundation

extension NativeReplayDocument {
    static func handle(_ value: String, prefix: UInt8) -> Bool {
        let bytes = value.utf8
        return bytes.count == 17 && bytes.first == prefix
            && bytes.dropFirst().allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func record(_ e: [String: Any], candidates: Bool) throws -> NativeReplayEvent {
        let shared = ["format", "format_version", "kind", "timestamp_ms"] + (candidates ? [] : ["ordinal"])
        guard try str(e, "format") == "native_structural", try int(e, "format_version", 1...1) == 1 else {
            throw NativeReplayValidation.invalid
        }
        let ordinal = candidates ? nil : try int(e, "ordinal", 1...10_000)
        let at = try int(e, "timestamp_ms"), kind = try str(e, "kind")
        let content: NativeReplayEventContent
        switch kind {
        case "screen", "viewport":
            try keys(e, shared + ["viewport"] + (kind == "screen" ? ["declared_screen"] : []))
            let (w, h) = try viewport(e["viewport"])
            let orientation = NativeReplayOrientation(rawValue: try str(object(e["viewport"]), "orientation"))!
            let v = NativeReplayViewport(width: w, height: h, orientation: orientation)
            if kind == "screen" {
                let name = try str(e, "declared_screen")
                guard token(name) else { throw NativeReplayValidation.invalid }
                content = .screen(name, v)
            } else {
                content = .viewport(v)
            }
        case "frame":
            try keys(e, shared + ["frame_id", "nodes"])
            let frame = try str(e, "frame_id")
            guard handle(frame, prefix: 102), let raw = e["nodes"] as? [[String: Any]],
                (1...256).contains(raw.count)
            else { throw NativeReplayValidation.invalid }
            let nodes = try raw.map { n -> NativeReplayNodeRecord in
                try keys(n, ["id", "parent_id", "primitive", "rect", "privacy"])
                let id = try str(n, "id"), parent = n["parent_id"] is NSNull ? nil : try str(n, "parent_id")
                guard handle(id, prefix: 110), parent.map({ handle($0, prefix: 110) }) ?? true,
                    let primitive = NativeReplayPrimitive(rawValue: try str(n, "primitive")),
                    let privacy = NativeReplayPrivacyState(rawValue: try str(n, "privacy"))
                else {
                    throw NativeReplayValidation.invalid
                }
                let r = try object(n["rect"]); try keys(r, ["x", "y", "width", "height"])
                return NativeReplayNodeRecord(
                    id: id, parentID: parent, primitive: primitive,
                    rect: NativeReplayQuantizedRect(
                        x: try int(r, "x", 0...32_768), y: try int(r, "y", 0...32_768),
                        width: try int(r, "width", 1...32_768), height: try int(r, "height", 1...32_768)),
                    privacy: privacy, key: nil)
            }
            content = .frame(frame, nodes)
        case "tap", "input_change", "scroll":
            try keys(
                e,
                shared + ["frame_id", "node_id"]
                    + (kind == "scroll" ? ["x", "y"] : kind == "input_change" ? ["state"] : []),
                optional: kind == "tap" ? ["declared_label"] : [])
            let frame = try str(e, "frame_id"), node = try str(e, "node_id")
            guard handle(frame, prefix: 102), handle(node, prefix: 110) else { throw NativeReplayValidation.invalid }
            if kind == "scroll" {
                content = .scroll(frame, node, try int(e, "x", 0...131_072), try int(e, "y", 0...131_072))
            } else if kind == "input_change" {
                guard try str(e, "state") == "changed_masked" else { throw NativeReplayValidation.invalid }
                content = .inputChange(frame, node)
            } else {
                var label: NativeReplayLabel?
                if let raw = e["declared_label"] {
                    let l = try object(raw); try keys(l, ["key", "text"])
                    let key = try str(l, "key"), text = try str(l, "text")
                    guard token(key), ApplicationWire.matches(text, "^[A-Za-z][A-Za-z ._-]{0,47}$") else {
                        throw NativeReplayValidation.invalid
                    }
                    label = NativeReplayLabel(key: key, text: text)
                }
                content = .tap(frame, node, label)
            }
        case "gap":
            try keys(
                e,
                shared + [
                    "reason", "from_ms", "to_ms", "lost_events", "lost_frames", "counts_known", "counts_saturated",
                ])
            guard let reason = NativeReplayGapReason(rawValue: try str(e, "reason")),
                try int(e, "from_ms") <= at, try int(e, "to_ms") == at,
                let known = ApplicationWire.bool(e["counts_known"]),
                let saturated = ApplicationWire.bool(e["counts_saturated"])
            else { throw NativeReplayValidation.invalid }
            let events = try int(e, "lost_events", 0...10_000), frames = try int(e, "lost_frames", 0...1200)
            guard known || (events == 0 && frames == 0) else { throw NativeReplayValidation.invalid }
            content = .gap(
                NativeReplayGap(
                    reason: reason, from: try int(e, "from_ms"), to: at,
                    events: events, frames: frames, known: known, saturated: saturated))
        default: throw NativeReplayValidation.invalid
        }
        return NativeReplayEvent(at: at, ordinal: ordinal, content: content)
    }
    static func records(_ data: Data, candidates: Bool = false) throws -> [NativeReplayEvent] {
        guard
            let raw = try NativeReplayJSON.decode(
                data, maxBytes: candidates ? 65_536 : 262_144,
                rootArray: candidates ? 16 : 64) as? [[String: Any]], !raw.isEmpty
        else { throw NativeReplayValidation.invalid }
        let records = try raw.map { try record($0, candidates: candidates) }
        if !candidates {
            let encoded = NativeReplayCanonicalEncoder().encode(records)
            guard encoded.eventBytes.allSatisfy({ $0 <= 65_536 }) else {
                throw NativeReplayValidation.limit(.byteLimit)
            }
        }
        guard records.filter(\.isFrame).count <= (candidates ? 1 : 8) else {
            throw NativeReplayValidation.limit(.rateLimit)
        }
        return records
    }
}
