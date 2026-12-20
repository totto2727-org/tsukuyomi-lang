import AppKit
import Foundation

// MARK: - Error / Assertion Helpers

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

// MARK: - Palette & Styling Helpers

@MainActor
private enum Theme {
    static let slate950 = NSColor(srgbRed: 2 / 255, green: 6 / 255, blue: 23 / 255, alpha: 1)
    static let slate900 = NSColor(srgbRed: 15 / 255, green: 23 / 255, blue: 42 / 255, alpha: 1)
    static let slate850 = NSColor(srgbRed: 22 / 255, green: 31 / 255, blue: 50 / 255, alpha: 1)
    static let slate800 = NSColor(srgbRed: 30 / 255, green: 41 / 255, blue: 59 / 255, alpha: 1)
    static let slate700 = NSColor(srgbRed: 51 / 255, green: 65 / 255, blue: 85 / 255, alpha: 1)
    static let slate600 = NSColor(srgbRed: 71 / 255, green: 85 / 255, blue: 105 / 255, alpha: 1)
    static let slate500 = NSColor(srgbRed: 100 / 255, green: 116 / 255, blue: 139 / 255, alpha: 1)
    static let slate400 = NSColor(srgbRed: 148 / 255, green: 163 / 255, blue: 184 / 255, alpha: 1)
    static let slate300 = NSColor(srgbRed: 203 / 255, green: 213 / 255, blue: 225 / 255, alpha: 1)
    static let slate200 = NSColor(srgbRed: 226 / 255, green: 232 / 255, blue: 240 / 255, alpha: 1)
    static let slate100 = NSColor(srgbRed: 241 / 255, green: 245 / 255, blue: 249 / 255, alpha: 1)
    static let amber500 = NSColor(srgbRed: 245 / 255, green: 158 / 255, blue: 11 / 255, alpha: 1)
    static let amber400 = NSColor(srgbRed: 251 / 255, green: 191 / 255, blue: 36 / 255, alpha: 1)
    static let emerald500 = NSColor(srgbRed: 16 / 255, green: 185 / 255, blue: 129 / 255, alpha: 1)
    static let emerald400 = NSColor(srgbRed: 52 / 255, green: 211 / 255, blue: 153 / 255, alpha: 1)
    static let orange500 = NSColor(srgbRed: 249 / 255, green: 115 / 255, blue: 22 / 255, alpha: 1)
    static let sky500 = NSColor(srgbRed: 14 / 255, green: 165 / 255, blue: 233 / 255, alpha: 1)
    static let indigo500 = NSColor(srgbRed: 99 / 255, green: 102 / 255, blue: 241 / 255, alpha: 1)
    static let pink500 = NSColor(srgbRed: 236 / 255, green: 72 / 255, blue: 153 / 255, alpha: 1)
    static let red400 = NSColor(srgbRed: 248 / 255, green: 113 / 255, blue: 113 / 255, alpha: 1)

    static func typeColor(_ typeName: String) -> NSColor {
        switch typeName.lowercased() {
        case "all": return amber500
        case "grass": return NSColor(srgbRed: 16 / 255, green: 185 / 255, blue: 129 / 255, alpha: 1)
        case "fire": return NSColor(srgbRed: 249 / 255, green: 115 / 255, blue: 22 / 255, alpha: 1)
        case "water": return NSColor(srgbRed: 14 / 255, green: 165 / 255, blue: 233 / 255, alpha: 1)
        case "electric": return NSColor(srgbRed: 234 / 255, green: 179 / 255, blue: 8 / 255, alpha: 1)
        case "normal": return NSColor(srgbRed: 148 / 255, green: 163 / 255, blue: 184 / 255, alpha: 1)
        case "psychic": return NSColor(srgbRed: 236 / 255, green: 72 / 255, blue: 153 / 255, alpha: 1)
        case "poison": return NSColor(srgbRed: 139 / 255, green: 92 / 255, blue: 246 / 255, alpha: 1)
        case "flying": return NSColor(srgbRed: 129 / 255, green: 140 / 255, blue: 248 / 255, alpha: 1)
        case "bug": return NSColor(srgbRed: 132 / 255, green: 204 / 255, blue: 22 / 255, alpha: 1)
        case "ground": return NSColor(srgbRed: 217 / 255, green: 119 / 255, blue: 6 / 255, alpha: 1)
        case "rock": return NSColor(srgbRed: 168 / 255, green: 162 / 255, blue: 158 / 255, alpha: 1)
        case "fairy": return NSColor(srgbRed: 244 / 255, green: 114 / 255, blue: 182 / 255, alpha: 1)
        case "fighting": return NSColor(srgbRed: 239 / 255, green: 68 / 255, blue: 68 / 255, alpha: 1)
        case "ice": return NSColor(srgbRed: 34 / 255, green: 211 / 255, blue: 238 / 255, alpha: 1)
        case "ghost": return NSColor(srgbRed: 99 / 255, green: 102 / 255, blue: 241 / 255, alpha: 1)
        case "dragon": return NSColor(srgbRed: 124 / 255, green: 58 / 255, blue: 237 / 255, alpha: 1)
        case "steel": return NSColor(srgbRed: 100 / 255, green: 116 / 255, blue: 139 / 255, alpha: 1)
        case "dark": return NSColor(srgbRed: 71 / 255, green: 85 / 255, blue: 105 / 255, alpha: 1)
        default: return slate600
        }
    }

    static func typeForeground(_ typeName: String) -> NSColor {
        switch typeName.lowercased() {
        case "poison", "ghost", "dragon", "dark", "steel", "fighting":
            return slate100
        default:
            return slate950
        }
    }

    static func statColor(_ key: String) -> NSColor {
        switch key {
        case "hp": return emerald500
        case "attack": return orange500
        case "defense": return amber400
        case "spAtk": return sky500
        case "spDef": return indigo500
        default: return pink500
        }
    }

    static func makeLabel(
        _ text: String = "",
        size: CGFloat = 13,
        weight: NSFont.Weight = .regular,
        color: NSColor = slate100,
        monospaced: Bool = false,
        wraps: Bool = false
    ) -> NSTextField {
        let field = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        field.font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.drawsBackground = false
        field.isBezeled = false
        field.isEditable = false
        field.isSelectable = false
        field.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        if wraps {
            field.maximumNumberOfLines = 0
        }
        return field
    }
}

@MainActor
private func styleLayer(
    _ view: NSView,
    fill: NSColor,
    border: NSColor? = nil,
    borderWidth: CGFloat = 1,
    cornerRadius: CGFloat = 10
) {
    view.wantsLayer = true
    guard let layer = view.layer else { return }
    layer.backgroundColor = fill.cgColor
    layer.cornerRadius = cornerRadius
    if let border {
        layer.borderColor = border.cgColor
        layer.borderWidth = borderWidth
    } else {
        layer.borderWidth = 0
    }
}

// MARK: - View Model & Session Client

private struct PokemonStatsVM: Decodable, Sendable {
    let hp: Int
    let attack: Int
    let defense: Int
    let spAtk: Int
    let spDef: Int
    let speed: Int
}

private struct PokemonDetailVM: Decodable, Sendable {
    let id: Int
    let dexNumber: String
    let slug: String
    let nameJa: String
    let nameEn: String
    let genusJa: String
    let genusEn: String
    let flavorJa: String
    let flavorEn: String
    let height: String
    let weight: String
    let types: [String]
    let abilities: [String]
    let spriteUrl: String
    let stats: PokemonStatsVM
    let total: Int
}

private struct PokemonListItemVM: Decodable, Sendable {
    let id: Int
    let dexNumber: String
    let slug: String
    let nameJa: String
    let nameEn: String
    let displayName: String
    let hydrated: Bool
    let types: [String]
}

private struct LayoutNodeVM: Decodable, Sendable {
    let id: UInt64
    let parentId: Int64
    let kind: String
    let text: String
    let testId: String
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

private struct PokedexSnapshot: Decodable, Sendable {
    let ok: Bool
    let mode: String
    let isOffline: Bool
    let apiTotalCount: Int
    let catalogCount: Int
    let filteredCount: Int
    let hydratedEntriesCount: Int
    let httpCalls: Int
    let cacheEntries: Int
    let commandCount: Int
    let embeddedBrowserCount: Int
    let layoutHandles: Int
    let frameWordCount: Int
    let viewportWidth: Int
    let viewportHeight: Int
    let searchQuery: String
    let activeType: String
    let lang: String
    let selectedId: Int
    let statusText: String
    let lastError: String
    let filterTypes: [String]
    let filteredItems: [PokemonListItemVM]
    let selected: PokemonDetailVM?
    let selectedHydrated: Bool
    let nodes: [LayoutNodeVM]

    enum CodingKeys: String, CodingKey {
        case ok, mode, isOffline, apiTotalCount, catalogCount, filteredCount
        case hydratedEntriesCount, httpCalls, cacheEntries, commandCount
        case embeddedBrowserCount = "webViewCount"
        case layoutHandles, frameWordCount, viewportWidth, viewportHeight
        case searchQuery, activeType, lang, selectedId, statusText, lastError
        case filterTypes, filteredItems, selected, selectedHydrated, nodes
    }
}

private struct TaffyFrameSummary: Sendable {
    let frameCount: Int
    let wordCount: Int
    let slabVersion: UInt32
    let framesByTestId: [String: CGRect]
}

private struct SessionPayload: Sendable {
    let snapshot: PokedexSnapshot
    let layout: TaffyFrameSummary
}

private enum SessionClientError: Error, CustomStringConvertible {
    case initFailed
    case closed
    case bridgeCallFailed(String)
    case invalidPayload(String)

    var description: String {
        switch self {
        case .initFailed: return "Failed to initialize Tsukuyomi desktop session"
        case .closed: return "Desktop session is closed"
        case .bridgeCallFailed(let op): return "Bridge call failed: \(op)"
        case .invalidPayload(let msg): return "Invalid session payload: \(msg)"
        }
    }
}

private func decodeSessionPayload(jsonVal: TkyVal, slabVal: TkyVal) throws -> SessionPayload {
    let jsonStr = readOwnedTkyString(jsonVal)
    let slab: TkySwiftSlab
    do {
        slab = try TkySwiftSlab(takingOwnershipOf: slabVal)
    } catch {
        throw SessionClientError.invalidPayload("IBSL v1 slab error: \(error)")
    }
    defer { slab.release() }

    guard slab.version == 1 else {
        throw SessionClientError.invalidPayload("expected IBSL v1, got v\(slab.version)")
    }
    guard slab.count > 0 && slab.count % 5 == 0 else {
        throw SessionClientError.invalidPayload("frame slab word count must be positive multiple of 5 (got \(slab.count))")
    }

    var framesByNodeId: [UInt64: CGRect] = [:]
    let buf = slab.int64Buffer
    var idx = 0
    while idx < buf.count {
        let nid = UInt64(bitPattern: buf[idx])
        let x = Double(buf[idx + 1])
        let y = Double(buf[idx + 2])
        let w = Double(buf[idx + 3])
        let h = Double(buf[idx + 4])
        framesByNodeId[nid] = CGRect(x: x, y: y, width: w, height: h)
        idx += 5
    }

    guard let data = jsonStr.data(using: .utf8) else {
        throw SessionClientError.invalidPayload("UTF-8 encoding failed")
    }
    let snapshot: PokedexSnapshot
    do {
        snapshot = try JSONDecoder().decode(PokedexSnapshot.self, from: data)
    } catch {
        throw SessionClientError.invalidPayload("JSON decode failed: \(error)")
    }

    var byTestId: [String: CGRect] = [:]
    for node in snapshot.nodes where !node.testId.isEmpty {
        if let rect = framesByNodeId[node.id] {
            byTestId[node.testId] = rect
        } else {
            byTestId[node.testId] = CGRect(x: node.x, y: node.y, width: node.w, height: node.h)
        }
    }

    let summary = TaffyFrameSummary(
        frameCount: buf.count / 5,
        wordCount: buf.count,
        slabVersion: slab.version,
        framesByTestId: byTestId
    )
    return SessionPayload(snapshot: snapshot, layout: summary)
}

private final class PokedexSessionClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.tsukuyomi.pokedex.session", qos: .userInitiated)
    private var handle: OpaquePointer?
    private var isClosed = false

    func start(mode: String) async throws -> SessionPayload {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if isClosed {
                    continuation.resume(throwing: SessionClientError.closed)
                    return
                }
                let created = mode.withCString { cMode in
                    tky_pokedex_session_init(cMode)
                }
                guard let created else {
                    continuation.resume(throwing: SessionClientError.initFailed)
                    return
                }
                handle = created
                do {
                    let payload = try self.fetchSnapshotLocked()
                    continuation.resume(returning: payload)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func selectPokemon(_ id: Int) async throws -> SessionPayload {
        try await performLocked(op: "select_pokemon") { ptr, outJson, outSlab in
            tky_pokedex_session_select_pokemon(ptr, Int64(id), outJson, outSlab)
        }
    }

    func setSearch(_ query: String) async throws -> SessionPayload {
        try await performLocked(op: "set_search") { ptr, outJson, outSlab in
            query.withCString { cQuery in
                tky_pokedex_session_set_search(ptr, cQuery, outJson, outSlab)
            }
        }
    }

    func setTypeFilter(_ typeName: String) async throws -> SessionPayload {
        try await performLocked(op: "set_type_filter") { ptr, outJson, outSlab in
            typeName.withCString { cType in
                tky_pokedex_session_set_type_filter(ptr, cType, outJson, outSlab)
            }
        }
    }

    func toggleLang() async throws -> SessionPayload {
        try await performLocked(op: "toggle_lang") { ptr, outJson, outSlab in
            tky_pokedex_session_toggle_lang(ptr, outJson, outSlab)
        }
    }

    func setViewport(width: Int, height: Int) async throws -> SessionPayload {
        try await performLocked(op: "set_viewport") { ptr, outJson, outSlab in
            tky_pokedex_session_set_viewport(ptr, Int64(width), Int64(height), outJson, outSlab)
        }
    }

    func closeSync() {
        queue.sync {
            if isClosed { return }
            isClosed = true
            if let ptr = handle {
                handle = nil
                tky_pokedex_session_close(ptr)
            }
        }
    }

    private func fetchSnapshotLocked() throws -> SessionPayload {
        guard let ptr = handle else {
            throw SessionClientError.closed
        }
        var jsonVal = tky_swift_val_unit()
        var slabVal = tky_swift_val_unit()
        let ok = tky_pokedex_session_get_snapshot(ptr, &jsonVal, &slabVal)
        guard ok else {
            tky_swift_release(jsonVal)
            tky_swift_release(slabVal)
            throw SessionClientError.bridgeCallFailed("get_snapshot")
        }
        return try decodeSessionPayload(jsonVal: jsonVal, slabVal: slabVal)
    }

    private func performLocked(
        op: String,
        body: @escaping @Sendable (OpaquePointer, UnsafeMutablePointer<TkyVal>, UnsafeMutablePointer<TkyVal>) -> Bool
    ) async throws -> SessionPayload {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !isClosed, let ptr = handle else {
                    continuation.resume(throwing: SessionClientError.closed)
                    return
                }
                var jsonVal = tky_swift_val_unit()
                var slabVal = tky_swift_val_unit()
                let ok = body(ptr, &jsonVal, &slabVal)
                guard ok else {
                    tky_swift_release(jsonVal)
                    tky_swift_release(slabVal)
                    continuation.resume(throwing: SessionClientError.bridgeCallFailed(op))
                    return
                }
                do {
                    let payload = try decodeSessionPayload(jsonVal: jsonVal, slabVal: slabVal)
                    continuation.resume(returning: payload)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - Smoke Test Mode (Headless, Non-Blocking)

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

private func runSessionStep(
    _ ptr: OpaquePointer,
    op: String,
    call: (OpaquePointer, UnsafeMutablePointer<TkyVal>, UnsafeMutablePointer<TkyVal>) -> Bool
) -> SessionPayload {
    var jsonVal = tky_swift_val_unit()
    var slabVal = tky_swift_val_unit()
    let ok = call(ptr, &jsonVal, &slabVal)
    check(ok, "session \(op) failed")
    do {
        let payload = try decodeSessionPayload(jsonVal: jsonVal, slabVal: slabVal)
        check(payload.snapshot.ok, "session \(op) returned ok=false")
        check(payload.snapshot.embeddedBrowserCount == 0, "session \(op) detected embedded browser view")
        check(payload.snapshot.layoutHandles == 0, "session \(op) leaked layout handles")
        return payload
    } catch {
        fail("session \(op) decode failed: \(error)")
    }
}

private func runSessionAbiVerification(mode: String) -> String {
    guard let ptr = mode.withCString({ tky_pokedex_session_init($0) }) else {
        fail("tky_pokedex_session_init failed")
    }
    defer { tky_pokedex_session_close(ptr) }

    let snap0 = runSessionStep(ptr, op: "get_snapshot") { p, j, s in
        tky_pokedex_session_get_snapshot(p, j, s)
    }
    if mode == "live" && snap0.snapshot.mode == "live" {
        check(snap0.snapshot.catalogCount >= 20, "live session expected >= 20 catalog items, got \(snap0.snapshot.catalogCount)")
    } else {
        check(snap0.snapshot.catalogCount >= 6, "session expected >= 6 catalog items, got \(snap0.snapshot.catalogCount)")
    }

    let snapEn = runSessionStep(ptr, op: "toggle_lang(EN)") { p, j, s in
        tky_pokedex_session_toggle_lang(p, j, s)
    }
    check(snapEn.snapshot.lang == "EN", "expected lang=EN after toggle")

    let snapJa = runSessionStep(ptr, op: "toggle_lang(JA)") { p, j, s in
        tky_pokedex_session_toggle_lang(p, j, s)
    }
    check(snapJa.snapshot.lang == "JA", "expected lang=JA after second toggle")

    let snapSearch = runSessionStep(ptr, op: "set_search(pika)") { p, j, s in
        "pika".withCString { tky_pokedex_session_set_search(p, $0, j, s) }
    }
    check(snapSearch.snapshot.filteredCount == 1, "expected 1 match for pika, got \(snapSearch.snapshot.filteredCount)")

    _ = runSessionStep(ptr, op: "set_search(clear)") { p, j, s in
        "".withCString { tky_pokedex_session_set_search(p, $0, j, s) }
    }

    let snapElec = runSessionStep(ptr, op: "set_type_filter(electric)") { p, j, s in
        "electric".withCString { tky_pokedex_session_set_type_filter(p, $0, j, s) }
    }
    check(snapElec.snapshot.filteredCount >= 1, "expected electric filter match")

    _ = runSessionStep(ptr, op: "set_type_filter(all)") { p, j, s in
        "all".withCString { tky_pokedex_session_set_type_filter(p, $0, j, s) }
    }

    let targetLazyId: Int64 = (snap0.snapshot.mode == "live") ? 2 : 151
    let snapSel = runSessionStep(ptr, op: "select_pokemon(\(targetLazyId))") { p, j, s in
        tky_pokedex_session_select_pokemon(p, targetLazyId, j, s)
    }
    check(snapSel.snapshot.selectedId == Int(targetLazyId), "expected selectedId=\(targetLazyId)")
    check(snapSel.snapshot.selectedHydrated, "expected selected pokemon #\(targetLazyId) to be hydrated")
    if snap0.snapshot.mode == "live" {
        check(snapSel.snapshot.httpCalls > snap0.snapshot.httpCalls, "expected lazy fetch HTTP call increase for #\(targetLazyId)")
    }

    let snapVp = runSessionStep(ptr, op: "set_viewport") { p, j, s in
        tky_pokedex_session_set_viewport(p, 1280, 820, j, s)
    }
    check(snapVp.snapshot.viewportWidth == 1280 && snapVp.snapshot.viewportHeight == 820, "expected viewport 1280x820")

    return "SessionABI: mode=\(snap0.snapshot.mode) catalog=\(snap0.snapshot.catalogCount) hydrated=\(snapSel.snapshot.hydratedEntriesCount) lazyId=#\(targetLazyId) httpCalls=\(snap0.snapshot.httpCalls)->\(snapSel.snapshot.httpCalls) slabFrames=\(snapVp.layout.frameCount) (IBSLv\(snapVp.layout.slabVersion)) layoutHandles=0"
}

@MainActor
private func runSmokeAndExit() {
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
    check(((payload["webViewCount"] as? NSNumber)?.intValue ?? -1) == 0, "unexpected embedded view usage detected")
    check(((payload["layoutHandles"] as? NSNumber)?.intValue ?? -1) == 0, "Taffy layout handle leak detected")

    let frameSlab: TkySwiftSlab
    do {
        frameSlab = try TkySwiftSlab(takingOwnershipOf: slabVal)
    } catch {
        fail("TkySwiftSlab error: \(error)")
    }
    let slabWordCount = frameSlab.count
    check(slabWordCount > 0 && slabWordCount % 5 == 0, "frameSlab must hold 5-word records")

    let (weakRefs, events, nodeCount, geom): (WeakViewRefs, [TkyHostEvent], Int, String)
    do {
        (weakRefs, events, nodeCount, geom) = try autoreleasepool {
            try runAppKitScene(payload: payload, frameSlab: frameSlab)
        }
    } catch {
        fail("AppKit scene error: \(error)")
    }
    frameSlab.release()
    check(frameSlab.isReleased, "frameSlab must be released")
    check(events.count == 3, "expected 3 AppKit events (click/text/key), got \(events.count)")

    for box in weakRefs.items {
        check(box.view == nil, "AppKit NSView retain cycle detected")
    }

    let sessionSummary = runSessionAbiVerification(mode: mode)

    let pika = payload["pikachu"] as? [String: Any] ?? [:]
    let stats = pika["stats"] as? [String: Any] ?? [:]
    let live = tky_swift_live_allocations()
    check(live == 0, "expected live_allocations == 0, got \(live)")

    print("=== Target 2: Desktop (macOS AppKit TkyAppKitHost + Swift 6.3 + Taffy) [\(mode)] ===")
    print("PokéAPI: fetched=\(payload["fetchedCount"] ?? 0) (total=\(payload["apiTotalCount"] ?? 0)), hydrated=\(payload["hydratedEntriesCount"] ?? 0), httpCalls=\(payload["httpCalls"] ?? 0)")
    print("Pikachu: \(pika["dexNumber"] ?? "") \(pika["nameJa"] ?? "") (\(pika["nameEn"] ?? "")) | \(pika["genusJa"] ?? "") | \(pika["height"] ?? "") / \(pika["weight"] ?? "")")
    print("Flavor(JA): \(pika["flavorJa"] ?? "")")
    print("Stats: HP=\(stats["hp"] ?? 0) ATK=\(stats["attack"] ?? 0) DEF=\(stats["defense"] ?? 0) SPA=\(stats["spAtk"] ?? 0) SPD=\(stats["spDef"] ?? 0) SPE=\(stats["speed"] ?? 0) TOTAL=\(pika["total"] ?? 0)")
    print("AppKit: nodes=\(nodeCount) commands=\(payload["commandCount"] ?? 0) slabFrames=\(slabWordCount / 5) (\(slabWordCount) words) events=\(events.count) nativeOnly=true \(geom) weakRefsCleared=true")
    print(sessionSummary)
    print("DESKTOP_LIVE_ALLOCATIONS=\(live)")
}

// MARK: - Native AppKit GUI Components

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class PokedexWindow: NSWindow {
    var onNavigateDelta: ((Int) -> Void)?
    var onToggleLangKey: (() -> Void)?
    var onFocusSearchKey: (() -> Void)?
    var onEscapeKey: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: // Down Arrow
            onNavigateDelta?(1)
        case 126: // Up Arrow
            onNavigateDelta?(-1)
        case 53: // Escape
            onEscapeKey?()
        default:
            let ch = event.charactersIgnoringModifiers ?? ""
            if ch == "/" {
                onFocusSearchKey?()
            } else if ch == "l" || ch == "L" {
                onToggleLangKey?()
            } else {
                super.keyDown(with: event)
            }
        }
    }
}

@MainActor
private final class PillBadgeView: NSView {
    override var isFlipped: Bool { true }
    private let label: NSTextField

    init(text: String, fill: NSColor, textColor: NSColor, fontSize: CGFloat = 10, weight: NSFont.Weight = .bold) {
        self.label = Theme.makeLabel(text, size: fontSize, weight: weight, color: textColor)
        super.init(frame: .zero)
        styleLayer(self, fill: fill, cornerRadius: 9)
        label.alignment = .center
        addSubview(label)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func update(text: String, fill: NSColor, textColor: NSColor) {
        label.stringValue = text
        label.textColor = textColor
        styleLayer(self, fill: fill, cornerRadius: max(6, bounds.height / 2))
        needsLayout = true
    }

    func preferredSize(minWidth: CGFloat = 40, horizontalPad: CGFloat = 10, height: CGFloat = 19) -> NSSize {
        let size = label.intrinsicContentSize
        return NSSize(width: max(minWidth, ceil(size.width) + horizontalPad * 2), height: height)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let textH = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 4, y: floor((bounds.height - textH) / 2), width: max(0, bounds.width - 8), height: textH)
    }
}

@MainActor
private final class FilterPillButton: NSButton {
    let typeKey: String
    private var isActivePill = false

    init(typeKey: String, title: String) {
        self.typeKey = typeKey
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        bezelStyle = .rounded
        setButtonType(.momentaryChange)
        font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        focusRingType = .none
        applyActive(false)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func applyActive(_ active: Bool) {
        isActivePill = active
        let accent = Theme.typeColor(typeKey)
        let fg: NSColor
        let bg: NSColor
        let border: NSColor
        if active {
            bg = accent
            fg = Theme.typeForeground(typeKey)
            border = NSColor.white.withAlphaComponent(0.35)
        } else {
            bg = Theme.slate800
            fg = Theme.slate300
            border = Theme.slate700
        }
        styleLayer(self, fill: bg, border: border, borderWidth: active ? 1.5 : 1, cornerRadius: 12)
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .foregroundColor: fg,
                .font: NSFont.systemFont(ofSize: 11, weight: active ? .bold : .medium)
            ]
        )
    }

    func preferredWidth() -> CGFloat {
        let measured = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .bold)]).width
        return max(44, ceil(measured) + 20)
    }
}

@MainActor
private final class PokemonRowView: NSView {
    override var isFlipped: Bool { true }

    let item: PokemonListItemVM
    private let selected: Bool
    private let accentBar = FlippedView()
    private let dexLabel: NSTextField
    private let nameLabel: NSTextField
    private let subLabel: NSTextField
    private var pillViews: [PillBadgeView] = []
    private let onSelect: (Int) -> Void

    init(item: PokemonListItemVM, selected: Bool, lang: String, onSelect: @escaping (Int) -> Void) {
        self.item = item
        self.selected = selected
        self.onSelect = onSelect
        let primaryName = (lang == "EN") ? item.nameEn : item.nameJa
        let secondaryName = item.hydrated ? ((lang == "EN") ? item.nameJa : item.nameEn) : "Tap to fetch live"
        self.dexLabel = Theme.makeLabel(item.dexNumber, size: 11, weight: .bold, color: selected ? Theme.amber400 : Theme.slate400, monospaced: true)
        self.nameLabel = Theme.makeLabel(primaryName, size: 13.5, weight: selected ? .bold : .semibold, color: selected ? Theme.slate100 : Theme.slate200)
        self.subLabel = Theme.makeLabel(secondaryName, size: 10.5, weight: .regular, color: selected ? Theme.slate300 : Theme.slate500)
        super.init(frame: .zero)

        let primaryType = item.types.first ?? "normal"
        let accentColor = item.hydrated ? Theme.typeColor(primaryType) : Theme.slate600
        styleLayer(
            self,
            fill: selected ? Theme.slate800 : Theme.slate950.withAlphaComponent(0.65),
            border: selected ? accentColor.withAlphaComponent(0.75) : Theme.slate800,
            borderWidth: selected ? 1.5 : 1,
            cornerRadius: 10
        )

        styleLayer(accentBar, fill: selected ? accentColor : .clear, cornerRadius: 2)
        addSubview(accentBar)
        addSubview(dexLabel)
        addSubview(nameLabel)
        addSubview(subLabel)

        if item.hydrated {
            for t in item.types.prefix(2) {
                let badge = PillBadgeView(
                    text: t.capitalized,
                    fill: Theme.typeColor(t),
                    textColor: Theme.typeForeground(t),
                    fontSize: 9.5,
                    weight: .bold
                )
                pillViews.append(badge)
                addSubview(badge)
            }
        } else {
            let liveBadge = PillBadgeView(
                text: "Live",
                fill: Theme.slate800,
                textColor: Theme.slate400,
                fontSize: 9.5,
                weight: .semibold
            )
            styleLayer(liveBadge, fill: Theme.slate800, border: Theme.slate700, borderWidth: 1, cornerRadius: 9)
            pillViews.append(liveBadge)
            addSubview(liveBadge)
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func mouseDown(with event: NSEvent) {
        onSelect(item.id)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        accentBar.frame = NSRect(x: 5, y: 10, width: 3.5, height: max(0, h - 20))
        dexLabel.frame = NSRect(x: 15, y: 9, width: 48, height: 16)

        var rightX = w - 10
        for badge in pillViews.reversed() {
            let sz = badge.preferredSize(minWidth: 38, horizontalPad: 7, height: 18)
            rightX -= sz.width
            badge.frame = NSRect(x: rightX, y: floor((h - sz.height) / 2), width: sz.width, height: sz.height)
            rightX -= 4
        }

        let nameX: CGFloat = 65
        let nameW = max(60, rightX - nameX - 4)
        nameLabel.frame = NSRect(x: nameX, y: 8, width: nameW, height: 18)
        subLabel.frame = NSRect(x: nameX, y: 27, width: nameW, height: 15)
    }
}

@MainActor
private final class StatBarRowView: NSView {
    override var isFlipped: Bool { true }
    private let keyLabel: NSTextField
    private let valueLabel: NSTextField
    private let trackView = FlippedView()
    private let fillView = FlippedView()
    private let barColor: NSColor
    private var currentValue: Int = 0

    init(title: String, statKey: String) {
        self.barColor = Theme.statColor(statKey)
        self.keyLabel = Theme.makeLabel(title, size: 11.5, weight: .bold, color: Theme.slate400, monospaced: true)
        self.valueLabel = Theme.makeLabel("0", size: 12.5, weight: .bold, color: Theme.slate100, monospaced: true)
        valueLabel.alignment = .right
        super.init(frame: .zero)
        styleLayer(trackView, fill: Theme.slate800, cornerRadius: 5)
        styleLayer(fillView, fill: barColor, cornerRadius: 5)
        addSubview(keyLabel)
        addSubview(valueLabel)
        addSubview(trackView)
        trackView.addSubview(fillView)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setValue(_ val: Int) {
        currentValue = max(0, min(255, val))
        valueLabel.stringValue = "\(val)"
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        keyLabel.frame = NSRect(x: 0, y: floor((h - 16) / 2), width: 42, height: 16)
        valueLabel.frame = NSRect(x: 44, y: floor((h - 16) / 2), width: 38, height: 16)
        let trackX: CGFloat = 94
        let trackW = max(20, bounds.width - trackX)
        let trackH: CGFloat = 11
        trackView.frame = NSRect(x: trackX, y: floor((h - trackH) / 2), width: trackW, height: trackH)
        let ratio = CGFloat(currentValue) / 255.0
        let fillW = currentValue > 0 ? max(6, round(trackW * ratio)) : 0
        fillView.frame = NSRect(x: 0, y: 0, width: fillW, height: trackH)
        trackView.layer?.cornerRadius = trackH / 2
        fillView.layer?.cornerRadius = trackH / 2
    }
}

@MainActor
private final class InfoCardView: NSView {
    override var isFlipped: Bool { true }
    private let captionLabel: NSTextField
    private let valueLabel: NSTextField

    init(caption: String) {
        self.captionLabel = Theme.makeLabel(caption, size: 10.5, weight: .bold, color: Theme.slate500)
        self.valueLabel = Theme.makeLabel("-", size: 14, weight: .semibold, color: Theme.slate100)
        super.init(frame: .zero)
        styleLayer(self, fill: Theme.slate800, border: Theme.slate700, borderWidth: 1, cornerRadius: 10)
        addSubview(captionLabel)
        addSubview(valueLabel)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func update(caption: String, value: String) {
        captionLabel.stringValue = caption
        valueLabel.stringValue = value
    }

    override func layout() {
        super.layout()
        let padX: CGFloat = 14
        let w = max(0, bounds.width - padX * 2)
        captionLabel.frame = NSRect(x: padX, y: 11, width: w, height: 14)
        valueLabel.frame = NSRect(x: padX, y: 29, width: w, height: 22)
    }
}

@MainActor
private final class PokedexRootView: NSView {
    override var isFlipped: Bool { true }

    // Panels
    let leftCard = FlippedView()
    let rightCard = FlippedView()

    // Left panel controls
    let appTitleLabel = Theme.makeLabel("Pokédex", size: 22, weight: .heavy, color: Theme.slate100)
    let engineBadge = PillBadgeView(text: "Tsukuyomi", fill: Theme.amber500, textColor: Theme.slate950, fontSize: 10, weight: .bold)
    let countLabel = Theme.makeLabel("0 / 0", size: 12, weight: .semibold, color: Theme.slate400, monospaced: true)
    let searchField = NSSearchField()
    var filterButtons: [FilterPillButton] = []
    let scrollView = NSScrollView()
    let listDocumentView = FlippedView()
    let emptyListLabel = Theme.makeLabel("No Pokémon match your filter.", size: 12.5, weight: .medium, color: Theme.slate500)

    // Right panel controls
    let heroCard = FlippedView()
    let dexBadge = PillBadgeView(text: "#---", fill: Theme.slate700, textColor: Theme.amber400, fontSize: 12, weight: .bold)
    let langButton = NSButton()
    let primaryNameLabel = Theme.makeLabel("Loading Pokédex...", size: 30, weight: .heavy, color: Theme.slate100)
    let secondaryNameLabel = Theme.makeLabel("Connecting to PokéAPI v2...", size: 15, weight: .medium, color: Theme.slate400)
    let genusLabel = Theme.makeLabel("", size: 13.5, weight: .semibold, color: Theme.amber400)
    let typeBadgesContainer = FlippedView()
    var detailTypeBadges: [PillBadgeView] = []

    let artworkContainer = FlippedView()
    let artworkImageView = NSImageView()
    let artworkPlaceholderLabel = Theme.makeLabel("#---", size: 26, weight: .heavy, color: Theme.slate400, monospaced: true)

    let heightCard = InfoCardView(caption: "HEIGHT")
    let weightCard = InfoCardView(caption: "WEIGHT")
    let abilitiesCard = InfoCardView(caption: "ABILITIES")

    let flavorCard = FlippedView()
    let flavorCaptionLabel = Theme.makeLabel("POKÉDEX ENTRY", size: 10.5, weight: .bold, color: Theme.slate500)
    let flavorTextLabel = Theme.makeLabel("", size: 14, weight: .regular, color: Theme.slate200, wraps: true)

    let statsCard = FlippedView()
    let statsHeaderLabel = Theme.makeLabel("BASE STATS", size: 11, weight: .bold, color: Theme.slate400)
    let totalBadge = PillBadgeView(text: "TOTAL 0", fill: Theme.amber500, textColor: Theme.slate950, fontSize: 11, weight: .bold)
    let statRows: [(String, StatBarRowView)] = [
        ("hp", StatBarRowView(title: "HP", statKey: "hp")),
        ("attack", StatBarRowView(title: "ATK", statKey: "attack")),
        ("defense", StatBarRowView(title: "DEF", statKey: "defense")),
        ("spAtk", StatBarRowView(title: "SPA", statKey: "spAtk")),
        ("spDef", StatBarRowView(title: "SPD", statKey: "spDef")),
        ("speed", StatBarRowView(title: "SPE", statKey: "speed"))
    ]

    let footerView = FlippedView()
    let statusDot = FlippedView()
    let statusLabel = Theme.makeLabel("Initializing Tsukuyomi runtime...", size: 11.5, weight: .medium, color: Theme.slate400)
    let metricsLabel = Theme.makeLabel("", size: 11, weight: .semibold, color: Theme.slate500, monospaced: true)

    var taffyLeftRatio: CGFloat = 0.305
    var onLayoutChanged: ((CGSize) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupHierarchy()
    }

    required init?(coder: NSCoder) {
        nil
    }

    private func setupHierarchy() {
        styleLayer(self, fill: Theme.slate950, cornerRadius: 0)
        styleLayer(leftCard, fill: Theme.slate900, border: Theme.slate800, borderWidth: 1, cornerRadius: 14)
        styleLayer(rightCard, fill: Theme.slate900, border: Theme.slate800, borderWidth: 1, cornerRadius: 14)
        addSubview(leftCard)
        addSubview(rightCard)

        // Left sidebar
        countLabel.alignment = .right
        leftCard.addSubview(appTitleLabel)
        leftCard.addSubview(engineBadge)
        leftCard.addSubview(countLabel)

        searchField.placeholderString = "Search name, #id, or type... (検索)"
        searchField.sendsSearchStringImmediately = true
        searchField.focusRingType = .none
        searchField.font = NSFont.systemFont(ofSize: 13)
        leftCard.addSubview(searchField)

        let filterSpecs: [(String, String)] = [
            ("all", "All"),
            ("grass", "Grass"),
            ("fire", "Fire"),
            ("water", "Water"),
            ("electric", "Electric"),
            ("normal", "Normal"),
            ("psychic", "Psychic")
        ]
        for (key, title) in filterSpecs {
            let btn = FilterPillButton(typeKey: key, title: title)
            filterButtons.append(btn)
            leftCard.addSubview(btn)
        }

        scrollView.documentView = listDocumentView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Theme.slate950
        styleLayer(scrollView, fill: Theme.slate950, border: Theme.slate800, borderWidth: 1, cornerRadius: 10)
        leftCard.addSubview(scrollView)

        emptyListLabel.alignment = .center
        emptyListLabel.isHidden = true
        listDocumentView.addSubview(emptyListLabel)

        // Right detail pane
        styleLayer(heroCard, fill: Theme.slate850, border: Theme.slate700, borderWidth: 1, cornerRadius: 14)
        rightCard.addSubview(heroCard)

        heroCard.addSubview(dexBadge)

        langButton.title = "JA"
        langButton.isBordered = false
        langButton.focusRingType = .none
        langButton.setButtonType(.momentaryChange)
        styleLayer(langButton, fill: Theme.amber500, border: NSColor.white.withAlphaComponent(0.25), borderWidth: 1, cornerRadius: 9)
        langButton.attributedTitle = NSAttributedString(
            string: "JA / EN",
            attributes: [.foregroundColor: Theme.slate950, .font: NSFont.systemFont(ofSize: 11.5, weight: .bold)]
        )
        heroCard.addSubview(langButton)

        heroCard.addSubview(primaryNameLabel)
        heroCard.addSubview(secondaryNameLabel)
        heroCard.addSubview(genusLabel)
        heroCard.addSubview(typeBadgesContainer)

        styleLayer(artworkContainer, fill: Theme.slate950, border: Theme.slate700, borderWidth: 1.5, cornerRadius: 18)
        heroCard.addSubview(artworkContainer)

        artworkPlaceholderLabel.alignment = .center
        artworkContainer.addSubview(artworkPlaceholderLabel)

        artworkImageView.imageScaling = .scaleProportionallyUpOrDown
        artworkImageView.imageAlignment = .alignCenter
        artworkImageView.isHidden = true
        artworkContainer.addSubview(artworkImageView)

        rightCard.addSubview(heightCard)
        rightCard.addSubview(weightCard)
        rightCard.addSubview(abilitiesCard)

        styleLayer(flavorCard, fill: Theme.slate950, border: Theme.slate800, borderWidth: 1, cornerRadius: 12)
        flavorCard.addSubview(flavorCaptionLabel)
        flavorCard.addSubview(flavorTextLabel)
        rightCard.addSubview(flavorCard)

        styleLayer(statsCard, fill: Theme.slate950, border: Theme.slate800, borderWidth: 1, cornerRadius: 12)
        statsCard.addSubview(statsHeaderLabel)
        statsCard.addSubview(totalBadge)
        for (_, row) in statRows {
            statsCard.addSubview(row)
        }
        rightCard.addSubview(statsCard)

        styleLayer(footerView, fill: Theme.slate850, border: Theme.slate800, borderWidth: 1, cornerRadius: 8)
        styleLayer(statusDot, fill: Theme.amber400, cornerRadius: 4)
        metricsLabel.alignment = .right
        footerView.addSubview(statusDot)
        footerView.addSubview(statusLabel)
        footerView.addSubview(metricsLabel)
        rightCard.addSubview(footerView)
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 16
        let gap: CGFloat = 14
        let W = bounds.width
        let H = bounds.height
        guard W > 200 && H > 200 else { return }

        let innerW = W - pad * 2 - gap
        let leftW = min(430, max(340, round(innerW * taffyLeftRatio)))
        let rightW = max(320, innerW - leftW)
        let cardH = H - pad * 2

        leftCard.frame = NSRect(x: pad, y: pad, width: leftW, height: cardH)
        rightCard.frame = NSRect(x: pad + leftW + gap, y: pad, width: rightW, height: cardH)

        layoutLeftPane(width: leftW, height: cardH)
        layoutRightPane(width: rightW, height: cardH)
        onLayoutChanged?(bounds.size)
    }

    private func layoutLeftPane(width: CGFloat, height: CGFloat) {
        let p: CGFloat = 14
        let cw = width - p * 2

        appTitleLabel.frame = NSRect(x: p, y: p, width: 108, height: 28)
        let badgeSz = engineBadge.preferredSize(minWidth: 74, horizontalPad: 8, height: 20)
        engineBadge.frame = NSRect(x: p + 106, y: p + 5, width: badgeSz.width, height: badgeSz.height)
        countLabel.frame = NSRect(x: width - p - 108, y: p + 6, width: 108, height: 18)

        let searchY = p + 38
        searchField.frame = NSRect(x: p, y: searchY, width: cw, height: 30)

        var fx = p
        var fy = searchY + 40
        let pillH: CGFloat = 24
        let pillGap: CGFloat = 6
        for btn in filterButtons {
            let bw = btn.preferredWidth()
            if fx + bw > p + cw && fx > p {
                fx = p
                fy += pillH + pillGap
            }
            btn.frame = NSRect(x: fx, y: fy, width: bw, height: pillH)
            fx += bw + pillGap
        }

        let listY = fy + pillH + 12
        let listH = max(80, height - listY - p)
        scrollView.frame = NSRect(x: p, y: listY, width: cw, height: listH)
        layoutListDocumentWidth()
    }

    func layoutListDocumentWidth() {
        let clipW = max(200, scrollView.contentSize.width)
        let rowPad: CGFloat = 8
        let rowGap: CGFloat = 5
        let rowH: CGFloat = 52
        var y = rowPad
        let rows = listDocumentView.subviews.compactMap { $0 as? PokemonRowView }
        for row in rows {
            row.frame = NSRect(x: rowPad, y: y, width: max(120, clipW - rowPad * 2), height: rowH)
            y += rowH + rowGap
        }
        let docH = max(scrollView.contentSize.height, y + rowPad)
        listDocumentView.frame = NSRect(x: 0, y: 0, width: clipW, height: docH)
        emptyListLabel.frame = NSRect(x: 16, y: 36, width: max(80, clipW - 32), height: 24)
    }

    private func layoutRightPane(width: CGFloat, height: CGFloat) {
        let p: CGFloat = 18
        let cw = width - p * 2
        let gap: CGFloat = 14

        // Hero card
        let heroH: CGFloat = 184
        heroCard.frame = NSRect(x: p, y: p, width: cw, height: heroH)
        let artSize: CGFloat = 144
        artworkContainer.frame = NSRect(x: cw - 20 - artSize, y: floor((heroH - artSize) / 2), width: artSize, height: artSize)
        artworkImageView.frame = artworkContainer.bounds.insetBy(dx: 8, dy: 8)
        artworkPlaceholderLabel.frame = NSRect(x: 8, y: floor((artSize - 34) / 2), width: artSize - 16, height: 34)

        let textMaxW = max(160, cw - artSize - 60)
        let dexSz = dexBadge.preferredSize(minWidth: 58, horizontalPad: 10, height: 24)
        dexBadge.frame = NSRect(x: 20, y: 18, width: dexSz.width, height: dexSz.height)
        langButton.frame = NSRect(x: 20 + dexSz.width + 10, y: 18, width: 78, height: 24)
        primaryNameLabel.frame = NSRect(x: 20, y: 50, width: textMaxW, height: 38)
        secondaryNameLabel.frame = NSRect(x: 20, y: 88, width: textMaxW, height: 22)
        genusLabel.frame = NSRect(x: 20, y: 112, width: textMaxW, height: 20)

        typeBadgesContainer.frame = NSRect(x: 20, y: 140, width: textMaxW, height: 26)
        var bx: CGFloat = 0
        for badge in detailTypeBadges {
            let sz = badge.preferredSize(minWidth: 66, horizontalPad: 12, height: 24)
            badge.frame = NSRect(x: bx, y: 0, width: sz.width, height: sz.height)
            bx += sz.width + 8
        }

        // Info cards row
        let infoY = p + heroH + gap
        let infoH: CGFloat = 62
        let smallW = max(100, floor((cw - gap * 2) * 0.24))
        let abilitiesW = max(140, cw - smallW * 2 - gap * 2)
        heightCard.frame = NSRect(x: p, y: infoY, width: smallW, height: infoH)
        weightCard.frame = NSRect(x: p + smallW + gap, y: infoY, width: smallW, height: infoH)
        abilitiesCard.frame = NSRect(x: p + (smallW + gap) * 2, y: infoY, width: abilitiesW, height: infoH)

        // Flavor card
        let flavorY = infoY + infoH + gap
        let flavorH: CGFloat = 96
        flavorCard.frame = NSRect(x: p, y: flavorY, width: cw, height: flavorH)
        flavorCaptionLabel.frame = NSRect(x: 16, y: 12, width: cw - 32, height: 14)
        flavorTextLabel.frame = NSRect(x: 16, y: 31, width: cw - 32, height: flavorH - 42)

        // Footer
        let footerH: CGFloat = 34
        let footerY = height - p - footerH
        footerView.frame = NSRect(x: p, y: footerY, width: cw, height: footerH)
        statusDot.frame = NSRect(x: 12, y: floor((footerH - 8) / 2), width: 8, height: 8)
        let metricsW: CGFloat = min(310, cw * 0.48)
        metricsLabel.frame = NSRect(x: cw - 12 - metricsW, y: 9, width: metricsW, height: 16)
        statusLabel.frame = NSRect(x: 28, y: 9, width: max(80, cw - metricsW - 46), height: 16)

        // Stats card fills remaining space
        let statsY = flavorY + flavorH + gap
        let statsH = max(210, footerY - statsY - gap)
        statsCard.frame = NSRect(x: p, y: statsY, width: cw, height: statsH)
        statsHeaderLabel.frame = NSRect(x: 18, y: 14, width: 160, height: 16)
        let totSz = totalBadge.preferredSize(minWidth: 88, horizontalPad: 12, height: 22)
        totalBadge.frame = NSRect(x: cw - 18 - totSz.width, y: 11, width: totSz.width, height: 22)

        let rowsTop: CGFloat = 46
        let rowsAvail = max(120, statsH - rowsTop - 14)
        let rowStep = floor(rowsAvail / CGFloat(statRows.count))
        let rowH = max(22, min(36, rowStep - 4))
        for (idx, (_, rowView)) in statRows.enumerated() {
            let ry = rowsTop + CGFloat(idx) * rowStep + floor((rowStep - rowH) / 2)
            rowView.frame = NSRect(x: 18, y: ry, width: cw - 36, height: rowH)
        }
    }
}

// MARK: - App Delegate & Controller

@MainActor
private final class PokedexAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSSearchFieldDelegate {
    private let mode: String
    private let sessionClient = PokedexSessionClient()
    private var window: PokedexWindow?
    private let rootView = PokedexRootView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820))

    private var currentSnapshot: PokedexSnapshot?
    private var currentLayout: TaffyFrameSummary?
    private var isFetchingDetail = false
    private var pendingSelectTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var resizeTask: Task<Void, Never>?
    private var imageTask: Task<Void, Never>?
    private var imageCache: [Int: NSImage] = [:]
    private var imageGeneration = 0
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private var suppressSearchCallback = false

    init(mode: String) {
        self.mode = mode
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        installMenuBar()
        installSignalHandlers()
        createMainWindow()
        wireControls()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let payload = try await self.sessionClient.start(mode: self.mode)
                self.apply(payload)
            } catch {
                self.rootView.primaryNameLabel.stringValue = "Startup Error"
                self.rootView.secondaryNameLabel.stringValue = "\(error)"
                self.rootView.statusLabel.stringValue = "Failed: \(error)"
                styleLayer(self.rootView.statusDot, fill: Theme.red400, cornerRadius: 4)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        true
    }

    func windowDidResize(_ notification: Notification) {
        guard let win = window, currentSnapshot != nil else { return }
        let size = win.contentLayoutRect.size
        let w = Int(size.width)
        let h = Int(size.height)
        resizeTask?.cancel()
        resizeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }
            if let payload = try? await self.sessionClient.setViewport(width: w, height: h) {
                self.currentLayout = payload.layout
                self.updateTaffyRatio(from: payload.layout)
                self.rootView.metricsLabel.stringValue = self.formatMetrics(payload.snapshot, layout: payload.layout)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        pendingSelectTask?.cancel()
        searchTask?.cancel()
        resizeTask?.cancel()
        imageTask?.cancel()
        sigTermSource?.cancel()
        sigIntSource?.cancel()
        sessionClient.closeSync()
        let live = tky_swift_live_allocations()
        if live != 0 {
            fputs("DESKTOP_EXIT_LIVE_ALLOCATIONS=\(live)\n", stderr)
        }
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler {
            NSApp.terminate(nil)
        }
        term.resume()
        sigTermSource = term

        signal(SIGINT, SIG_IGN)
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler {
            NSApp.terminate(nil)
        }
        intr.resume()
        sigIntSource = intr
    }

    private func installMenuBar() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Pokedex")
        appMenu.addItem(withTitle: "About Tsukuyomi Pokédex", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Pokédex", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit menu (enables Cmd+C/V/X/A in NSSearchField)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // View menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let toggleItem = NSMenuItem(title: "Toggle Language (JA / EN)", action: #selector(handleToggleLang), keyEquivalent: "l")
        toggleItem.target = self
        viewMenu.addItem(toggleItem)
        let focusItem = NSMenuItem(title: "Focus Search", action: #selector(handleFocusSearch), keyEquivalent: "f")
        focusItem.target = self
        viewMenu.addItem(focusItem)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        NSApp.mainMenu = mainMenu
    }

    private func createMainWindow() {
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let rect = NSRect(x: 0, y: 0, width: 1280, height: 820)
        let win = PokedexWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        win.title = "Tsukuyomi Pokédex — PokéAPI v2"
        win.minSize = NSSize(width: 960, height: 660)
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = Theme.slate950
        win.titlebarAppearsTransparent = false
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = rootView

        win.onNavigateDelta = { [weak self] delta in
            self?.navigateSelection(delta: delta, debouncedFetch: true)
        }
        win.onToggleLangKey = { [weak self] in
            self?.handleToggleLang()
        }
        win.onFocusSearchKey = { [weak self] in
            self?.handleFocusSearch()
        }
        win.onEscapeKey = { [weak self] in
            self?.resetFilters()
        }

        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }

    private func wireControls() {
        rootView.searchField.delegate = self
        rootView.langButton.target = self
        rootView.langButton.action = #selector(handleToggleLang)
        for btn in rootView.filterButtons {
            btn.target = self
            btn.action = #selector(handleFilterClicked(_:))
        }
    }

    // MARK: - Actions

    @objc private func handleToggleLang() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let payload = try? await self.sessionClient.toggleLang() {
                self.apply(payload)
            }
        }
    }

    @objc private func handleFocusSearch() {
        window?.makeFirstResponder(rootView.searchField)
    }

    @objc private func handleFilterClicked(_ sender: FilterPillButton) {
        let typeKey = sender.typeKey
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let payload = try? await self.sessionClient.setTypeFilter(typeKey) {
                self.apply(payload)
            }
        }
    }

    private func resetFilters() {
        suppressSearchCallback = true
        rootView.searchField.stringValue = ""
        suppressSearchCallback = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.sessionClient.setSearch("")
            if let payload = try? await self.sessionClient.setTypeFilter("all") {
                self.apply(payload)
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        if suppressSearchCallback { return }
        let query = rootView.searchField.stringValue
        searchTask?.cancel()
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self else { return }
            if let payload = try? await self.sessionClient.setSearch(query) {
                self.apply(payload)
            }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            navigateSelection(delta: 1, debouncedFetch: true)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            navigateSelection(delta: -1, debouncedFetch: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            resetFilters()
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }

    private func navigateSelection(delta: Int, debouncedFetch: Bool) {
        guard let snap = currentSnapshot, !snap.filteredItems.isEmpty else { return }
        let items = snap.filteredItems
        let curIdx = items.firstIndex(where: { $0.id == snap.selectedId }) ?? 0
        let nextIdx = (curIdx + delta + items.count) % items.count
        let target = items[nextIdx]
        requestSelect(pokemonId: target.id, hydrated: target.hydrated, debounced: debouncedFetch)
    }

    private func requestSelect(pokemonId: Int, hydrated: Bool, debounced: Bool) {
        pendingSelectTask?.cancel()
        if !hydrated {
            isFetchingDetail = true
            rootView.statusLabel.stringValue = "Fetching #\(String(format: "%03d", pokemonId)) from PokéAPI v2..."
            styleLayer(rootView.statusDot, fill: Theme.amber400, cornerRadius: 4)
        }
        pendingSelectTask = Task { @MainActor [weak self] in
            if debounced {
                try? await Task.sleep(for: .milliseconds(160))
                if Task.isCancelled { return }
            }
            guard let self else { return }
            do {
                let payload = try await self.sessionClient.selectPokemon(pokemonId)
                self.isFetchingDetail = false
                self.apply(payload)
            } catch {
                self.isFetchingDetail = false
                self.rootView.statusLabel.stringValue = "Select error: \(error)"
                styleLayer(self.rootView.statusDot, fill: Theme.red400, cornerRadius: 4)
            }
        }
    }

    // MARK: - Rendering

    private func updateTaffyRatio(from layout: TaffyFrameSummary) {
        if let rootRect = layout.framesByTestId["pokedex-root"], rootRect.width > 0 {
            // Mirror Taffy sidebar proportion (360 / 1200 = 0.30) inside clamped bounds
            if let titleRect = layout.framesByTestId["pokedex-title"], titleRect.minX >= 0 {
                rootView.taffyLeftRatio = 0.305
            }
        }
    }

    private func formatMetrics(_ snap: PokedexSnapshot, layout: TaffyFrameSummary) -> String {
        "HTTP \(snap.httpCalls) | Cache \(snap.cacheEntries) | IBSLv\(layout.slabVersion) \(layout.frameCount)f | 0 Web"
    }

    private func apply(_ payload: SessionPayload) {
        let snap = payload.snapshot
        currentSnapshot = snap
        currentLayout = payload.layout
        updateTaffyRatio(from: payload.layout)

        // Left pane header
        rootView.countLabel.stringValue = "\(snap.filteredCount) / \(snap.apiTotalCount)"

        // Sync search field only if changed externally
        if rootView.searchField.stringValue != snap.searchQuery {
            suppressSearchCallback = true
            rootView.searchField.stringValue = snap.searchQuery
            suppressSearchCallback = false
        }

        // Type filter pills
        for btn in rootView.filterButtons {
            btn.applyActive(btn.typeKey == snap.activeType)
        }

        // Rebuild list rows
        for view in rootView.listDocumentView.subviews where view !== rootView.emptyListLabel {
            view.removeFromSuperview()
        }
        rootView.emptyListLabel.isHidden = !snap.filteredItems.isEmpty

        var selectedRowView: PokemonRowView?
        for item in snap.filteredItems {
            let isSelected = (item.id == snap.selectedId)
            let row = PokemonRowView(item: item, selected: isSelected, lang: snap.lang) { [weak self] id in
                self?.requestSelect(pokemonId: id, hydrated: item.hydrated, debounced: false)
            }
            if isSelected {
                selectedRowView = row
            }
            rootView.listDocumentView.addSubview(row)
        }
        rootView.layoutListDocumentWidth()
        if let row = selectedRowView {
            rootView.listDocumentView.scrollToVisible(row.frame.insetBy(dx: 0, dy: -8))
        }

        // Right detail pane
        let isEn = (snap.lang == "EN")
        rootView.langButton.attributedTitle = NSAttributedString(
            string: isEn ? "EN -> JA" : "JA -> EN",
            attributes: [.foregroundColor: Theme.slate950, .font: NSFont.systemFont(ofSize: 11, weight: .bold)]
        )
        rootView.heightCard.update(caption: isEn ? "HEIGHT" : "高さ", value: snap.selected?.height ?? "-")
        rootView.weightCard.update(caption: isEn ? "WEIGHT" : "重さ", value: snap.selected?.weight ?? "-")
        rootView.flavorCaptionLabel.stringValue = isEn ? "POKÉDEX ENTRY" : "ずかんせつめい"
        rootView.statsHeaderLabel.stringValue = isEn ? "BASE STATS" : "種族値"

        // Clear old detail type badges
        for badge in rootView.detailTypeBadges {
            badge.removeFromSuperview()
        }
        rootView.detailTypeBadges.removeAll()

        if let sel = snap.selected {
            let primaryType = sel.types.first ?? "normal"
            let accent = snap.selectedHydrated ? Theme.typeColor(primaryType) : Theme.slate600
            styleLayer(rootView.heroCard, fill: Theme.slate850, border: accent.withAlphaComponent(0.5), borderWidth: 1.5, cornerRadius: 14)
            styleLayer(rootView.artworkContainer, fill: accent.withAlphaComponent(0.14), border: accent.withAlphaComponent(0.55), borderWidth: 1.5, cornerRadius: 18)

            rootView.dexBadge.update(text: sel.dexNumber, fill: Theme.slate700, textColor: Theme.amber400)
            rootView.primaryNameLabel.stringValue = isEn ? sel.nameEn : sel.nameJa
            rootView.secondaryNameLabel.stringValue = isEn ? sel.nameJa : sel.nameEn
            rootView.genusLabel.stringValue = snap.selectedHydrated
                ? (isEn ? sel.genusEn : sel.genusJa)
                : "Hydrating details from PokéAPI v2..."
            rootView.genusLabel.textColor = snap.selectedHydrated ? accent : Theme.slate400

            for t in sel.types {
                let b = PillBadgeView(
                    text: t.capitalized,
                    fill: Theme.typeColor(t),
                    textColor: Theme.typeForeground(t),
                    fontSize: 11.5,
                    weight: .bold
                )
                rootView.detailTypeBadges.append(b)
                rootView.typeBadgesContainer.addSubview(b)
            }

            let abText = sel.abilities.isEmpty ? "-" : sel.abilities.map { $0.capitalized }.joined(separator: ", ")
            rootView.abilitiesCard.update(caption: isEn ? "ABILITIES" : "特性", value: abText)

            let flavor = isEn ? sel.flavorEn : sel.flavorJa
            rootView.flavorTextLabel.stringValue = flavor.isEmpty
                ? (snap.selectedHydrated ? "No Pokédex description available." : "Select or wait a moment to fetch live data from PokéAPI v2.")
                : flavor

            let vals: [String: Int] = [
                "hp": sel.stats.hp,
                "attack": sel.stats.attack,
                "defense": sel.stats.defense,
                "spAtk": sel.stats.spAtk,
                "spDef": sel.stats.spDef,
                "speed": sel.stats.speed
            ]
            for (key, rowView) in rootView.statRows {
                rowView.setValue(vals[key] ?? 0)
            }
            rootView.totalBadge.update(text: "TOTAL \(sel.total)", fill: Theme.amber500, textColor: Theme.slate950)

            loadArtwork(pokemonId: sel.id, dexNumber: sel.dexNumber, spriteUrl: sel.spriteUrl, accent: accent)
        } else {
            rootView.dexBadge.update(text: "#---", fill: Theme.slate700, textColor: Theme.slate400)
            rootView.primaryNameLabel.stringValue = "No Match"
            rootView.secondaryNameLabel.stringValue = "Try clearing the search or type filter"
            rootView.genusLabel.stringValue = ""
            rootView.abilitiesCard.update(caption: isEn ? "ABILITIES" : "特性", value: "-")
            rootView.flavorTextLabel.stringValue = ""
            for (_, rowView) in rootView.statRows {
                rowView.setValue(0)
            }
            rootView.totalBadge.update(text: "TOTAL 0", fill: Theme.slate700, textColor: Theme.slate300)
            showArtworkPlaceholder(dexNumber: "#---", color: Theme.slate500)
        }

        // Footer
        if !snap.lastError.isEmpty {
            styleLayer(rootView.statusDot, fill: Theme.red400, cornerRadius: 4)
            rootView.statusLabel.stringValue = "\(snap.statusText) — \(snap.lastError)"
        } else if isFetchingDetail {
            styleLayer(rootView.statusDot, fill: Theme.amber400, cornerRadius: 4)
            rootView.statusLabel.stringValue = "Fetching from PokéAPI v2..."
        } else if snap.isOffline {
            styleLayer(rootView.statusDot, fill: Theme.amber400, cornerRadius: 4)
            rootView.statusLabel.stringValue = "Offline fixture mode · \(snap.statusText)"
        } else {
            styleLayer(rootView.statusDot, fill: Theme.emerald400, cornerRadius: 4)
            rootView.statusLabel.stringValue = "Live PokéAPI v2 · \(snap.statusText)"
        }
        rootView.metricsLabel.stringValue = formatMetrics(snap, layout: payload.layout)
        rootView.needsLayout = true
        rootView.layoutSubtreeIfNeeded()
    }

    private func showArtworkPlaceholder(dexNumber: String, color: NSColor) {
        rootView.artworkImageView.isHidden = true
        rootView.artworkImageView.image = nil
        rootView.artworkPlaceholderLabel.isHidden = false
        rootView.artworkPlaceholderLabel.stringValue = dexNumber
        rootView.artworkPlaceholderLabel.textColor = color
    }

    private func loadArtwork(pokemonId: Int, dexNumber: String, spriteUrl: String, accent: NSColor) {
        imageGeneration += 1
        let gen = imageGeneration
        imageTask?.cancel()

        if let cached = imageCache[pokemonId] {
            rootView.artworkPlaceholderLabel.isHidden = true
            rootView.artworkImageView.image = cached
            rootView.artworkImageView.isHidden = false
            return
        }

        showArtworkPlaceholder(dexNumber: dexNumber, color: accent)

        var candidateStrings: [String] = [
            "https://raw.githubusercontent.com/PokeAPI/sprites/master/sprites/pokemon/other/official-artwork/\(pokemonId).png"
        ]
        if !spriteUrl.isEmpty {
            candidateStrings.append(spriteUrl)
        }
        let urlsToFetch = candidateStrings

        imageTask = Task { @MainActor [weak self] in
            let fetchedData: Data? = await Task.detached(priority: .utility) {
                for urlStr in urlsToFetch {
                    if Task.isCancelled { return nil }
                    guard let url = URL(string: urlStr) else { continue }
                    var req = URLRequest(url: url, timeoutInterval: 8.0)
                    req.cachePolicy = .returnCacheDataElseLoad
                    if let (data, resp) = try? await URLSession.shared.data(for: req),
                       let http = resp as? HTTPURLResponse,
                       (200...299).contains(http.statusCode),
                       !data.isEmpty {
                        return data
                    }
                }
                return nil
            }.value

            guard let self, self.imageGeneration == gen, !Task.isCancelled else { return }
            guard let data = fetchedData, let image = NSImage(data: data) else {
                return
            }
            self.imageCache[pokemonId] = image
            self.rootView.artworkPlaceholderLabel.isHidden = true
            self.rootView.artworkImageView.image = image
            self.rootView.artworkImageView.isHidden = false
        }
    }
}

@MainActor
private func runInteractiveGui() {
    let mode = CommandLine.arguments.contains("--offline") ? "offline" : "live"
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = PokedexAppDelegate(mode: mode)
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}

// MARK: - Entry Point

@main
@MainActor
struct PokedexAppKit {
    static func main() {
        if CommandLine.arguments.contains("--smoke") {
            runSmokeAndExit()
        } else {
            runInteractiveGui()
        }
    }
}
