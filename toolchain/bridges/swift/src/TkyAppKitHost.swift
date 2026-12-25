import AppKit

public struct TkyLayoutFrame: Equatable, Sendable {
    public let nodeId: UInt64
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(nodeId: UInt64, x: Double, y: Double, width: Double, height: Double) {
        self.nodeId = nodeId
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum TkyViewNodeKind: String, Equatable, Sendable {
    case container
    case text
    case button
    case textInput
}

public struct TkyViewNode: Equatable, Sendable {
    public let id: UInt64
    public let kind: TkyViewNodeKind
    public let frame: TkyLayoutFrame
    public let text: String?
    public let children: [TkyViewNode]

    public init(
        id: UInt64,
        kind: TkyViewNodeKind,
        frame: TkyLayoutFrame,
        text: String? = nil,
        children: [TkyViewNode] = []
    ) {
        self.id = id
        self.kind = kind
        self.frame = frame
        self.text = text
        self.children = children
    }
}

public enum TkyHostEvent: Equatable, Sendable {
    case click(nodeId: UInt64)
    case textChanged(nodeId: UInt64, text: String)
    case keyDown(nodeId: UInt64, key: String, keyCode: UInt16)
}

private final class TkyRootFlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
public final class TkyHostedNSView: NSView {
    public override var isFlipped: Bool { true }

    public let nodeId: UInt64
    public let nodeKindLabel: String
    public var textContent: String
    public var onClick: ((UInt64) -> Void)?
    public var onTextChanged: ((UInt64, String) -> Void)?
    public var onKeyDown: ((UInt64, String, UInt16) -> Void)?

    public init(nodeId: UInt64, nodeKindLabel: String, frame: NSRect, textContent: String = "") {
        self.nodeId = nodeId
        self.nodeKindLabel = nodeKindLabel
        self.textContent = textContent
        super.init(frame: frame)
    }

    public required init?(coder: NSCoder) {
        return nil
    }

    public override func mouseUp(with event: NSEvent) {
        simulateClick()
    }

    public override func keyDown(with event: NSEvent) {
        let key = event.charactersIgnoringModifiers ?? ""
        simulateKeyDown(key: key, keyCode: event.keyCode)
    }

    public func simulateClick() {
        onClick?(nodeId)
    }

    public func simulateTextInput(_ text: String) {
        textContent = text
        onTextChanged?(nodeId, text)
    }

    public func simulateKeyDown(key: String, keyCode: UInt16) {
        onKeyDown?(nodeId, key, keyCode)
    }

    fileprivate func clearCallbacks() {
        onClick = nil
        onTextChanged = nil
        onKeyDown = nil
    }
}

@MainActor
public final class TkyAppKitHost {
    public let rootView: NSView
    public var eventHandler: ((TkyHostEvent) -> Void)?
    private var viewsById: [UInt64: TkyHostedNSView] = [:]

    public init(frame: NSRect = NSRect(x: 0, y: 0, width: 1280, height: 720)) {
        self.rootView = TkyRootFlippedView(frame: frame)
    }

    public func mount(tree: TkyViewNode) {
        clearMountedViews()
        let rootHosted = buildView(for: tree)
        rootView.addSubview(rootHosted)
    }

    private func buildView(for node: TkyViewNode) -> TkyHostedNSView {
        let rect = NSRect(
            x: node.frame.x,
            y: node.frame.y,
            width: node.frame.width,
            height: node.frame.height
        )
        let view = TkyHostedNSView(
            nodeId: node.id,
            nodeKindLabel: node.kind.rawValue,
            frame: rect,
            textContent: node.text ?? ""
        )
        view.onClick = { [weak self] id in
            self?.eventHandler?(.click(nodeId: id))
        }
        view.onTextChanged = { [weak self] id, text in
            self?.eventHandler?(.textChanged(nodeId: id, text: text))
        }
        view.onKeyDown = { [weak self] id, key, keyCode in
            self?.eventHandler?(.keyDown(nodeId: id, key: key, keyCode: keyCode))
        }
        viewsById[node.id] = view

        for child in node.children {
            let childView = buildView(for: child)
            view.addSubview(childView)
        }
        return view
    }

    public func updateFrames(_ frames: [TkyLayoutFrame]) {
        for frame in frames {
            guard let view = viewsById[frame.nodeId] else {
                continue
            }
            view.frame = NSRect(
                x: frame.x,
                y: frame.y,
                width: frame.width,
                height: frame.height
            )
        }
    }

    public func applyLayoutFrames(from slab: TkySwiftSlab) throws {
        let buf = slab.int64Buffer
        guard buf.count % 5 == 0 else {
            throw TkyTypedError(
                tag: TkyTypedError.swiftBridgeErrorTag,
                message: "layout frame slab length must be a multiple of 5 (got \(buf.count))"
            )
        }
        var frames: [TkyLayoutFrame] = []
        frames.reserveCapacity(buf.count / 5)
        var i = 0
        while i < buf.count {
            let nodeId = UInt64(bitPattern: buf[i])
            let x = Double(buf[i + 1])
            let y = Double(buf[i + 2])
            let width = Double(buf[i + 3])
            let height = Double(buf[i + 4])
            frames.append(TkyLayoutFrame(nodeId: nodeId, x: x, y: y, width: width, height: height))
            i += 5
        }
        updateFrames(frames)
    }

    public func view(for nodeId: UInt64) -> TkyHostedNSView? {
        return viewsById[nodeId]
    }

    @discardableResult
    public func dispatchClick(nodeId: UInt64) -> Bool {
        guard let view = viewsById[nodeId] else {
            return false
        }
        view.simulateClick()
        return true
    }

    @discardableResult
    public func dispatchText(nodeId: UInt64, text: String) -> Bool {
        guard let view = viewsById[nodeId] else {
            return false
        }
        view.simulateTextInput(text)
        return true
    }

    @discardableResult
    public func dispatchKey(nodeId: UInt64, key: String, keyCode: UInt16) -> Bool {
        guard let view = viewsById[nodeId] else {
            return false
        }
        view.simulateKeyDown(key: key, keyCode: keyCode)
        return true
    }

    public func teardown() {
        eventHandler = nil
        clearMountedViews()
    }

    private func clearMountedViews() {
        for view in viewsById.values {
            view.clearCallbacks()
            view.removeFromSuperview()
        }
        viewsById.removeAll()
        for subview in rootView.subviews {
            subview.removeFromSuperview()
        }
    }
}
