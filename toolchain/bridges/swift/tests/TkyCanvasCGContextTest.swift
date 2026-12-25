import AppKit
import Foundation

private func fail(_ message: String) -> Never {
    fputs("CANVAS_CG_TEST_FAIL: \(message)\n", stderr)
    exit(1)
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fail(message)
    }
}

private final class WireWriter {
    var bytes: [UInt8] = []

    func u8(_ v: UInt8) { bytes.append(v) }
    func u16(_ v: UInt16) {
        bytes.append(UInt8(v & 0xFF))
        bytes.append(UInt8((v >> 8) & 0xFF))
    }
    func u32(_ v: UInt32) {
        bytes.append(UInt8(v & 0xFF))
        bytes.append(UInt8((v >> 8) & 0xFF))
        bytes.append(UInt8((v >> 16) & 0xFF))
        bytes.append(UInt8((v >> 24) & 0xFF))
    }
    func f64(_ v: Double) {
        let bits = v.bitPattern
        for i in 0..<8 {
            bytes.append(UInt8((bits >> UInt64(i * 8)) & 0xFF))
        }
    }
    func rgba(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) {
        bytes.append(contentsOf: [r, g, b, a])
    }
    func lit(_ v: Double) {
        u8(0)
        f64(v)
    }
    func slot(_ idx: UInt32) {
        u8(1)
        u32(idx)
    }
    func str(_ s: String) {
        let utf8 = Array(s.utf8)
        u32(UInt32(utf8.count))
        bytes.append(contentsOf: utf8)
    }
    func build(_ opCount: UInt32) -> Data {
        var hdr: [UInt8] = [0x54, 0x43, 0x4E, 0x56, 0x01, 0x00, 0x00, 0x00]
        hdr.append(UInt8(opCount & 0xFF))
        hdr.append(UInt8((opCount >> 8) & 0xFF))
        hdr.append(UInt8((opCount >> 16) & 0xFF))
        hdr.append(UInt8((opCount >> 24) & 0xFF))
        hdr.append(contentsOf: bytes)
        return Data(hdr)
    }
}

private func pixelAt(_ buf: [UInt8], width: Int, x: Int, y: Int) -> (Int, Int, Int, Int) {
    let idx = (y * width + x) * 4
    return (Int(buf[idx]), Int(buf[idx + 1]), Int(buf[idx + 2]), Int(buf[idx + 3]))
}

private func testAllDrawingOpsAndSlots() throws {
    let w = WireWriter()
    var n: UInt32 = 0
    // 1. Save
    w.u8(0x01); n += 1
    // 2. Linear gradient fill rect across (0,0,64,64): red -> blue
    w.u8(0x09); w.u8(1); w.lit(0); w.lit(0); w.lit(64); w.lit(0); w.u16(2)
    w.lit(0); w.rgba(255, 0, 0, 255)
    w.lit(1); w.rgba(0, 0, 255, 255)
    n += 1
    w.u8(0x1C); w.lit(0); w.lit(0); w.lit(64); w.lit(64); n += 1
    // 3. Animatable Num::Slot green fill rect at (slot[0], slot[1], 16, 16)
    w.u8(0x09); w.u8(0); w.rgba(0, 255, 0, 255); n += 1
    w.u8(0x1C); w.slot(0); w.slot(1); w.lit(16); w.lit(16); n += 1
    // 4. Radial gradient circle + stroke with dash + shadow + alpha
    w.u8(0x01); n += 1
    w.u8(0x06); w.lit(0.9); n += 1
    w.u8(0x07); w.rgba(0, 0, 0, 128); w.lit(2); w.lit(1); w.lit(1); n += 1
    w.u8(0x10); n += 1
    w.u8(0x15); w.lit(48); w.lit(48); w.lit(10); w.lit(0); w.lit(Double.pi * 2); w.u8(0); n += 1
    w.u8(0x09); w.u8(2); w.lit(48); w.lit(48); w.lit(1); w.lit(48); w.lit(48); w.lit(10); w.u16(2)
    w.lit(0); w.rgba(255, 255, 0, 255)
    w.lit(1); w.rgba(255, 128, 0, 255)
    n += 1
    w.u8(0x19); w.u8(0); n += 1
    w.u8(0x0A); w.u8(0); w.rgba(255, 255, 255, 255); n += 1
    w.u8(0x0B); w.lit(2); n += 1
    w.u8(0x0C); w.u8(1); n += 1
    w.u8(0x0D); w.u8(1); n += 1
    w.u8(0x0E); w.lit(4); n += 1
    w.u8(0x0F); w.u16(2); w.lit(4); w.lit(2); w.lit(1); n += 1
    w.u8(0x1A); n += 1
    w.u8(0x08); n += 1
    w.u8(0x02); n += 1
    // 5. Transform, curves, roundRect, clip, clearRect, text
    w.u8(0x03); w.lit(1); w.lit(0); w.lit(0); w.lit(1); w.lit(0); w.lit(0); n += 1
    w.u8(0x04); w.lit(1); w.lit(0); w.lit(0); w.lit(1); w.lit(0); w.lit(0); n += 1
    w.u8(0x05); n += 1
    w.u8(0x10); n += 1
    w.u8(0x11); w.lit(4); w.lit(40); n += 1
    w.u8(0x12); w.lit(10); w.lit(40); n += 1
    w.u8(0x13); w.lit(15); w.lit(35); w.lit(20); w.lit(40); n += 1
    w.u8(0x14); w.lit(24); w.lit(45); w.lit(28); w.lit(35); w.lit(32); w.lit(40); n += 1
    w.u8(0x16); w.lit(0); w.lit(0); w.lit(64); w.lit(64); n += 1
    w.u8(0x17); w.lit(4); w.lit(4); w.lit(20); w.lit(20); w.lit(4); n += 1
    w.u8(0x18); n += 1
    w.u8(0x1B); w.u8(1); n += 1
    w.u8(0x1D); w.lit(2); w.lit(2); w.lit(60); w.lit(60); n += 1
    w.u8(0x1E); w.lit(0); w.lit(58); w.lit(6); w.lit(6); n += 1
    w.u8(0x1F); w.str("Helvetica"); w.lit(12); w.u16(700); n += 1
    w.u8(0x20); w.u8(1); n += 1
    w.u8(0x21); w.u8(2); n += 1
    w.u8(0x22); w.str("Hi"); w.lit(16); w.lit(16); n += 1
    w.u8(0x23); w.str("!"); w.lit(24); w.lit(16); n += 1
    w.u8(0x02); n += 1

    let ops = w.build(n)
    let buf0 = try TkyCanvasCGPlayer.renderToRGBA(width: 64, height: 64, scale: 1.0, opsData: ops, slots: [8.0, 8.0])
    check(buf0.count == 64 * 64 * 4, "unexpected RGBA buffer size")

    // Slot frame 0 places green square at (8,8)..(24,24)
    let pGreen0 = pixelAt(buf0, width: 64, x: 12, y: 12)
    check(pGreen0.1 > 200 && pGreen0.0 < 60 && pGreen0.3 == 255, "expected green at (12,12) for slot=8,8 got \(pGreen0)")
    // Left gradient edge is red-ish
    let pLeft = pixelAt(buf0, width: 64, x: 1, y: 30)
    check(pLeft.0 > pLeft.2, "expected red-dominant left edge, got \(pLeft)")
    // Right gradient edge is blue-ish
    let pRight = pixelAt(buf0, width: 64, x: 62, y: 30)
    check(pRight.2 > pRight.0, "expected blue-dominant right edge, got \(pRight)")

    // Slot frame 1 moves green square to (32,8)..(48,24)
    let buf1 = try TkyCanvasCGPlayer.renderToRGBA(width: 64, height: 64, scale: 1.0, opsData: ops, slots: [32.0, 8.0])
    let pOld = pixelAt(buf1, width: 64, x: 12, y: 12)
    let pNew = pixelAt(buf1, width: 64, x: 40, y: 16)
    check(pOld.0 > pOld.1, "expected moved square to reveal gradient at (12,12), got \(pOld)")
    check(pNew.1 > 200 && pNew.3 == 255, "expected green at (40,16) for slot=32,8 got \(pNew)")

    // Scale 2x produces 128x128x4 pixels
    let buf2x = try TkyCanvasCGPlayer.renderToRGBA(width: 64, height: 64, scale: 2.0, opsData: ops, slots: [8.0, 8.0])
    check(buf2x.count == 128 * 128 * 4, "expected 2x scaled RGBA buffer size")

    // ClearRect at (0,58,6,6) clears pixel alpha to 0
    let pCleared = pixelAt(buf0, width: 64, x: 2, y: 60)
    check(pCleared.3 == 0, "expected cleared pixel alpha 0, got \(pCleared)")

    print("CANVAS_CG_OPS_AND_SLOTS=OK")
}

private func testFailClosedWireValidation() {
    var threwMagic = false
    do {
        _ = try TkyCanvasCGPlayer.renderToRGBA(width: 8, height: 8, opsData: Data([0, 1, 2, 3, 1, 0, 0, 0, 0, 0, 0, 0]))
    } catch TkyCanvasWireError.invalidMagic { threwMagic = true } catch {}
    check(threwMagic, "bad magic must fail")

    var threwVer = false
    do {
        _ = try TkyCanvasCGPlayer.renderToRGBA(width: 8, height: 8, opsData: Data([0x54, 0x43, 0x4E, 0x56, 2, 0, 0, 0, 0, 0, 0, 0]))
    } catch TkyCanvasWireError.unsupportedVersion(2) { threwVer = true } catch {}
    check(threwVer, "bad version must fail")

    var threwFlags = false
    do {
        _ = try TkyCanvasCGPlayer.renderToRGBA(width: 8, height: 8, opsData: Data([0x54, 0x43, 0x4E, 0x56, 1, 0, 1, 0, 0, 0, 0, 0]))
    } catch TkyCanvasWireError.invalidFlags(1) { threwFlags = true } catch {}
    check(threwFlags, "non-zero flags must fail")

    var threwTrail = false
    do {
        _ = try TkyCanvasCGPlayer.renderToRGBA(width: 8, height: 8, opsData: Data([0x54, 0x43, 0x4E, 0x56, 1, 0, 0, 0, 0, 0, 0, 0, 0xFF]))
    } catch TkyCanvasWireError.trailingBytes { threwTrail = true } catch {}
    check(threwTrail, "trailing bytes must fail")

    var threwOp = false
    do {
        _ = try TkyCanvasCGPlayer.renderToRGBA(width: 8, height: 8, opsData: Data([0x54, 0x43, 0x4E, 0x56, 1, 0, 0, 0, 1, 0, 0, 0, 0xFE]))
    } catch TkyCanvasWireError.unknownOpcode(0xFE, 12) { threwOp = true } catch {}
    check(threwOp, "unknown opcode must fail")

    print("CANVAS_CG_FAIL_CLOSED=OK")
}

@MainActor
private func testAppKitCanvasMountAndUpdate() throws {
    let w = WireWriter()
    w.u8(0x09); w.u8(0); w.rgba(10, 120, 240, 255)
    w.u8(0x1C); w.lit(0); w.lit(0); w.lit(32); w.lit(32)
    let ops = w.build(2)

    let host = TkyAppKitHost(
        frame: NSRect(x: 0, y: 0, width: 100, height: 100),
        svgRasterizer: TkyAppKitHost.makeResvgRasterizer(cFn: tky_ui_offscreen_render_svg_rgba_buf)
    )
    let svgMarkup = #"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"><rect x="0" y="0" width="24" height="24" fill="rgb(16,185,129)"/></svg>"#
    let tree = TkyViewNode(
        id: 1,
        kind: .container,
        frame: TkyLayoutFrame(nodeId: 1, x: 0, y: 0, width: 100, height: 100),
        children: [
            TkyViewNode(
                id: 2,
                kind: .canvas,
                frame: TkyLayoutFrame(nodeId: 2, x: 10, y: 10, width: 32, height: 32),
                canvasOpsData: ops,
                canvasSlots: [4.0]
            ),
            TkyViewNode(
                id: 3,
                kind: .svg,
                frame: TkyLayoutFrame(nodeId: 3, x: 50, y: 10, width: 24, height: 24),
                svgMarkup: svgMarkup,
                svgScale: 2.0
            ),
        ]
    )
    host.mount(tree: tree)
    guard let canvasView = host.view(for: 2), let svgView = host.view(for: 3) else {
        fail("canvas/svg views not mounted")
    }
    check(canvasView.nodeKindLabel == "canvas", "unexpected canvas kind label")
    check(svgView.nodeKindLabel == "svg", "unexpected svg kind label")
    check(canvasView.canvasOpsData == ops, "canvas ops not attached")
    check(host.updateCanvasOps(nodeId: 2, opsData: ops, slots: [12.0]), "updateCanvasOps failed")
    check(canvasView.canvasSlots == [12.0], "canvas slots not updated")
    check(!host.updateCanvasOps(nodeId: 999, opsData: ops), "missing node update must return false")
    guard let iv = svgView.svgImageView, let img = iv.image,
          let cgImg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        fail("resvg HiDPI NSImageView image missing")
    }
    check(cgImg.width == 48 && cgImg.height == 48, "expected 2x HiDPI 48x48 CGImage, got \(cgImg.width)x\(cgImg.height)")
    check(img.size.width == 24 && img.size.height == 24, "expected logical size 24x24, got \(img.size)")
    // Confirm live allocations remain zero across AppKit host lifecycle.
    check(tky_swift_live_allocations() == 0, "expected 0 live allocs before teardown")
    host.teardown()
    check(svgView.svgImageView == nil, "svgImageView not cleared on teardown")
    check(tky_swift_live_allocations() == 0, "expected 0 live allocs after teardown")
    print("CANVAS_CG_APPKIT_HOST=OK")
}

private func testCrossLangHexFixtureIfProvided() throws {
    guard CommandLine.arguments.count >= 2 else { return }
    let hex = CommandLine.arguments[1].trimmingCharacters(in: .whitespacesAndNewlines)
    let data = try TkyCanvasCGPlayer.decodeHex(hex)
    let buf = try TkyCanvasCGPlayer.renderToRGBA(width: 64, height: 64, scale: 1.0, opsData: data, slots: [10.0, 20.0])
    var nonZeroAlpha = 0
    var i = 3
    while i < buf.count {
        if buf[i] > 0 { nonZeroAlpha += 1 }
        i += 4
    }
    check(nonZeroAlpha > 0, "cross-language TCNV fixture rendered empty transparent buffer")
    print("CANVAS_CG_CROSSLANG_TCNV=OK nonZeroAlphaPixels=\(nonZeroAlpha)")
}

@main
struct TkyCanvasCGContextTestMain {
    static func main() async {
        do {
            try testAllDrawingOpsAndSlots()
            testFailClosedWireValidation()
            try await MainActor.run {
                try testAppKitCanvasMountAndUpdate()
            }
            try testCrossLangHexFixtureIfProvided()
            print("CANVAS_CG_ALL=OK")
        } catch {
            fail("unexpected error: \(error)")
        }
    }
}
