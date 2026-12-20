import AppKit
import Foundation

private func fail(_ message: String) -> Never {
    fputs("DESKTOP_FAIL: \(message)\n", stderr)
    exit(1)
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fail(message)
    }
}

private func readOwnedTkyString(_ val: TkyVal) -> String {
    defer { tky_swift_release(val) }
    let len = tky_swift_str_len(val)
    if len == 0 { return "" }
    guard let cstr = tky_swift_str_cstr(val) else { return "" }
    let buf = UnsafeRawBufferPointer(start: cstr, count: len)
    return String(decoding: buf, as: UTF8.self)
}

private struct RawNode {
    let id: UInt64
    let parentId: Int64
    let kind: TkyViewNodeKind
    let text: String
    let testId: String
    let frame: TkyLayoutFrame
}

private func buildTree(nodesById: [UInt64: RawNode], childrenMap: [UInt64: [UInt64]], id: UInt64) -> TkyViewNode {
    let raw = nodesById[id]!
    let kids = (childrenMap[id] ?? []).map { buildTree(nodesById: nodesById, childrenMap: childrenMap, id: $0) }
    return TkyViewNode(id: raw.id, kind: raw.kind, frame: raw.frame, text: raw.text, children: kids)
}

@MainActor
private final class WeakViewRefs {
    var items: [WeakBox] = []
}

@MainActor
private final class WeakBox {
    weak var view: TkyHostedNSView?
    init(_ view: TkyHostedNSView) {
        self.view = view
    }
}

@MainActor
private func runAppKitScene(
    payload: [String: Any],
    frameSlab: TkySwiftSlab
) throws -> (WeakViewRefs, [TkyHostEvent], Int, String) {
    guard let rawNodes = payload["nodes"] as? [[String: Any]] else {
        fail("missing nodes array in snapshot")
    }
    var nodesById: [UInt64: RawNode] = [:]
    var childrenMap: [UInt64: [UInt64]] = [:]
    var rootIds: [UInt64] = []
    var testIdMap: [String: UInt64] = [:]

    for dict in rawNodes {
        let id = UInt64((dict["id"] as? NSNumber)?.int64Value ?? 0)
        let pid = (dict["parentId"] as? NSNumber)?.int64Value ?? -1
        let kindStr = dict["kind"] as? String ?? "container"
        let kind: TkyViewNodeKind
        switch kindStr {
        case "text": kind = .text
        case "button": kind = .button
        case "textInput": kind = .textInput
        default: kind = .container
        }
        let text = dict["text"] as? String ?? ""
        let testId = dict["testId"] as? String ?? ""
        let x = (dict["x"] as? NSNumber)?.doubleValue ?? 0
        let y = (dict["y"] as? NSNumber)?.doubleValue ?? 0
        let w = (dict["w"] as? NSNumber)?.doubleValue ?? 0
        let h = (dict["h"] as? NSNumber)?.doubleValue ?? 0
        let frame = TkyLayoutFrame(nodeId: id, x: x, y: y, width: w, height: h)
        nodesById[id] = RawNode(id: id, parentId: pid, kind: kind, text: text, testId: testId, frame: frame)
        if !testId.isEmpty {
            testIdMap[testId] = id
        }
        if pid >= 0 {
            let pKey = UInt64(pid)
            childrenMap[pKey, default: []].append(id)
        } else {
            rootIds.append(id)
        }
    }

    guard let rootId = rootIds.first else {
        fail("no root node emitted from Taffy/AppKit bridge")
    }

    let rootTree = buildTree(nodesById: nodesById, childrenMap: childrenMap, id: rootId)
    var events: [TkyHostEvent] = []
    let host = TkyAppKitHost(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
    host.eventHandler = { ev in
        events.append(ev)
    }
    host.mount(tree: rootTree)
    try host.applyLayoutFrames(from: frameSlab)

    guard let rootView = host.view(for: rootId) else {
        fail("mounted AppKit root view missing")
    }
    check(rootView.isFlipped, "TkyHostedNSView must be flipped")
    check(rootView.frame.width > 0 && rootView.frame.height > 0, "root frame must be non-zero")

    let weakRefs = WeakViewRefs()
    weakRefs.items.append(WeakBox(rootView))

    var geometrySummary = "root=\(Int(rootView.frame.width))x\(Int(rootView.frame.height))"
    if let titleId = testIdMap["detail-title"], let tv = host.view(for: titleId) {
        weakRefs.items.append(WeakBox(tv))
        geometrySummary += " title=(\(Int(tv.frame.minX)),\(Int(tv.frame.minY)),\(Int(tv.frame.width))x\(Int(tv.frame.height)))"
    }
    if let langBtnId = testIdMap["lang-toggle"], let bv = host.view(for: langBtnId) {
        weakRefs.items.append(WeakBox(bv))
        check(host.dispatchClick(nodeId: langBtnId), "dispatchClick on lang-toggle failed")
    }
    if let searchId = testIdMap["search-input"], let sv = host.view(for: searchId) {
        weakRefs.items.append(WeakBox(sv))
        check(host.dispatchText(nodeId: searchId, text: "pika"), "dispatchText on search-input failed")
        check(host.dispatchKey(nodeId: searchId, key: "Enter", keyCode: 36), "dispatchKey on search-input failed")
    }

    host.teardown()
    check(host.rootView.subviews.isEmpty, "rootView subviews must be cleared on teardown")
    check(host.view(for: rootId) == nil, "view lookup must be empty after teardown")
    return (weakRefs, events, rawNodes.count, geometrySummary)
}

@main
struct PokedexAppKit {
    static func main() async {
        let mode = CommandLine.arguments.contains("--offline") ? "offline" : "live"
        var jsonVal = tky_swift_val_unit()
        var slabVal = tky_swift_val_unit()
        let ok = mode.withCString { cMode in
            tky_pokedex_desktop_run(cMode, &jsonVal, &slabVal)
        }
        check(ok, "tky_pokedex_desktop_run failed")

        let jsonStr = readOwnedTkyString(jsonVal)
        guard let data = jsonStr.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            tky_swift_release(slabVal)
            fail("invalid JSON from buildDesktopSnapshot")
        }
        check((payload["ok"] as? Bool) == true, "buildDesktopSnapshot error: \(payload["error"] ?? "unknown")")
        check(((payload["webViewCount"] as? NSNumber)?.intValue ?? -1) == 0, "WebView usage detected")
        check(((payload["layoutHandles"] as? NSNumber)?.intValue ?? -1) == 0, "Taffy layout handle leak detected")

        let frameSlab: TkySwiftSlab
        do {
            frameSlab = try TkySwiftSlab(takingOwnershipOf: slabVal)
        } catch {
            fail("TkySwiftSlab error: \(error)")
        }
        let slabWordCount = frameSlab.count
        check(slabWordCount > 0 && slabWordCount % 5 == 0, "frameSlab must hold 5-word records")

        let (weakRefs, events, nodeCount, geom) = try! await MainActor.run {
            try autoreleasepool {
                try runAppKitScene(payload: payload, frameSlab: frameSlab)
            }
        }
        frameSlab.release()
        check(frameSlab.isReleased, "frameSlab must be released")
        check(events.count == 3, "expected 3 AppKit events (click/text/key), got \(events.count)")

        await MainActor.run {
            for box in weakRefs.items {
                check(box.view == nil, "AppKit NSView retain cycle detected")
            }
        }

        let pika = payload["pikachu"] as? [String: Any] ?? [:]
        let stats = pika["stats"] as? [String: Any] ?? [:]
        let live = tky_swift_live_allocations()
        check(live == 0, "expected live_allocations == 0, got \(live)")

        print("=== Target 2: Desktop (macOS AppKit TkyAppKitHost + Swift 6.3 + Taffy) [\(mode)] ===")
        print("PokéAPI: fetched=\(payload["fetchedCount"] ?? 0) (total=\(payload["apiTotalCount"] ?? 0)), hydrated=\(payload["hydratedEntriesCount"] ?? 0), httpCalls=\(payload["httpCalls"] ?? 0)")
        print("Pikachu: \(pika["dexNumber"] ?? "") \(pika["nameJa"] ?? "") (\(pika["nameEn"] ?? "")) | \(pika["genusJa"] ?? "") | \(pika["height"] ?? "") / \(pika["weight"] ?? "")")
        print("Flavor(JA): \(pika["flavorJa"] ?? "")")
        print("Stats: HP=\(stats["hp"] ?? 0) ATK=\(stats["attack"] ?? 0) DEF=\(stats["defense"] ?? 0) SPA=\(stats["spAtk"] ?? 0) SPD=\(stats["spDef"] ?? 0) SPE=\(stats["speed"] ?? 0) TOTAL=\(pika["total"] ?? 0)")
        print("AppKit: nodes=\(nodeCount) commands=\(payload["commandCount"] ?? 0) slabFrames=\(slabWordCount / 5) (\(slabWordCount) words) events=\(events.count) webViewCount=0 \(geom) weakRefsCleared=true")
        print("DESKTOP_LIVE_ALLOCATIONS=\(live)")
    }
}
