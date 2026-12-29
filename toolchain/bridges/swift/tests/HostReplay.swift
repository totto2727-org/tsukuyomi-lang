import AppKit

@main
struct HostReplay {
    @MainActor static func main() throws {
        enum Failure: Error { case other }
        for mode in 0...2 {
            let waiter = tky_swift_awaiter_new(nil)!
            let cont = tky_swift_awaiter_continuation(waiter)
            if mode == 0 { tky_swift_cancel_token_cancel(cont.cancel_token) }
            tkyBridgeSwiftAsyncToC(cont) { _ in
                if mode == 1 { throw CancellationError() }
                throw Failure.other
            }
            var out = TkyOutcome(value: tky_swift_val_unit())
            let status = tky_swift_awaiter_wait(waiter, &out)
            precondition(status == (mode == 2 ? TKY_DONE_ERR : TKY_DONE_CANCELLED))
            tky_swift_release(out.value)
            tky_swift_awaiter_free(waiter)
        }
        let slab = try TkySwiftSlab(count: 1)
        slab[0] = 9
        precondition(slab[0] == 9 && slab.byteLength == 8 && !slab.isReleased)
        precondition(slab.withUnsafeRawBytes { $0.count } == 72)
        precondition(slab.withUnsafeInt64Buffer { $0.count } == 1)
        precondition(slab.withUnsafeMutableInt64Buffer { $0.count } == 1)
        let bad = TkyAppKitHost()
        bad.rootView.addSubview(NSView())
        bad.updateFrames([TkyLayoutFrame(nodeId: 4, x: 0, y: 0, width: 1, height: 1)])
        bad.teardown()
        precondition(bad.rootView.subviews.isEmpty)
        precondition(TkyHostedNSView(coder: NSKeyedArchiver(requiringSecureCoding: false)) == nil)
        let button = TkyHostedNSView(nodeId: 1, nodeKindLabel: "button", frame: .zero)
        var events = 0
        button.onClick = { _ in events += 1 }
        button.onKeyDown = { _, _, _ in events += 1 }
        button.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
            clickCount: 1, pressure: 0)!)
        button.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "a",
            charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!)
        precondition(events == 2)
        let emptyError = TkyTypedError(tag: 0, message: "").toTkyErrorVal()
        precondition(TkyTypedError.fromTkyErrorVal(emptyError).message == "")
        tky_swift_release(emptyError)
        TkyOwnedVal(takingOwnershipOf: tky_swift_val_int(1)).release()
        do {
            try bad.applyLayoutFrames(from: slab)
            fatalError("misaligned record accepted")
        } catch is TkyTypedError {}
        precondition(!bad.dispatchClick(nodeId: 1))
        precondition(!bad.dispatchText(nodeId: 1, text: "x"))
        precondition(!bad.dispatchKey(nodeId: 1, key: "x", keyCode: 1))
        slab.release()
        slab.release()
        precondition(slab.isReleased && slab.retainCount == 0)
        precondition(slab.withUnsafeRawBytes { $0.isEmpty } && slab.withUnsafeInt64Buffer { $0.isEmpty } && slab.withUnsafeMutableInt64Buffer { $0.isEmpty })
        precondition(slab.headerAddress == 0 && slab.dataAddress == 0 && slab.version == 0)
        tky_swift_release(slab.retainRaw())
        precondition((try? TkySwiftSlab(count: -1)) == nil)
        let empty = try TkySwiftSlab(values: [])
        precondition(empty.count == 0)
        empty.release()
        precondition((try? TkySwiftSlab(takingOwnershipOf: tky_swift_val_int(1))) == nil)
        _ = TkyTypedError.fromTkyErrorVal(tky_swift_val_unit())
        let owned = TkyOwnedVal(retaining: tky_swift_val_int(1))
        tky_swift_release(owned.takeRaw())
        precondition(owned.isReleased)
        tky_swift_release(owned.retainCopy())
        tky_swift_release(owned.takeRaw())
        while let line = readLine() {
            let fields = line.split(separator: " ")
            let host = TkyAppKitHost()
            var clicks = 0
            host.eventHandler = { _ in clicks += 1 }
            var view: TkyHostedNSView?
            for step in fields[0] {
                switch step {
                case "m":
                    let frame = TkyLayoutFrame(nodeId: 1, x: 0, y: 0, width: 5, height: 6)
                    host.mount(tree: TkyViewNode(id: 1, kind: .button, frame: frame))
                    view = host.view(for: 1)
                    host.updateFrames([frame])
                case "c": precondition(host.dispatchClick(nodeId: 1))
                case "t": host.teardown()
                case "s": view!.simulateClick()
                default: fatalError()
                }
            }
            precondition((host.view(for: 1) != nil) == (fields[1] == "1"))
            precondition(clicks == Int(fields[2]))
            host.teardown()
        }
    }
}
