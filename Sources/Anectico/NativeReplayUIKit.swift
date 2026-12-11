#if canImport(UIKit)
import Foundation
import UIKit

@_spi(Experimental) public final class NativeReplayUIKit {
    private let recorder: NativeReplayController
    private weak var capturedRoot: UIView?
    private let declarations = NSMapTable<UIView, Declaration>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private final class Declaration: NSObject {
        let key: String
        let privacy: NativeReplayPrivacyState
        init(key: String, privacy: NativeReplayPrivacyState) { self.key = key; self.privacy = privacy }
    }
    public init(recorder: NativeReplayController) { self.recorder = recorder }
    public func declare(_ view: UIView, key: String, privacy: NativeReplayPrivacyState = .structural) throws {
        precondition(Thread.isMainThread)
        guard NativeReplayDocument.token(key) else { throw NativeReplayValidation.invalid }
        recorder.sourcePrivacyChanged()
        declarations.setObject(Declaration(key: key, privacy: privacy), forKey: view)
    }
    public func capture(root: UIView, screen: String, completion: @escaping (NativeReplaySubmission) -> Void) {
        precondition(Thread.isMainThread)
        recorder.captureUIKitHierarchyAsync(
            screen: screen,
            source: { privacy, cancelled in
                self.capturedRoot = root
                return try self.snapshot(root: root, screen: screen, privacy: privacy, cancelled: cancelled)
            }, completion: completion)
    }

    func snapshot(
        root: UIView, screen: String, privacy: NativeReplaySourcePrivacy, cancelled: () -> Bool
    )
        throws -> (NativeReplayViewport, [NativeReplayRawNode])
    {
        precondition(Thread.isMainThread)
        guard !root.isHidden, root.alpha > 0, root.window != nil else {
            throw NativeReplayValidation.limit(.unsupportedUI)
        }
        let viewport = try NativeReplayViewport(
            widthPoints: Double(root.bounds.width), heightPoints: Double(root.bounds.height))
        var raw: [NativeReplayRawNode] = [], visited = 0
        raw.reserveCapacity(privacy.limits.nodesPerFrame)
        func visit(
            _ view: UIView, parent: Int?, depth: Int, parentTransform: CGAffineTransform, inheritedLayerTransform: Bool
        ) throws {
            if cancelled() { throw NativeReplayValidation.cancelled }
            guard depth <= privacy.limits.nodeDepth else { throw NativeReplayValidation.limit(.depthLimit) }
            guard visited < privacy.limits.nodesPerFrame else { throw NativeReplayValidation.limit(.nodeLimit) }
            visited += 1
            guard !view.isHidden, view.alpha > 0 else { return }
            let bounds = view.bounds, transform = view.transform
            let nonAffine = !CATransform3DIsAffine(view.layer.transform)
            let convertedAncestor = inheritedLayerTransform || (parent != nil && nonAffine)
            let toRoot: CGAffineTransform, rect: CGRect
            if parent == nil {
                toRoot = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)
                rect = CGRect(origin: .zero, size: bounds.size)
            } else {
                let center = view.center
                toRoot = CGAffineTransform(translationX: -bounds.midX, y: -bounds.midY)
                    .concatenating(transform).concatenating(CGAffineTransform(translationX: center.x, y: center.y))
                    .concatenating(parentTransform)
                rect =
                    transform.isIdentity && !convertedAncestor
                    ? bounds.applying(toRoot)
                    : view.convert(bounds, to: root).offsetBy(dx: -root.bounds.minX, dy: -root.bounds.minY)
            }
            let geometry = NativeReplayRect(
                x: Double(rect.minX), y: Double(rect.minY), width: Double(rect.width), height: Double(rect.height))
            guard geometry.quantized(width: viewport.width, height: viewport.height) != nil else { return }
            let declaration = declarations.object(forKey: view), primitive = Self.primitive(view)
            let declared: NativeReplayPrivacyState =
                declaration?.privacy == .blocked
                ? .blocked
                : primitive == .placeholder ? .unsupported : declaration?.privacy ?? .structural
            let index = raw.count
            raw.append(
                NativeReplayRawNode(
                    object: view, parent: parent, rect: geometry, primitive: primitive,
                    declared: declared, key: declaration?.key, depth: depth))
            guard declared != .blocked, declared != .unsupported,
                !privacy.blockRules.contains(where: {
                    $0.matches(adapter: "uikit", screen: screen, key: declaration?.key)
                }),
                primitive == .container || primitive == .scroll
            else { return }
            let children = view.subviews
            guard children.count <= privacy.limits.nodesPerFrame - visited else {
                throw NativeReplayValidation.limit(.nodeLimit)
            }
            if children.isEmpty { return }
            let childrenNeedConversion = convertedAncestor || !CATransform3DIsIdentity(view.layer.sublayerTransform)
            for child in children {
                try visit(
                    child, parent: index, depth: depth + 1, parentTransform: toRoot,
                    inheritedLayerTransform: childrenNeedConversion
                )
            }
        }
        try visit(root, parent: nil, depth: 1, parentTransform: .identity, inheritedLayerTransform: false)
        return (viewport, raw)
    }
    private static func primitive(_ view: UIView) -> NativeReplayPrimitive {
        let kind = type(of: view)
        if kind == UIView.self || kind == UIStackView.self { return .container }
        if kind == UILabel.self { return .text }
        if kind == UIButton.self { return .button }
        if kind == UITextField.self || kind == UITextView.self { return .input }
        if kind == UISwitch.self { return .toggle }
        if kind == UIImageView.self { return .image }
        if kind == UIScrollView.self { return .scroll }
        return .placeholder
    }

    public func tap(
        _ view: UIView, declaredLabelKey: String? = nil,
        completion: @escaping (NativeReplaySubmission) -> Void = { _ in }
    ) {
        precondition(Thread.isMainThread)
        recorder.recordActionAsync(
            "tap", on: view, label: declaredLabelKey, observe: { (self.actionPrivacy(view), [:]) },
            completion: completion)
    }
    public func inputChanged(_ view: UIView, completion: @escaping (NativeReplaySubmission) -> Void = { _ in }) {
        precondition(Thread.isMainThread)
        recorder.recordActionAsync(
            "input_change", on: view, observe: { (self.actionPrivacy(view), ["state": "changed_masked"]) },
            completion: completion)
    }
    public func editingEnded(_ view: UIView) { precondition(Thread.isMainThread); recorder.endInputEpisode(on: view) }
    public func scrolled(_ view: UIScrollView, completion: @escaping (NativeReplaySubmission) -> Void = { _ in }) {
        precondition(Thread.isMainThread)
        recorder.recordActionAsync(
            "scroll", on: view,
            observe: {
                let state = self.actionPrivacy(view)
                guard state != .blocked && state != .unsupported else { return (state, [:]) }
                let x = Double(view.contentOffset.x), y = Double(view.contentOffset.y)
                guard x.isFinite, y.isFinite, x <= 32_768, y <= 32_768 else { throw NativeReplayValidation.invalid }
                return (
                    state,
                    [
                        "x": Int((max(0, x) * 4).rounded(.toNearestOrAwayFromZero)),
                        "y": Int((max(0, y) * 4).rounded(.toNearestOrAwayFromZero)),
                    ]
                )
            }, completion: completion)
    }
    private func actionPrivacy(_ view: UIView) -> NativeReplayPrivacyState {
        guard let root = capturedRoot else { return .unsupported }
        var current: UIView? = view, state: NativeReplayPrivacyState = .structural
        for _ in 0..<32 {
            guard let candidate = current, !candidate.isHidden, candidate.alpha > 0 else { return .unsupported }
            let node = Node(view: candidate, root: root, declarations: declarations)
            let value = node.replayPrivacy
            if value == .blocked || value == .unsupported { return value }
            if value == .masked || [.text, .input, .toggle, .image, .scroll].contains(node.replayPrimitive) {
                state = .masked
            }
            if candidate === root { return state }
            current = candidate.superview
        }
        return .unsupported
    }
    private final class Node: NativeReplaySourceNode {
        let view: UIView, root: UIView
        let declarations: NSMapTable<UIView, Declaration>
        init(view: UIView, root: UIView, declarations: NSMapTable<UIView, Declaration>) {
            self.view = view; self.root = root; self.declarations = declarations
        }
        var replayIdentity: AnyObject { view }
        var replayNodeKey: String? { declarations.object(forKey: view)?.key }
        var replayPrimitive: NativeReplayPrimitive {
            NativeReplayUIKit.primitive(view)
        }
        var replayPrivacy: NativeReplayPrivacyState {
            let declared = declarations.object(forKey: view)?.privacy ?? .structural
            if declared == .blocked { return .blocked }
            if replayPrimitive == .placeholder { return .unsupported }
            return declared
        }
        var replayRect: NativeReplayRect {
            if view.isHidden || view.alpha <= 0 { return NativeReplayRect(x: 0, y: 0, width: 0, height: 0) }
            let rect = view.convert(view.bounds, to: root)
            return NativeReplayRect(
                x: Double(rect.minX - root.bounds.minX), y: Double(rect.minY - root.bounds.minY),
                width: Double(rect.width), height: Double(rect.height))
        }
        var replayChildCount: Int { [.container, .scroll].contains(replayPrimitive) ? view.subviews.count : 0 }
        func replayChild(at index: Int) -> NativeReplaySourceNode {
            Node(view: view.subviews[index], root: root, declarations: declarations)
        }
    }
}
#endif
