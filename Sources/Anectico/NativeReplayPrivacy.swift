import Foundation

@_spi(Experimental) public enum NativeReplayPrimitive: String, CaseIterable {
    case container, text, button, input, toggle, image, scroll, placeholder
}
@_spi(Experimental) public enum NativeReplayPrivacyState: String, CaseIterable {
    case structural, masked, blocked, unsupported
}

@_spi(Experimental) public struct NativeReplayRule: Equatable {
    public let adapter: String, screen: String, nodeKey: String
    public init(adapter: String = "*", screen: String = "*", nodeKey: String = "*") throws {
        guard adapter == "*" || NativeReplayAdapter(rawValue: adapter) != nil,
            [screen, nodeKey].allSatisfy({ $0 == "*" || NativeReplayDocument.token($0) })
        else { throw NativeReplayValidation.invalid }
        self.adapter = adapter; self.screen = screen; self.nodeKey = nodeKey
    }
    var wire: [String: Any] { ["adapter": adapter, "screen": screen, "node_key": nodeKey] }
    func matches(adapter: String, screen: String, key: String?) -> Bool {
        (self.adapter == "*" || self.adapter == adapter) && (self.screen == "*" || self.screen == screen)
            && (nodeKey == "*" || key == nil || nodeKey == key)
    }
}

@_spi(Experimental) public struct NativeReplayPrivacy {
    public var maskRules: [NativeReplayRule]
    public var blockRules: [NativeReplayRule]
    public var declaredLabels: [String: String]
    public var redactLabel: (String) -> String
    public init(
        maskRules: [NativeReplayRule] = [], blockRules: [NativeReplayRule] = [],
        declaredLabels: [String: String] = [:], redactLabel: @escaping (String) -> String = { $0 }
    ) {
        self.maskRules = maskRules; self.blockRules = blockRules; self.declaredLabels = declaredLabels
        self.redactLabel = redactLabel
    }
    func validate() throws {
        guard maskRules.count <= 50, blockRules.count <= 50, declaredLabels.count <= 50,
            declaredLabels.allSatisfy({ NativeReplayDocument.token($0.key) && Self.validLabel($0.value) })
        else { throw NativeReplayValidation.invalid }
    }
    static func validLabel(_ text: String) -> Bool {
        ApplicationWire.matches(text, "^[A-Za-z][A-Za-z ._-]{0,47}$")
            && !ApplicationWire.matches(text.lowercased(), ".*(password|secret|bearer|token|redacted).*")
    }
    func label(key: String?, eligible: Set<String>) -> [String: Any]? {
        guard let key, eligible.contains(key), let text = declaredLabels[key], Self.validLabel(text),
            redactLabel(text) == text
        else { return nil }
        return ["key": key, "text": text]
    }
    func state(
        adapter: String, screen: String, key: String?, primitive: NativeReplayPrimitive,
        declared: NativeReplayPrivacyState, inherited: NativeReplayPrivacyState
    ) -> NativeReplayPrivacyState {
        if inherited == .blocked || declared == .blocked
            || blockRules.contains(where: { $0.matches(adapter: adapter, screen: screen, key: key) })
        {
            return .blocked
        }
        if declared == .unsupported { return .unsupported }
        if inherited == .masked || declared == .masked
            || maskRules.contains(where: { $0.matches(adapter: adapter, screen: screen, key: key) })
        {
            return .masked
        }
        if [.text, .input, .toggle, .image, .scroll].contains(primitive) { return .masked }
        return .structural
    }
}

@_spi(Experimental) public struct NativeReplayRect {
    public let x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    func wire(width viewportWidth: Int, height viewportHeight: Int) -> [String: Any]? {
        quantized(width: viewportWidth, height: viewportHeight)?.wire
    }
    func quantized(width viewportWidth: Int, height viewportHeight: Int) -> NativeReplayQuantizedRect? {
        guard [x, y, width, height].allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }), width > 0, height > 0 else {
            return nil
        }
        let left = max(0, min(viewportWidth, Int((x * 4).rounded(.toNearestOrAwayFromZero))))
        let top = max(0, min(viewportHeight, Int((y * 4).rounded(.toNearestOrAwayFromZero))))
        let right = max(0, min(viewportWidth, Int(((x + width) * 4).rounded(.toNearestOrAwayFromZero))))
        let bottom = max(0, min(viewportHeight, Int(((y + height) * 4).rounded(.toNearestOrAwayFromZero))))
        guard right > left, bottom > top else { return nil }
        return NativeReplayQuantizedRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}
enum NativeReplayOrientation: String { case portrait, landscape }
@_spi(Experimental) public struct NativeReplayViewport {
    public let width: Int, height: Int
    let orientation: NativeReplayOrientation
    public init(widthPoints: Double, heightPoints: Double) throws {
        guard [widthPoints, heightPoints].allSatisfy({ $0.isFinite && $0 >= 0.25 && $0 <= 8192 }) else {
            throw NativeReplayValidation.invalid
        }
        width = Int((widthPoints * 4).rounded(.toNearestOrAwayFromZero));
        height = Int((heightPoints * 4).rounded(.toNearestOrAwayFromZero))
        orientation = width <= height ? .portrait : .landscape
    }
    init(width: Int, height: Int, orientation: NativeReplayOrientation? = nil) {
        self.width = width; self.height = height;
        self.orientation = orientation ?? (width <= height ? .portrait : .landscape)
    }
    var wire: [String: Any] {
        ["width": width, "height": height, "orientation": orientation.rawValue]
    }
}

@_spi(Experimental) public protocol NativeReplaySourceNode: AnyObject {
    var replayIdentity: AnyObject { get }
    var replayPrimitive: NativeReplayPrimitive { get }
    var replayPrivacy: NativeReplayPrivacyState { get }
    var replayNodeKey: String? { get }
    var replayRect: NativeReplayRect { get }
    var replayChildCount: Int { get }
    func replayChild(at index: Int) -> NativeReplaySourceNode
}
@_spi(Experimental) public extension NativeReplaySourceNode { var replayIdentity: AnyObject { self } }

struct NativeReplayExtractedFrame {
    let id: String, nodes: [NativeReplayNodeRecord], unsupported: Bool
    let keys: [String: String]
}
final class NativeReplayExtractor {
    private final class Handle {
        weak var object: AnyObject?
        let id: String
        init(_ object: AnyObject, _ id: String) { self.object = object; self.id = id }
    }
    private var handles: [ObjectIdentifier: Handle] = [:]
    private var nextHandle = 1, nextFrame = 1
    var handlesExhausted: Bool { nextHandle > 10_000 }
    func nodeID(for object: AnyObject) -> String? {
        handles[ObjectIdentifier(object)].flatMap { $0.object === object ? $0.id : nil }
    }
    func extract(
        _ root: NativeReplaySourceNode, screen: String, viewport: NativeReplayViewport,
        adapter: String, privacy: NativeReplayPrivacy, limits: NativeReplayLimits,
        cancelled: () -> Bool = { false }
    ) throws -> NativeReplayExtractedFrame {
        var nodes: [NativeReplayNodeRecord] = [], visited = 0, unsupported = false, keys: [String: String] = [:]
        func visit(
            _ node: NativeReplaySourceNode, parent: String?, inherited: NativeReplayPrivacyState, depth: Int
        ) throws {
            if cancelled() { throw NativeReplayValidation.cancelled }
            guard depth <= limits.nodeDepth else { throw NativeReplayValidation.limit(.depthLimit) }
            guard visited < limits.nodesPerFrame else { throw NativeReplayValidation.limit(.nodeLimit) }
            visited += 1
            guard let rect = node.replayRect.quantized(width: viewport.width, height: viewport.height) else { return }
            let primitive = node.replayPrimitive
            let state = privacy.state(
                adapter: adapter, screen: screen, key: node.replayNodeKey, primitive: primitive,
                declared: node.replayPrivacy, inherited: inherited)
            guard parent != nil || (state != .blocked && state != .unsupported) else {
                throw NativeReplayValidation.limit(.unsupportedUI)
            }
            let object = node.replayIdentity, identity = ObjectIdentifier(object)
            let id: String
            if let existing = handles[identity], existing.object === object {
                id = existing.id
            } else {
                guard nextHandle <= 10_000 else { throw NativeReplayValidation.limit(.nodeLimit) }
                id = NativeReplayHandleToken.node(nextHandle); nextHandle += 1; handles[identity] = Handle(object, id)
            }
            if let key = node.replayNodeKey { keys[id] = key }
            let rootRect = NativeReplayQuantizedRect(x: 0, y: 0, width: viewport.width, height: viewport.height)
            nodes.append(
                NativeReplayNodeRecord(
                    id: id, parentID: parent,
                    primitive: parent == nil
                        ? .container : (state == .blocked || state == .unsupported ? .placeholder : primitive),
                    rect: parent == nil ? rootRect : rect, privacy: state, key: node.replayNodeKey))
            if state == .unsupported { unsupported = true }
            if state == .blocked || state == .unsupported { return }
            let count = node.replayChildCount
            guard count >= 0, count <= limits.nodesPerFrame - visited else {
                throw NativeReplayValidation.limit(.nodeLimit)
            }
            for i in 0..<count { try visit(node.replayChild(at: i), parent: id, inherited: state, depth: depth + 1) }
        }
        try visit(root, parent: nil, inherited: .structural, depth: 1)
        guard !nodes.isEmpty else { throw NativeReplayValidation.limit(.unsupportedUI) }
        let id = NativeReplayHandleToken.frame(nextFrame); nextFrame += 1
        return NativeReplayExtractedFrame(id: id, nodes: nodes, unsupported: unsupported, keys: keys)
    }
}

@_spi(Experimental) public struct NativeReplaySourcePrivacy {
    public let adapter: NativeReplayAdapter
    public let settingsRevision: String
    public let maskRules: [NativeReplayRule]
    public let blockRules: [NativeReplayRule]
    public let declaredLabelKeys: Set<String>
    public let declaredLabels: [String: String]
    public let limits: NativeReplayLimits
}

struct NativeReplayRawNode {
    weak var object: AnyObject?
    let parent: Int?
    let rect: NativeReplayRect
    let primitive: NativeReplayPrimitive
    let declared: NativeReplayPrivacyState
    let key: String?
    let depth: Int
}
extension NativeReplayExtractor {
    func extract(
        _ raw: [NativeReplayRawNode], viewport: NativeReplayViewport, screen: String, adapter: String,
        privacy: NativeReplayPrivacy, limits: NativeReplayLimits
    ) throws -> NativeReplayExtractedFrame {
        guard raw.count <= limits.nodesPerFrame else { throw NativeReplayValidation.limit(.nodeLimit) }
        var nodes: [NativeReplayNodeRecord] = [], unsupported = false
        var indices = [Int](repeating: -1, count: raw.count)
        var keys: [String: String] = [:]
        nodes.reserveCapacity(raw.count)
        for (index, fact) in raw.enumerated() {
            guard fact.depth <= limits.nodeDepth else { throw NativeReplayValidation.limit(.depthLimit) }
            guard let object = fact.object else { throw NativeReplayValidation.cancelled }
            guard let rect = fact.rect.quantized(width: viewport.width, height: viewport.height) else { continue }
            let parent: NativeReplayNodeRecord?
            if let parentIndex = fact.parent {
                guard parentIndex >= 0, parentIndex < index, indices[parentIndex] >= 0 else {
                    throw NativeReplayValidation.invalid
                }
                parent = nodes[indices[parentIndex]]
            } else {
                parent = nil
            }
            if parent?.privacy == .blocked || parent?.privacy == .unsupported { continue }
            let state = privacy.state(
                adapter: adapter, screen: screen, key: fact.key, primitive: fact.primitive,
                declared: fact.declared, inherited: parent?.privacy ?? .structural)
            if parent == nil && (state == .blocked || state == .unsupported) {
                throw NativeReplayValidation.limit(.unsupportedUI)
            }
            let identity = ObjectIdentifier(object), id: String
            if let handle = handles[identity], handle.object === object {
                id = handle.id
            } else {
                guard nextHandle <= 10_000 else { throw NativeReplayValidation.limit(.nodeLimit) }
                id = NativeReplayHandleToken.node(nextHandle); nextHandle += 1; handles[identity] = Handle(object, id)
            }
            let rootRect = NativeReplayQuantizedRect(x: 0, y: 0, width: viewport.width, height: viewport.height)
            indices[index] = nodes.count
            nodes.append(
                NativeReplayNodeRecord(
                    id: id, parentID: parent?.id,
                    primitive: parent == nil
                        ? .container : (state == .blocked || state == .unsupported ? .placeholder : fact.primitive),
                    rect: parent == nil ? rootRect : rect, privacy: state, key: fact.key))
            if let key = fact.key { keys[id] = key }
            unsupported = unsupported || state == .unsupported
        }
        guard !nodes.isEmpty else { throw NativeReplayValidation.limit(.unsupportedUI) }
        let id = NativeReplayHandleToken.frame(nextFrame); nextFrame += 1
        return NativeReplayExtractedFrame(id: id, nodes: nodes, unsupported: unsupported, keys: keys)
    }
}
