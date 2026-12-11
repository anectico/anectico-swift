import Foundation

struct NativeReplayFrameFingerprint {
    private var hash: UInt64 = 14_695_981_039_346_656_037
    init(nodeCount: Int) { integer(nodeCount) }
    private mutating func byte(_ value: UInt8) { hash = (hash ^ UInt64(value)) &* 1_099_511_628_211 }
    private mutating func integer(_ value: Int) {
        var bits = UInt64(value)
        for _ in 0..<8 { byte(UInt8(truncatingIfNeeded: bits)); bits >>= 8 }
    }
    private mutating func text(_ value: String?) {
        guard let value else { byte(0); return }
        byte(1); integer(value.utf8.count); for value in value.utf8 { byte(value) }
    }
    mutating func node(
        id: String, parent: String?, primitive: String, privacy: String, rect: [Int], key: String?
    ) {
        precondition(rect.count == 4)
        text(id); text(parent); text(primitive); text(privacy)
        for value in rect { integer(value) }
        text(key)
    }
    func value(unsupported: Bool) -> UInt64 {
        var copy = self; copy.byte(unsupported ? 1 : 0); return copy.hash
    }
    func hex(unsupported: Bool) -> String { String(format: "%016llx", value(unsupported: unsupported)) }
}

enum NativeReplayFingerprint {
    static func nodes(_ nodes: [NativeReplayNodeRecord], keys: [String: String], unsupported: Bool = false) -> UInt64 {
        var hash = NativeReplayFrameFingerprint(nodeCount: nodes.count)
        for n in nodes {
            hash.node(
                id: n.id, parent: n.parentID, primitive: n.primitive.rawValue, privacy: n.privacy.rawValue,
                rect: [n.rect.x, n.rect.y, n.rect.width, n.rect.height], key: keys[n.id] ?? n.key)
        }
        return hash.value(unsupported: unsupported)
    }
}
