import AppKit
import Foundation

private func fail(_ message: String) -> Never {
    fputs("SWIFT_E2E_FAIL: \(message)\n", stderr)
    exit(1)
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fail(message)
    }
}

private final class FiberSuiteCompletionBox: @unchecked Sendable {
    var continuation: CheckedContinuation<(Int32, TkySwiftE2EFiberReport), Never>?
}

private func handleSwiftAsyncFromC(mode: Int64, input: Int64, cont: TkySwiftContinuation) {
    tkyBridgeSwiftAsyncToC(cont) { isCancelled in
        switch mode {
        case 0:
            try await Task.sleep(nanoseconds: 5_000_000)
            return tky_swift_val_int(input * 3 + 1)
        case 1:
            try await Task.sleep(nanoseconds: 2_000_000)
            throw TkyTypedError(tag: 900123, message: "swift-typed-boom")
        case 2:
            defer { tky_swift_e2e_notify_swift_cancel_done() }
            for _ in 0..<500 {
                if isCancelled() {
                    throw CancellationError()
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            return tky_swift_val_int(-1)
        case 3:
            try await Task.sleep(nanoseconds: 2_000_000)
            let slab = try TkySwiftSlab(values: [input, input + 1, input + 2])
            return slab.retainRaw()
        default:
            throw TkyTypedError(tag: TkyTypedError.swiftBridgeErrorTag, message: "unknown mode \(mode)")
        }
    }
}

private func fiberSuiteDone(
    ctx: UnsafeMutableRawPointer?,
    runtimeRc: Int32,
    reportPtr: UnsafePointer<TkySwiftE2EFiberReport>?
) {
    guard let ctx, let reportPtr else {
        fail("null callback context or report")
    }
    let box = Unmanaged<FiberSuiteCompletionBox>.fromOpaque(ctx).takeRetainedValue()
    box.continuation?.resume(returning: (runtimeRc, reportPtr.pointee))
}

private func testZeroCopySlabAndPerceusRC() throws {
    let baseLive = tky_swift_live_allocations()
    check(baseLive == 0, "expected 0 live allocations at start, got \(baseLive)")

    do {
        let initial: [Int64] = [10, 20, 30, 40, 50]
        var cRawAddr: UInt64 = 0
        var cDataAddr: UInt64 = 0
        let rawSlab = initial.withUnsafeBufferPointer { buf in
            tky_swift_e2e_make_slab(buf.baseAddress, UInt64(buf.count), &cRawAddr, &cDataAddr)
        }

        let slab = try TkySwiftSlab(takingOwnershipOf: rawSlab)
        check(slab.retainCount == 1, "expected initial rc=1, got \(slab.retainCount)")
        check(slab.headerAddress == cRawAddr, "headerAddress mismatch: \(slab.headerAddress) vs \(cRawAddr)")
        check(slab.dataAddress == cDataAddr, "dataAddress mismatch: \(slab.dataAddress) vs \(cDataAddr)")
        check(slab.headerAddress % 64 == 0, "headerAddress not 64B aligned: \(slab.headerAddress)")
        check(slab.dataAddress == slab.headerAddress + 64, "dataAddress != headerAddress + 64")
        check(slab.version == 1, "expected IBSL version 1, got \(slab.version)")
        check(slab.count == 5, "expected count 5, got \(slab.count)")
        check(slab.byteLength == 40, "expected byteLength 40, got \(slab.byteLength)")

        let magic = Array(slab.rawBytes[24..<28])
        check(magic == Array("IBSL".utf8), "IBSL magic mismatch at header offset 24: \(magic)")

        // Swift mutates -> C observes same address and updated value.
        slab[2] = 777
        let retainedForC = slab.retainRaw()
        check(slab.retainCount == 2, "expected rc=2 after retainRaw, got \(slab.retainCount)")
        var readDataAddr: UInt64 = 0
        let cReadVal = tky_swift_e2e_slab_read(retainedForC, 2, &readDataAddr)
        check(readDataAddr == slab.dataAddress, "C read data address mismatch")
        check(cReadVal == 777, "C did not observe Swift mutation (got \(cReadVal))")

        // C mutates -> Swift observes updated value directly.
        tky_swift_e2e_slab_write(retainedForC, 4, 999)
        check(slab[4] == 999, "Swift did not observe C mutation (got \(slab[4]))")

        // Retaining wrapper increments and decrements RC deterministically.
        do {
            let alias = try TkySwiftSlab(retaining: retainedForC)
            check(slab.retainCount == 3, "expected rc=3 with alias, got \(slab.retainCount)")
            check(alias.dataAddress == slab.dataAddress, "alias data address mismatch")
            alias.release()
            check(slab.retainCount == 2, "expected rc=2 after alias.release, got \(slab.retainCount)")
        }

        tky_swift_release(retainedForC)
        check(slab.retainCount == 1, "expected rc=1 after releasing retainedForC, got \(slab.retainCount)")

        // Double release is idempotent.
        slab.release()
        slab.release()
        check(slab.isReleased, "expected slab.isReleased == true")
        print(
            "SWIFT_E2E_ZERO_COPY_SLAB=OK header=\(String(format: "0x%llx", cRawAddr)) " +
            "data=\(String(format: "0x%llx", cDataAddr)) delta=\(cDataAddr - cRawAddr)"
        )
    }

    // Invalid non-slab heap object passed to takingOwnershipOf must release cleanly.
    let notASlab = tky_swift_e2e_make_non_slab_obj()
    var threwOnInvalid = false
    do {
        _ = try TkySwiftSlab(takingOwnershipOf: notASlab)
    } catch let err as TkyTypedError {
        threwOnInvalid = (err.tag == TkyTypedError.swiftBridgeErrorTag)
    }
    check(threwOnInvalid, "expected TkyTypedError for invalid slab")

    // TkyOwnedVal retain/take/release round-trip.
    let owned = TkyOwnedVal(takingOwnershipOf: tky_swift_e2e_make_non_slab_obj())
    let copyVal = owned.retainCopy()
    tky_swift_release(copyVal)
    let taken = owned.takeRaw()
    check(owned.isReleased, "expected owned.isReleased == true after takeRaw")
    tky_swift_release(taken)

    let afterLive = tky_swift_live_allocations()
    check(afterLive == 0, "expected 0 live allocations after slab tests, got \(afterLive)")
}

private func testBidirectionalAsync() async throws {
    // Direction 1: Tsukuyomi M:N fiber (background pthread) awaiting Swift async throws.
    tky_swift_e2e_register_handler(handleSwiftAsyncFromC)
    let box = FiberSuiteCompletionBox()
    let (runtimeRc, report) = await withCheckedContinuation { (cont: CheckedContinuation<(Int32, TkySwiftE2EFiberReport), Never>) in
        box.continuation = cont
        let started = tky_swift_e2e_start_fiber_suite(
            Unmanaged.passRetained(box).toOpaque(),
            fiberSuiteDone
        )
        if !started {
            fail("failed to start fiber runtime thread")
        }
    }

    check(runtimeRc == 0, "tky_runtime_run returned non-zero: \(runtimeRc)")
    check(report.ok, "fiber suite failed")
    check(report.fiber_ok_passed && report.ok_value == 127, "fiber ok test failed")
    check(report.fiber_slab_passed && report.slab_first_value == 314, "fiber slab return test failed")
    check(report.fiber_err_passed && report.err_tag == 900123, "fiber typed error test failed")
    check(report.fiber_cancel_passed, "fiber cancellation propagation test failed")
    check(report.fiber_token_mask_passed, "fiber cancel mask test failed")
    check(report.pthread_awaiter_passed, "pthread awaiter test failed")
    check(report.dup_callback_passed, "duplicate callback release test failed")
    check(report.early_free_passed, "early awaiter free test failed")

    print(
        "SWIFT_E2E_FIBER_TO_SWIFT=OK worker=\(report.worker_id) " +
        "ok=\(report.ok_value) slab0=\(report.slab_first_value) errTag=\(report.err_tag)"
    )

    // Direction 2a: Swift async throws awaiting C background pthread returning Int.
    let intVal = try await tkyAwaitCAsync { cont in
        tky_swift_e2e_c_async_int(21, cont)
    }
    check(tky_swift_val_as_int(intVal) == 210, "expected 210 from C async int")
    tky_swift_release(intVal)

    // Direction 2b: Swift async throws awaiting C background pthread returning zero-copy IBSL v1 slab.
    final class AddrBox: @unchecked Sendable {
        var rawAddr: UInt64 = 0
        var dataAddr: UInt64 = 0
    }
    let addrs = AddrBox()
    let slabVal = try await tkyAwaitCAsync { cont in
        tky_swift_e2e_c_async_slab(101, 202, 303, &addrs.rawAddr, &addrs.dataAddr, cont)
    }
    do {
        let slab = try TkySwiftSlab(takingOwnershipOf: slabVal)
        check(slab.headerAddress == addrs.rawAddr, "async slab header address mismatch")
        check(slab.dataAddress == addrs.dataAddr, "async slab data address mismatch")
        check(slab.dataAddress == slab.headerAddress + 64, "async slab offset mismatch")
        check(slab[0] == 101 && slab[1] == 202 && slab[2] == 303, "async slab contents mismatch")
    }

    // Direction 2c: Swift async throws catching and recovering from typed C error.
    var recoveredValue = 0
    do {
        let _ = try await tkyAwaitCAsync { cont in
            tky_swift_e2e_c_async_error(TkyTypedError.timeoutErrorTag, "c-timeout-boom", cont)
        }
        fail("expected typed error from C async error")
    } catch let err as TkyTypedError {
        check(err.tag == TkyTypedError.timeoutErrorTag, "expected timeout tag, got \(err.tag)")
        check(err.message == "c-timeout-boom", "unexpected error message: \(err.message)")
        recoveredValue = 7
    }
    check(recoveredValue == 7, "failed to recover from typed C error")

    // Direction 2d: Swift Task cancellation propagated to C background pthread.
    tky_swift_e2e_c_async_reset_flags()
    let cancelTask = Task { () -> Bool in
        do {
            let v = try await tkyAwaitCAsync { cont in
                tky_swift_e2e_c_async_cancellable(cont)
            }
            tky_swift_release(v)
            return false
        } catch is CancellationError {
            return true
        }
    }
    for _ in 0..<200 {
        if tky_swift_e2e_c_async_worker_started() {
            break
        }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    check(tky_swift_e2e_c_async_worker_started(), "C cancellable worker did not start")
    cancelTask.cancel()
    let sawSwiftCancel = try await cancelTask.value
    check(sawSwiftCancel, "Swift Task did not catch CancellationError")
    check(tky_swift_e2e_c_async_saw_cancel(), "C worker did not observe cancel token")

    print("SWIFT_E2E_SWIFT_TO_C=OK int=210 slab=101,202,303 errTag=\(TkyTypedError.timeoutErrorTag) cancelled=true")
}

@MainActor
private func runAppKitHostTestBody() throws -> (WeakRefHolder, [TkyHostEvent]) {
    var events: [TkyHostEvent] = []
    let holder = WeakRefHolder()

    let tree = TkyViewNode(
        id: 1,
        kind: .container,
        frame: TkyLayoutFrame(nodeId: 1, x: 0, y: 0, width: 800, height: 600),
        children: [
            TkyViewNode(
                id: 2,
                kind: .text,
                frame: TkyLayoutFrame(nodeId: 2, x: 10, y: 10, width: 200, height: 30),
                text: "Hello"
            ),
            TkyViewNode(
                id: 3,
                kind: .button,
                frame: TkyLayoutFrame(nodeId: 3, x: 10, y: 50, width: 120, height: 36),
                text: "Submit"
            ),
            TkyViewNode(
                id: 4,
                kind: .textInput,
                frame: TkyLayoutFrame(nodeId: 4, x: 10, y: 100, width: 240, height: 32),
                text: ""
            ),
        ]
    )

    let host = TkyAppKitHost(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    host.eventHandler = { event in
        events.append(event)
    }
    host.mount(tree: tree)

    guard let containerView = host.view(for: 1),
          let textView = host.view(for: 2),
          let buttonView = host.view(for: 3),
          let inputView = host.view(for: 4) else {
        fail("mounted AppKit views missing")
    }
    check(containerView.isFlipped, "TkyHostedNSView must be flipped")
    check(containerView.subviews.count == 3, "expected 3 child views under container")
    check(textView.textContent == "Hello", "unexpected textContent on node 2")

    holder.container = containerView
    holder.button = buttonView
    holder.input = inputView

    // Apply 5-word layout frames from zero-copy IBSL v1 slab.
    let frameWords: [Int64] = [
        1, 0, 0, 640, 480,
        2, 20, 16, 300, 28,
        3, 20, 60, 140, 40,
        4, 20, 116, 280, 34,
    ]
    let frameSlab = try TkySwiftSlab(values: frameWords)
    try host.applyLayoutFrames(from: frameSlab)
    check(containerView.frame == NSRect(x: 0, y: 0, width: 640, height: 480), "container frame mismatch")
    check(textView.frame == NSRect(x: 20, y: 16, width: 300, height: 28), "text frame mismatch")
    check(buttonView.frame == NSRect(x: 20, y: 60, width: 140, height: 40), "button frame mismatch")
    check(inputView.frame == NSRect(x: 20, y: 116, width: 280, height: 34), "input frame mismatch")

    // Malformed slab length must throw TkyTypedError.
    let badSlab = try TkySwiftSlab(values: [1, 2, 3, 4, 5, 6, 7])
    var badThrew = false
    do {
        try host.applyLayoutFrames(from: badSlab)
    } catch let err as TkyTypedError {
        badThrew = (err.tag == TkyTypedError.swiftBridgeErrorTag)
    }
    check(badThrew, "expected TkyTypedError on malformed layout frame slab")

    // Dispatch click, text input, and key events.
    check(host.dispatchClick(nodeId: 3), "dispatchClick returned false")
    check(host.dispatchText(nodeId: 4, text: "Tsukuyomi"), "dispatchText returned false")
    check(host.dispatchKey(nodeId: 4, key: "a", keyCode: 0), "dispatchKey returned false")
    check(inputView.textContent == "Tsukuyomi", "input textContent did not update")

    host.teardown()
    check(host.rootView.subviews.isEmpty, "rootView subviews not cleared on teardown")
    check(host.view(for: 3) == nil, "view lookup not cleared on teardown")

    return (holder, events)
}

@MainActor
private final class WeakRefHolder {
    weak var container: TkyHostedNSView?
    weak var button: TkyHostedNSView?
    weak var input: TkyHostedNSView?
}

private func testAppKitHeadlessHost() async throws {
    let expectedEvents: [TkyHostEvent] = [
        .click(nodeId: 3),
        .textChanged(nodeId: 4, text: "Tsukuyomi"),
        .keyDown(nodeId: 4, key: "a", keyCode: 0),
    ]
    let (holder, events) = try await MainActor.run {
        try autoreleasepool {
            try runAppKitHostTestBody()
        }
    }
    check(events == expectedEvents, "unexpected AppKit events: \(events)")

    await MainActor.run {
        check(holder.container == nil, "container view leaked (retain cycle)")
        check(holder.button == nil, "button view leaked (retain cycle)")
        check(holder.input == nil, "input view leaked (retain cycle)")
    }
    print("SWIFT_E2E_APPKIT_HOST=OK events=3 weakRefsCleared=true")
}

private struct OwnershipPlan: Decodable {
    struct Case: Decodable {
        struct Step: Decodable { let action: String }
        let id: String
        let steps: [Step]
    }
    let cases: [Case]
}

private func testOwnershipPlan() throws {
    let url = URL(fileURLWithPath: CommandLine.arguments[1])
    let plan = try JSONDecoder().decode(OwnershipPlan.self, from: Data(contentsOf: url))
    check(plan.cases.map(\.id) == ["release_once", "repeat_is_safe"], "missing ownership cases")
    for scenario in plan.cases {
        let baseline = tky_swift_live_allocations()
        var slab: TkySwiftSlab?
        for step in scenario.steps {
            switch step.action {
            case "acquire":
                slab = try TkySwiftSlab(values: [.min, .max])
                check(tky_swift_live_allocations() == baseline + 1, "slab allocation")
            case "release", "repeat_release":
                guard let slab else { fail("release without slab") }
                check(slab.isReleased == (step.action == "repeat_release"), "unexpected slab state")
                slab.release()
                check(slab.isReleased && slab.dataAddress == 0, "stale slab data")
                check(tky_swift_live_allocations() == baseline, "slab leak in \(scenario.id)")
            default: fail("unknown ownership action")
            }
        }
        check(slab?.isReleased == true, "incomplete ownership case")
    }
}

@MainActor
private func testDetachedClick() {
    // fslc testgen --target swift, HostLifecycle.scenario_cover_stale_click
    let steps: [(action: String, mounted: Bool, clicks: Int, detached: Bool)] = [
        ("mount", true, 0, false),
        ("click", true, 1, false),
        ("teardown", false, 1, true),
        ("stale_click", false, 1, true),
    ]
    let host = TkyAppKitHost()
    var clicks = 0
    host.eventHandler = { _ in clicks += 1 }
    var button: TkyHostedNSView?
    for step in steps {
        switch step.action {
        case "mount":
            let frame = TkyLayoutFrame(nodeId: 5, x: 0, y: 0, width: 10, height: 10)
            host.mount(tree: TkyViewNode(id: 5, kind: .button, frame: frame))
            button = host.view(for: 5)
        case "click": check(host.dispatchClick(nodeId: 5), "missing click")
        case "teardown": host.teardown()
        case "stale_click":
            check(!host.dispatchClick(nodeId: 5), "stale dispatch")
            button?.simulateClick()
        default: fail("unknown host action")
        }
        check((host.view(for: 5) != nil) == step.mounted, step.action)
        check(clicks == step.clicks, step.action)
        check((button?.superview == nil && button?.onClick == nil) == step.detached, step.action)
    }
}

@main
struct SwiftE2E {
    static func main() async {
        do {
            try testOwnershipPlan()
            testDetachedClick()
            try testZeroCopySlabAndPerceusRC()
            try await testBidirectionalAsync()
            try await testAppKitHeadlessHost()

            let finalLive = tky_swift_live_allocations()
            check(finalLive == 0, "memory leak detected: tky_live_allocations()=\(finalLive)")
            print("SWIFT_E2E_LIVE_ALLOCATIONS=\(finalLive)")
        } catch {
            fail("unexpected error: \(error)")
        }
    }
}
