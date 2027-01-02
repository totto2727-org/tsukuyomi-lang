import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import CoreText
import Darwin
import Foundation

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
    case svg
    case canvas
}

public struct TkySvgRasterImage: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let rgba: [UInt8]

    public init(width: Int, height: Int, rgba: [UInt8]) {
        self.width = width
        self.height = height
        self.rgba = rgba
    }
}

public typealias TkySvgRasterizer = @Sendable (
    _ svgMarkup: String,
    _ width: UInt32,
    _ height: UInt32,
    _ scale: Double,
    _ fonts: [Data]
) -> TkySvgRasterImage?

public typealias TkyOffscreenRenderSvgCFn = @convention(c) (
    _ svgPtr: UnsafePointer<UInt8>?,
    _ svgLen: Int,
    _ width: UInt32,
    _ height: UInt32,
    _ scale: Double,
    _ fontsPackPtr: UnsafePointer<UInt8>?,
    _ fontsPackLen: Int,
    _ outRgba: UnsafeMutablePointer<UnsafePointer<UInt8>?>?,
    _ outLen: UnsafeMutablePointer<Int>?,
    _ outPxW: UnsafeMutablePointer<UInt32>?,
    _ outPxH: UnsafeMutablePointer<UInt32>?
) -> Int32

public struct TkyViewNode: Equatable, Sendable {
    public let id: UInt64
    public let kind: TkyViewNodeKind
    public let frame: TkyLayoutFrame
    public let text: String?
    public let children: [TkyViewNode]
    public let canvasOpsData: Data?
    public let canvasSlots: [Double]
    public let svgMarkup: String?
    public let svgFonts: [Data]
    public let svgScale: Double?

    public init(
        id: UInt64,
        kind: TkyViewNodeKind,
        frame: TkyLayoutFrame,
        text: String? = nil,
        children: [TkyViewNode] = [],
        canvasOpsData: Data? = nil,
        canvasSlots: [Double] = [],
        svgMarkup: String? = nil,
        svgFonts: [Data] = [],
        svgScale: Double? = nil
    ) {
        self.id = id
        self.kind = kind
        self.frame = frame
        self.text = text
        self.children = children
        self.canvasOpsData = canvasOpsData
        self.canvasSlots = canvasSlots
        self.svgMarkup = svgMarkup
        self.svgFonts = svgFonts
        self.svgScale = svgScale
    }
}

public enum TkyHostEvent: Equatable, Sendable {
    case click(nodeId: UInt64)
    case textChanged(nodeId: UInt64, text: String)
    case keyDown(nodeId: UInt64, key: String, keyCode: UInt16)
}

// MARK: - TCNV v1 CanvasOp -> CoreGraphics CGContext Player (nsh-style)

public enum TkyCanvasWireError: Error, Equatable, Sendable {
    case invalidMagic
    case unsupportedVersion(UInt16)
    case invalidFlags(UInt16)
    case truncated(Int)
    case unknownOpcode(UInt8, Int)
    case invalidTag(UInt8, Int)
    case trailingBytes(Int, Int)
    case limitExceeded(String)
    case invalidHex
    case invalidRenderDimensions
}

public enum TkyCanvasCGPlayer {
    private static let magic: [UInt8] = [0x54, 0x43, 0x4E, 0x56] // "TCNV"
    private static let version: UInt16 = 1
    private static let maxOps: UInt32 = 1_000_000
    private static let maxStops: UInt16 = 256
    private static let maxDash: UInt16 = 256
    private static let maxStrBytes: UInt32 = 1_048_576

    private struct RGBA {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        var cgColor: CGColor {
            CGColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }

    private struct GradientStop {
        let offset: CGFloat
        let color: RGBA
    }

    private enum Paint {
        case color(RGBA)
        case linear(x0: CGFloat, y0: CGFloat, x1: CGFloat, y1: CGFloat, stops: [GradientStop])
        case radial(x0: CGFloat, y0: CGFloat, r0: CGFloat, x1: CGFloat, y1: CGFloat, r1: CGFloat, stops: [GradientStop])
    }

    private struct Shadow {
        let color: RGBA
        let blur: CGFloat
        let offsetX: CGFloat
        let offsetY: CGFloat
    }

    private enum TextAlign: UInt8 {
        case left = 0
        case center = 1
        case right = 2
    }

    private enum TextBaseline: UInt8 {
        case alphabetic = 0
        case top = 1
        case middle = 2
        case bottom = 3
    }

    private struct DrawState {
        var globalAlpha: CGFloat = 1.0
        var shadow: Shadow? = nil
        var fillPaint: Paint = .color(RGBA(r: 0, g: 0, b: 0, a: 1))
        var strokePaint: Paint = .color(RGBA(r: 0, g: 0, b: 0, a: 1))
        var lineWidth: CGFloat = 1.0
        var lineCap: CGLineCap = .butt
        var lineJoin: CGLineJoin = .miter
        var miterLimit: CGFloat = 10.0
        var lineDash: [CGFloat] = []
        var lineDashOffset: CGFloat = 0.0
        var fontFamily: String = "Helvetica"
        var fontSize: CGFloat = 14.0
        var fontWeight: UInt16 = 400
        var textAlign: TextAlign = .left
        var textBaseline: TextBaseline = .alphabetic
    }

    private struct Reader {
        let bytes: [UInt8]
        let slots: [Double]
        var pos: Int = 0

        mutating func ensure(_ n: Int) throws {
            guard pos <= bytes.count, n >= 0, bytes.count - pos >= n else {
                throw TkyCanvasWireError.truncated(pos)
            }
        }

        mutating func u8() throws -> UInt8 {
            try ensure(1)
            let v = bytes[pos]
            pos += 1
            return v
        }

        mutating func u16() throws -> UInt16 {
            try ensure(2)
            let v = UInt16(bytes[pos]) | (UInt16(bytes[pos + 1]) << 8)
            pos += 2
            return v
        }

        mutating func u32() throws -> UInt32 {
            try ensure(4)
            let b0 = UInt32(bytes[pos])
            let b1 = UInt32(bytes[pos + 1]) << 8
            let b2 = UInt32(bytes[pos + 2]) << 16
            let b3 = UInt32(bytes[pos + 3]) << 24
            pos += 4
            return b0 | b1 | b2 | b3
        }

        mutating func f64() throws -> Double {
            try ensure(8)
            var bits: UInt64 = 0
            for i in 0..<8 {
                bits |= UInt64(bytes[pos + i]) << UInt64(i * 8)
            }
            pos += 8
            return Double(bitPattern: bits)
        }

        mutating func rgba() throws -> RGBA {
            try ensure(4)
            let r = CGFloat(bytes[pos]) / 255.0
            let g = CGFloat(bytes[pos + 1]) / 255.0
            let b = CGFloat(bytes[pos + 2]) / 255.0
            let a = CGFloat(bytes[pos + 3]) / 255.0
            pos += 4
            return RGBA(r: r, g: g, b: b, a: a)
        }

        mutating func num() throws -> CGFloat {
            let tag = try u8()
            if tag == 0 {
                let v = try f64()
                return CGFloat(v.isFinite ? v : 0.0)
            }
            if tag == 1 {
                let idx = Int(try u32())
                let v = (idx >= 0 && idx < slots.count) ? slots[idx] : 0.0
                return CGFloat(v.isFinite ? v : 0.0)
            }
            throw TkyCanvasWireError.invalidTag(tag, pos - 1)
        }

        mutating func str() throws -> String {
            let len = try u32()
            guard len <= maxStrBytes else {
                throw TkyCanvasWireError.limitExceeded("string length \(len)")
            }
            let n = Int(len)
            try ensure(n)
            let slice = bytes[pos..<(pos + n)]
            pos += n
            guard let s = String(bytes: slice, encoding: .utf8) else {
                throw TkyCanvasWireError.invalidTag(0xFF, pos - n)
            }
            return s
        }

        mutating func stops() throws -> [GradientStop] {
            let count = try u16()
            guard count <= maxStops else {
                throw TkyCanvasWireError.limitExceeded("gradient stop count \(count)")
            }
            var out: [GradientStop] = []
            out.reserveCapacity(Int(count))
            for _ in 0..<count {
                let off = min(1.0, max(0.0, try num()))
                let col = try rgba()
                out.append(GradientStop(offset: off, color: col))
            }
            return out
        }

        mutating func paint() throws -> Paint {
            let tag = try u8()
            switch tag {
            case 0:
                return .color(try rgba())
            case 1:
                let x0 = try num()
                let y0 = try num()
                let x1 = try num()
                let y1 = try num()
                return .linear(x0: x0, y0: y0, x1: x1, y1: y1, stops: try stops())
            case 2:
                let x0 = try num()
                let y0 = try num()
                let r0 = max(0.0, try num())
                let x1 = try num()
                let y1 = try num()
                let r1 = max(0.0, try num())
                return .radial(x0: x0, y0: y0, r0: r0, x1: x1, y1: y1, r1: r1, stops: try stops())
            default:
                throw TkyCanvasWireError.invalidTag(tag, pos - 1)
            }
        }
    }

    public static func decodeHex(_ hex: String) throws -> Data {
        let utf8 = Array(hex.utf8)
        guard utf8.count % 2 == 0 else {
            throw TkyCanvasWireError.invalidHex
        }
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count / 2)
        var i = 0
        while i < utf8.count {
            guard let hi = hexNibble(utf8[i]), let lo = hexNibble(utf8[i + 1]) else {
                throw TkyCanvasWireError.invalidHex
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return Data(out)
    }

    private static func hexNibble(_ b: UInt8) -> UInt8? {
        switch b {
        case 48...57: return b - 48
        case 65...70: return b - 55
        case 97...102: return b - 87
        default: return nil
        }
    }

    private static func applyStrokeState(_ st: DrawState, to ctx: CGContext) {
        ctx.setLineWidth(max(0.0, st.lineWidth))
        ctx.setLineCap(st.lineCap)
        ctx.setLineJoin(st.lineJoin)
        ctx.setMiterLimit(max(1.0, st.miterLimit))
        ctx.setLineDash(phase: st.lineDashOffset, lengths: st.lineDash)
    }

    private static let maxSaveDepth = 256
    private static let maxShadowBlurPx: CGFloat = 64.0
    private static let maxRenderDim = 8192

    private static func applyShadow(_ shadow: Shadow?, to ctx: CGContext) {
        if let sh = shadow {
            ctx.setShadow(
                offset: CGSize(width: sh.offsetX, height: sh.offsetY),
                blur: min(maxShadowBlurPx, max(0.0, sh.blur)),
                color: sh.color.cgColor
            )
        } else {
            ctx.setShadow(offset: .zero, blur: 0.0, color: nil)
        }
    }

    private static func makeCGGradient(_ stops: [GradientStop]) -> CGGradient? {
        guard !stops.isEmpty else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        colors.reserveCapacity(stops.count)
        locations.reserveCapacity(stops.count)
        for stop in stops {
            colors.append(stop.color.cgColor)
            locations.append(stop.offset)
        }
        return CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: locations)
    }

    private static func drawGradient(_ paint: Paint, into ctx: CGContext) {
        switch paint {
        case .color:
            return
        case .linear(let x0, let y0, let x1, let y1, let stops):
            guard let grad = makeCGGradient(stops) else { return }
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: x0, y: y0),
                end: CGPoint(x: x1, y: y1),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        case .radial(let x0, let y0, let r0, let x1, let y1, let r1, let stops):
            guard let grad = makeCGGradient(stops) else { return }
            ctx.drawRadialGradient(
                grad,
                startCenter: CGPoint(x: x0, y: y0),
                startRadius: r0,
                endCenter: CGPoint(x: x1, y: y1),
                endRadius: r1,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
    }

    private static func resetToUserTransform(_ transform: CGAffineTransform, baseCTM: CGAffineTransform, in ctx: CGContext) {
        let cur = ctx.ctm
        if abs(cur.a * cur.d - cur.b * cur.c) > 1e-12 {
            ctx.concatenate(cur.inverted())
        }
        ctx.concatenate(baseCTM)
        ctx.concatenate(transform)
    }

    private static func addRoundedRect(
        to path: CGMutablePath,
        x: CGFloat,
        y: CGFloat,
        w: CGFloat,
        h: CGFloat,
        radius: CGFloat
    ) {
        let r = max(0.0, min(radius, min(abs(w), abs(h)) / 2.0))
        if r <= 0.0 {
            path.addRect(CGRect(x: x, y: y, width: w, height: h))
            return
        }
        path.addRoundedRect(in: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r)
    }

    private static func makeCTFont(family: String, size: CGFloat, weight: UInt16) -> CTFont {
        let safeSize = max(1.0, size)
        let normWeight: CGFloat
        switch weight {
        case 0..<250: normWeight = -0.6
        case 250..<350: normWeight = -0.4
        case 350..<450: normWeight = 0.0
        case 450..<550: normWeight = 0.23
        case 550..<650: normWeight = 0.3
        case 650..<750: normWeight = 0.4
        case 750..<850: normWeight = 0.56
        default: normWeight = 0.62
        }
        let traits: [CFString: Any] = [kCTFontWeightTrait: normWeight]
        let attrs: [CFString: Any] = [
            kCTFontNameAttribute: family,
            kCTFontSizeAttribute: safeSize,
            kCTFontTraitsAttribute: traits,
        ]
        let desc = CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
        let weighted = CTFontCreateWithFontDescriptor(desc, safeSize, nil)
        return weighted
    }

    private static func drawText(
        _ text: String,
        x: CGFloat,
        y: CGFloat,
        stroke: Bool,
        state: DrawState,
        ctx: CGContext
    ) {
        let font = makeCTFont(family: state.fontFamily, size: state.fontSize, weight: state.fontWeight)
        let paintColor: CGColor
        switch stroke ? state.strokePaint : state.fillPaint {
        case .color(let rgba): paintColor = rgba.cgColor
        case .linear(_, _, _, _, let stops), .radial(_, _, _, _, _, _, let stops):
            paintColor = stops.first?.color.cgColor ?? RGBA(r: 0, g: 0, b: 0, a: 1).cgColor
        }
        var attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): paintColor,
        ]
        if stroke {
            attrs[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = max(0.5, state.lineWidth)
            attrs[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = paintColor
        }
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        let dx: CGFloat
        switch state.textAlign {
        case .left: dx = x
        case .center: dx = x - width * 0.5
        case .right: dx = x - width
        }
        let dy: CGFloat
        switch state.textBaseline {
        case .alphabetic: dy = y
        case .top: dy = y + ascent
        case .middle: dy = y + (ascent - descent) * 0.5
        case .bottom: dy = y - descent
        }

        ctx.saveGState()
        // Flip glyph matrix so CoreText renders right-side-up in Y-down contexts.
        ctx.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
        ctx.textPosition = CGPoint(x: dx, y: dy)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    public static func replay(opsData: Data, slots: [Double] = [], into ctx: CGContext) throws {
        var reader = Reader(bytes: Array(opsData), slots: slots)
        try reader.ensure(12)
        for i in 0..<4 {
            guard reader.bytes[i] == magic[i] else {
                throw TkyCanvasWireError.invalidMagic
            }
        }
        reader.pos = 4
        let ver = try reader.u16()
        guard ver == version else {
            throw TkyCanvasWireError.unsupportedVersion(ver)
        }
        let flags = try reader.u16()
        guard flags == 0 else {
            throw TkyCanvasWireError.invalidFlags(flags)
        }
        let opCount = try reader.u32()
        guard opCount <= maxOps else {
            throw TkyCanvasWireError.limitExceeded("op_count \(opCount)")
        }

        let baseCTM = ctx.ctm
        var state = DrawState()
        var stateStack: [DrawState] = []
        var currentPath = CGMutablePath()

        ctx.saveGState()
        defer {
            for _ in 0...stateStack.count {
                ctx.restoreGState()
            }
        }
        applyStrokeState(state, to: ctx)

        for _ in 0..<opCount {
            let op = try reader.u8()
            switch op {
            case 0x01: // Save
                guard stateStack.count < maxSaveDepth else {
                    throw TkyCanvasWireError.limitExceeded("save depth \(stateStack.count + 1)")
                }
                ctx.saveGState()
                stateStack.append(state)
            case 0x02: // Restore
                if let prev = stateStack.popLast() {
                    ctx.restoreGState()
                    state = prev
                    applyStrokeState(state, to: ctx)
                    ctx.setAlpha(state.globalAlpha)
                    applyShadow(state.shadow, to: ctx)
                }
            case 0x03: // Transform
                let a = try reader.num()
                let b = try reader.num()
                let c = try reader.num()
                let d = try reader.num()
                let e = try reader.num()
                let f = try reader.num()
                ctx.concatenate(CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f))
            case 0x04: // SetTransform
                let a = try reader.num()
                let b = try reader.num()
                let c = try reader.num()
                let d = try reader.num()
                let e = try reader.num()
                let f = try reader.num()
                resetToUserTransform(CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f), baseCTM: baseCTM, in: ctx)
            case 0x05: // ResetTransform
                resetToUserTransform(.identity, baseCTM: baseCTM, in: ctx)
            case 0x06: // SetGlobalAlpha
                let alpha = min(1.0, max(0.0, try reader.num()))
                state.globalAlpha = alpha
                ctx.setAlpha(alpha)
            case 0x07: // SetShadow
                let color = try reader.rgba()
                let blur = min(maxShadowBlurPx, max(0.0, try reader.num()))
                let ox = try reader.num()
                let oy = try reader.num()
                let sh = Shadow(color: color, blur: blur, offsetX: ox, offsetY: oy)
                state.shadow = sh
                applyShadow(sh, to: ctx)
            case 0x08: // ClearShadow
                state.shadow = nil
                applyShadow(nil, to: ctx)
            case 0x09: // SetFillStyle
                state.fillPaint = try reader.paint()
            case 0x0A: // SetStrokeStyle
                state.strokePaint = try reader.paint()
            case 0x0B: // SetLineWidth
                state.lineWidth = max(0.0, try reader.num())
                ctx.setLineWidth(state.lineWidth)
            case 0x0C: // SetLineCap
                let raw = try reader.u8()
                switch raw {
                case 0: state.lineCap = .butt
                case 1: state.lineCap = .round
                case 2: state.lineCap = .square
                default: throw TkyCanvasWireError.invalidTag(raw, reader.pos - 1)
                }
                ctx.setLineCap(state.lineCap)
            case 0x0D: // SetLineJoin
                let raw = try reader.u8()
                switch raw {
                case 0: state.lineJoin = .miter
                case 1: state.lineJoin = .round
                case 2: state.lineJoin = .bevel
                default: throw TkyCanvasWireError.invalidTag(raw, reader.pos - 1)
                }
                ctx.setLineJoin(state.lineJoin)
            case 0x0E: // SetMiterLimit
                state.miterLimit = max(1.0, try reader.num())
                ctx.setMiterLimit(state.miterLimit)
            case 0x0F: // SetLineDash
                let count = try reader.u16()
                guard count <= maxDash else {
                    throw TkyCanvasWireError.limitExceeded("line dash count \(count)")
                }
                var segs: [CGFloat] = []
                segs.reserveCapacity(Int(count))
                for _ in 0..<count {
                    segs.append(max(0.0, try reader.num()))
                }
                let offset = try reader.num()
                state.lineDash = segs
                state.lineDashOffset = offset
                ctx.setLineDash(phase: offset, lengths: segs)
            case 0x10: // BeginPath
                currentPath = CGMutablePath()
            case 0x11: // MoveTo
                currentPath.move(to: CGPoint(x: try reader.num(), y: try reader.num()))
            case 0x12: // LineTo
                let pt = CGPoint(x: try reader.num(), y: try reader.num())
                if currentPath.isEmpty { currentPath.move(to: pt) } else { currentPath.addLine(to: pt) }
            case 0x13: // QuadraticCurveTo
                let cpx = try reader.num()
                let cpy = try reader.num()
                let x = try reader.num()
                let y = try reader.num()
                if currentPath.isEmpty { currentPath.move(to: CGPoint(x: cpx, y: cpy)) }
                currentPath.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: cpx, y: cpy))
            case 0x14: // BezierCurveTo
                let c1x = try reader.num()
                let c1y = try reader.num()
                let c2x = try reader.num()
                let c2y = try reader.num()
                let x = try reader.num()
                let y = try reader.num()
                if currentPath.isEmpty { currentPath.move(to: CGPoint(x: c1x, y: c1y)) }
                currentPath.addCurve(
                    to: CGPoint(x: x, y: y),
                    control1: CGPoint(x: c1x, y: c1y),
                    control2: CGPoint(x: c2x, y: c2y)
                )
            case 0x15: // Arc
                let x = try reader.num()
                let y = try reader.num()
                let r = max(0.0, try reader.num())
                let sa = try reader.num()
                let ea = try reader.num()
                let ccw = try reader.u8()
                guard ccw == 0 || ccw == 1 else {
                    throw TkyCanvasWireError.invalidTag(ccw, reader.pos - 1)
                }
                currentPath.addArc(
                    center: CGPoint(x: x, y: y),
                    radius: r,
                    startAngle: sa,
                    endAngle: ea,
                    clockwise: ccw == 1
                )
            case 0x16: // Rect
                let x = try reader.num()
                let y = try reader.num()
                let w = try reader.num()
                let h = try reader.num()
                currentPath.addRect(CGRect(x: x, y: y, width: w, height: h))
            case 0x17: // RoundRect
                let x = try reader.num()
                let y = try reader.num()
                let w = try reader.num()
                let h = try reader.num()
                let r = try reader.num()
                addRoundedRect(to: currentPath, x: x, y: y, w: w, h: h, radius: r)
            case 0x18: // ClosePath
                currentPath.closeSubpath()
            case 0x19: // Fill
                let ruleRaw = try reader.u8()
                guard ruleRaw == 0 || ruleRaw == 1 else {
                    throw TkyCanvasWireError.invalidTag(ruleRaw, reader.pos - 1)
                }
                let rule: CGPathFillRule = (ruleRaw == 1) ? .evenOdd : .winding
                switch state.fillPaint {
                case .color(let rgba):
                    ctx.beginPath()
                    ctx.addPath(currentPath)
                    ctx.setFillColor(rgba.cgColor)
                    ctx.fillPath(using: rule)
                case .linear, .radial:
                    ctx.saveGState()
                    ctx.beginPath()
                    ctx.addPath(currentPath)
                    ctx.clip(using: rule)
                    drawGradient(state.fillPaint, into: ctx)
                    ctx.restoreGState()
                }
            case 0x1A: // Stroke
                applyStrokeState(state, to: ctx)
                switch state.strokePaint {
                case .color(let rgba):
                    ctx.beginPath()
                    ctx.addPath(currentPath)
                    ctx.setStrokeColor(rgba.cgColor)
                    ctx.strokePath()
                case .linear, .radial:
                    ctx.saveGState()
                    ctx.beginPath()
                    ctx.addPath(currentPath)
                    ctx.replacePathWithStrokedPath()
                    ctx.clip()
                    drawGradient(state.strokePaint, into: ctx)
                    ctx.restoreGState()
                }
            case 0x1B: // Clip
                let ruleRaw = try reader.u8()
                guard ruleRaw == 0 || ruleRaw == 1 else {
                    throw TkyCanvasWireError.invalidTag(ruleRaw, reader.pos - 1)
                }
                let rule: CGPathFillRule = (ruleRaw == 1) ? .evenOdd : .winding
                ctx.beginPath()
                ctx.addPath(currentPath)
                ctx.clip(using: rule)
            case 0x1C: // FillRect
                let rect = CGRect(x: try reader.num(), y: try reader.num(), width: try reader.num(), height: try reader.num())
                switch state.fillPaint {
                case .color(let rgba):
                    ctx.setFillColor(rgba.cgColor)
                    ctx.fill(rect)
                case .linear, .radial:
                    ctx.saveGState()
                    ctx.clip(to: rect)
                    drawGradient(state.fillPaint, into: ctx)
                    ctx.restoreGState()
                }
            case 0x1D: // StrokeRect
                let rect = CGRect(x: try reader.num(), y: try reader.num(), width: try reader.num(), height: try reader.num())
                applyStrokeState(state, to: ctx)
                switch state.strokePaint {
                case .color(let rgba):
                    ctx.setStrokeColor(rgba.cgColor)
                    ctx.stroke(rect)
                case .linear, .radial:
                    ctx.saveGState()
                    ctx.beginPath()
                    ctx.addRect(rect)
                    ctx.replacePathWithStrokedPath()
                    ctx.clip()
                    drawGradient(state.strokePaint, into: ctx)
                    ctx.restoreGState()
                }
            case 0x1E: // ClearRect
                let rect = CGRect(x: try reader.num(), y: try reader.num(), width: try reader.num(), height: try reader.num())
                ctx.clear(rect)
            case 0x1F: // SetFont
                state.fontFamily = try reader.str()
                state.fontSize = max(1.0, try reader.num())
                state.fontWeight = try reader.u16()
            case 0x20: // SetTextAlign
                let raw = try reader.u8()
                guard let align = TextAlign(rawValue: raw) else {
                    throw TkyCanvasWireError.invalidTag(raw, reader.pos - 1)
                }
                state.textAlign = align
            case 0x21: // SetTextBaseline
                let raw = try reader.u8()
                guard let bl = TextBaseline(rawValue: raw) else {
                    throw TkyCanvasWireError.invalidTag(raw, reader.pos - 1)
                }
                state.textBaseline = bl
            case 0x22: // FillText
                drawText(try reader.str(), x: try reader.num(), y: try reader.num(), stroke: false, state: state, ctx: ctx)
            case 0x23: // StrokeText
                drawText(try reader.str(), x: try reader.num(), y: try reader.num(), stroke: true, state: state, ctx: ctx)
            default:
                throw TkyCanvasWireError.unknownOpcode(op, reader.pos - 1)
            }
        }

        if reader.pos != reader.bytes.count {
            throw TkyCanvasWireError.trailingBytes(reader.pos, reader.bytes.count)
        }
    }

    public static func renderToRGBA(
        width: Int,
        height: Int,
        scale: Double = 1.0,
        opsData: Data,
        slots: [Double] = []
    ) throws -> [UInt8] {
        guard width > 0, height > 0, scale.isFinite, scale > 0.0 else {
            throw TkyCanvasWireError.invalidRenderDimensions
        }
        let rawW = ceil(Double(width) * scale)
        let rawH = ceil(Double(height) * scale)
        guard rawW.isFinite, rawH.isFinite,
              rawW >= 1.0, rawH >= 1.0,
              rawW <= Double(maxRenderDim), rawH <= Double(maxRenderDim) else {
            throw TkyCanvasWireError.invalidRenderDimensions
        }
        let pxW = Int(rawW)
        let pxH = Int(rawH)
        let (bytesPerRow, rowOverflow) = pxW.multipliedReportingOverflow(by: 4)
        let (totalBytes, totalOverflow) = pxH.multipliedReportingOverflow(by: bytesPerRow)
        guard !rowOverflow, !totalOverflow, totalBytes > 0 else {
            throw TkyCanvasWireError.invalidRenderDimensions
        }
        var buffer = [UInt8](repeating: 0, count: totalBytes)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        let ok: Bool = try buffer.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: pxW,
                      height: pxH,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.translateBy(x: 0.0, y: CGFloat(pxH))
            ctx.scaleBy(x: CGFloat(scale), y: CGFloat(-scale))
            try replay(opsData: opsData, slots: slots, into: ctx)
            return true
        }
        guard ok else {
            throw TkyCanvasWireError.invalidRenderDimensions
        }

        // Convert premultiplied RGBA8888 to straight RGBA8888 per canvas-wire-spec.md.
        var i = 0
        while i < buffer.count {
            let a = Int(buffer[i + 3])
            if a > 0 && a < 255 {
                buffer[i] = UInt8(min(255, (Int(buffer[i]) * 255 + a / 2) / a))
                buffer[i + 1] = UInt8(min(255, (Int(buffer[i + 1]) * 255 + a / 2) / a))
                buffer[i + 2] = UInt8(min(255, (Int(buffer[i + 2]) * 255 + a / 2) / a))
            }
            i += 4
        }
        return buffer
    }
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
    public var canvasOpsData: Data?
    public var canvasSlots: [Double]
    public var svgMarkup: String?
    public var svgFonts: [Data]
    public var svgScale: Double?
    public var svgRasterizer: TkySvgRasterizer?
    public private(set) var svgImageView: NSImageView?
    public var onClick: ((UInt64) -> Void)?
    public var onTextChanged: ((UInt64, String) -> Void)?
    public var onKeyDown: ((UInt64, String, UInt16) -> Void)?

    public init(
        nodeId: UInt64,
        nodeKindLabel: String,
        frame: NSRect,
        textContent: String = "",
        canvasOpsData: Data? = nil,
        canvasSlots: [Double] = [],
        svgMarkup: String? = nil,
        svgFonts: [Data] = [],
        svgScale: Double? = nil,
        svgRasterizer: TkySvgRasterizer? = nil
    ) {
        self.nodeId = nodeId
        self.nodeKindLabel = nodeKindLabel
        self.textContent = textContent
        self.canvasOpsData = canvasOpsData
        self.canvasSlots = canvasSlots
        self.svgMarkup = svgMarkup
        self.svgFonts = svgFonts
        self.svgScale = svgScale
        self.svgRasterizer = svgRasterizer
        super.init(frame: frame)
        if nodeKindLabel == TkyViewNodeKind.svg.rawValue {
            let iv = NSImageView(frame: self.bounds)
            iv.imageScaling = .scaleAxesIndependently
            iv.autoresizingMask = [.width, .height]
            self.addSubview(iv)
            self.svgImageView = iv
            refreshSvgImage()
        }
    }

    public required init?(coder: NSCoder) {
        return nil
    }

    public static func makeHiDpiNSImage(from raster: TkySvgRasterImage, logicalSize: NSSize) -> NSImage? {
        guard raster.width > 0, raster.height > 0,
              raster.width <= 8192, raster.height <= 8192 else {
            return nil
        }
        let (bytesPerRow, rowOverflow) = raster.width.multipliedReportingOverflow(by: 4)
        let (expectedBytes, totalOverflow) = raster.height.multipliedReportingOverflow(by: bytesPerRow)
        guard !rowOverflow, !totalOverflow, expectedBytes > 0,
              raster.rgba.count == expectedBytes else {
            return nil
        }
        var premul = raster.rgba
        var i = 0
        while i < premul.count {
            let a = Int(premul[i + 3])
            if a == 0 {
                premul[i] = 0
                premul[i + 1] = 0
                premul[i + 2] = 0
            } else if a < 255 {
                premul[i] = UInt8((Int(premul[i]) * a + 127) / 255)
                premul[i + 1] = UInt8((Int(premul[i + 1]) * a + 127) / 255)
                premul[i + 2] = UInt8((Int(premul[i + 2]) * a + 127) / 255)
            }
            i += 4
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let data = Data(premul)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: raster.width,
                  height: raster.height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: raster.width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }
        let size = (logicalSize.width.isFinite && logicalSize.height.isFinite
            && logicalSize.width > 0 && logicalSize.height > 0)
            ? logicalSize
            : NSSize(width: raster.width, height: raster.height)
        return NSImage(cgImage: cgImage, size: size)
    }

    public func setSvgMarkup(_ markup: String?, fonts: [Data] = [], scale: Double? = nil) {
        self.svgMarkup = markup
        self.svgFonts = fonts
        self.svgScale = scale
        refreshSvgImage()
    }

    public func refreshSvgImage() {
        guard let iv = svgImageView else { return }
        iv.frame = self.bounds
        guard let markup = svgMarkup, !markup.isEmpty, let rasterizer = svgRasterizer else {
            iv.image = nil
            return
        }
        let rawW = ceil(Double(self.bounds.width))
        let rawH = ceil(Double(self.bounds.height))
        guard rawW.isFinite, rawH.isFinite, rawW <= 8192.0, rawH <= 8192.0 else {
            iv.image = nil
            return
        }
        let lw = UInt32(max(1.0, rawW))
        let lh = UInt32(max(1.0, rawH))
        let backingScale = svgScale ?? Double(self.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0)
        let safeScale = (backingScale.isFinite && backingScale > 0.0) ? backingScale : 1.0
        guard let raster = rasterizer(markup, lw, lh, safeScale, svgFonts) else {
            iv.image = nil
            return
        }
        iv.image = Self.makeHiDpiNSImage(from: raster, logicalSize: self.bounds.size)
    }

    public func setCanvasOps(_ opsData: Data?, slots: [Double] = []) {
        self.canvasOpsData = opsData
        self.canvasSlots = slots
        self.needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let opsData = canvasOpsData,
              let cgCtx = NSGraphicsContext.current?.cgContext else {
            return
        }
        try? TkyCanvasCGPlayer.replay(opsData: opsData, slots: canvasSlots, into: cgCtx)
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
        canvasOpsData = nil
        canvasSlots = []
        svgMarkup = nil
        svgFonts = []
        svgScale = nil
        svgRasterizer = nil
        svgImageView?.image = nil
        svgImageView?.removeFromSuperview()
        svgImageView = nil
    }
}

@MainActor
public final class TkyAppKitHost {
    public let rootView: NSView
    public var eventHandler: ((TkyHostEvent) -> Void)?
    public var svgRasterizer: TkySvgRasterizer?
    private var viewsById: [UInt64: TkyHostedNSView] = [:]

    public static func makeResvgRasterizer(cFn: TkyOffscreenRenderSvgCFn) -> TkySvgRasterizer {
        return { svgMarkup, width, height, scale, fonts in
            var packed = Data()
            var countLE = UInt32(fonts.count).littleEndian
            withUnsafeBytes(of: &countLE) { packed.append(contentsOf: $0) }
            for font in fonts {
                var lenLE = UInt32(font.count).littleEndian
                withUnsafeBytes(of: &lenLE) { packed.append(contentsOf: $0) }
                packed.append(font)
            }
            let svgBytes = Array(svgMarkup.utf8)
            var outPtr: UnsafePointer<UInt8>? = nil
            var outLen: Int = 0
            var outW: UInt32 = 0
            var outH: UInt32 = 0
            let rc: Int32 = svgBytes.withUnsafeBufferPointer { svgBuf in
                packed.withUnsafeBytes { fontBuf in
                    let fPtr = fontBuf.bindMemory(to: UInt8.self).baseAddress
                    return cFn(
                        svgBuf.baseAddress,
                        svgBuf.count,
                        width,
                        height,
                        scale,
                        fPtr,
                        packed.count,
                        &outPtr,
                        &outLen,
                        &outW,
                        &outH
                    )
                }
            }
            guard rc == 0, let ptr = outPtr, outLen > 0, outW > 0, outH > 0 else {
                return nil
            }
            let rgba = Array(UnsafeBufferPointer(start: ptr, count: outLen))
            return TkySvgRasterImage(width: Int(outW), height: Int(outH), rgba: rgba)
        }
    }

    public init(
        frame: NSRect = NSRect(x: 0, y: 0, width: 1280, height: 720),
        svgRasterizer: TkySvgRasterizer? = nil
    ) {
        self.rootView = TkyRootFlippedView(frame: frame)
        self.svgRasterizer = svgRasterizer
    }

    public func mount(tree: TkyViewNode) {
        clearMountedViews()
        let rootHosted = buildView(for: tree)
        rootView.addSubview(rootHosted)
    }

    private static func sanitizeRect(x: Double, y: Double, width: Double, height: Double) -> NSRect {
        let sx = x.isFinite ? x : 0.0
        let sy = y.isFinite ? y : 0.0
        let sw = (width.isFinite && width > 0.0) ? min(width, 8192.0) : 0.0
        let sh = (height.isFinite && height > 0.0) ? min(height, 8192.0) : 0.0
        return NSRect(x: sx, y: sy, width: sw, height: sh)
    }

    private func buildView(for node: TkyViewNode) -> TkyHostedNSView {
        let rect = Self.sanitizeRect(
            x: node.frame.x,
            y: node.frame.y,
            width: node.frame.width,
            height: node.frame.height
        )
        let view = TkyHostedNSView(
            nodeId: node.id,
            nodeKindLabel: node.kind.rawValue,
            frame: rect,
            textContent: node.text ?? "",
            canvasOpsData: node.canvasOpsData,
            canvasSlots: node.canvasSlots,
            svgMarkup: node.svgMarkup,
            svgFonts: node.svgFonts,
            svgScale: node.svgScale,
            svgRasterizer: node.kind == .svg ? svgRasterizer : nil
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

    @discardableResult
    public func updateCanvasOps(nodeId: UInt64, opsData: Data?, slots: [Double] = []) -> Bool {
        guard let view = viewsById[nodeId] else {
            return false
        }
        view.setCanvasOps(opsData, slots: slots)
        return true
    }

    @discardableResult
    public func updateSvgMarkup(
        nodeId: UInt64,
        svgMarkup: String?,
        fonts: [Data] = [],
        scale: Double? = nil
    ) -> Bool {
        guard let view = viewsById[nodeId], view.nodeKindLabel == TkyViewNodeKind.svg.rawValue else {
            return false
        }
        view.svgRasterizer = svgRasterizer
        view.setSvgMarkup(svgMarkup, fonts: fonts, scale: scale)
        return true
    }

    public func updateFrames(_ frames: [TkyLayoutFrame]) {
        for frame in frames {
            guard let view = viewsById[frame.nodeId] else {
                continue
            }
            view.frame = Self.sanitizeRect(
                x: frame.x,
                y: frame.y,
                width: frame.width,
                height: frame.height
            )
        }
    }

    public func applyLayoutFrames(from slab: TkySwiftSlab) throws {
        try slab.withUnsafeInt64Buffer { buf in
            guard buf.count % 5 == 0 else {
                throw TkyTypedError(
                    tag: TkyTypedError.swiftBridgeErrorTag,
                    message: "layout frame slab length must be a multiple of 5 (got \(buf.count))"
                )
            }
            for i in stride(from: 0, to: buf.count, by: 5) {
                let nodeId = UInt64(bitPattern: buf[i])
                viewsById[nodeId]?.frame = Self.sanitizeRect(
                    x: Double(buf[i + 1]),
                    y: Double(buf[i + 2]),
                    width: Double(buf[i + 3]),
                    height: Double(buf[i + 4])
                )
            }
        }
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

// MARK: - GAP-11: Live macOS AppKit Host Primitives

public enum TkyDesktopEvent: Equatable, Sendable {
    case windowClosed
    case windowFocused
    case trayClicked
    case menuAction(id: String)
    case hotkeyTriggered(id: String, shortcut: String)
    case toggleChanged(id: String, isOn: Bool)
    case buttonClicked(id: String)
    case appWillTerminate

    public var kind: String {
        switch self {
        case .windowClosed: return "window_closed"
        case .windowFocused: return "window_focused"
        case .trayClicked: return "tray_clicked"
        case .menuAction: return "menu_action"
        case .hotkeyTriggered: return "hotkey_triggered"
        case .toggleChanged: return "toggle_changed"
        case .buttonClicked: return "button_clicked"
        case .appWillTerminate: return "app_will_terminate"
        }
    }

    public var identifier: String {
        switch self {
        case .menuAction(let id): return id
        case .hotkeyTriggered(let id, _): return id
        case .toggleChanged(let id, _): return id
        case .buttonClicked(let id): return id
        default: return ""
        }
    }

    public var payload: String {
        switch self {
        case .hotkeyTriggered(_, let shortcut): return shortcut
        case .toggleChanged(_, let isOn): return isOn ? "true" : "false"
        default: return ""
        }
    }
}

public protocol TkyDesktopEventSink: Sendable {
    func emit(_ event: TkyDesktopEvent)
}

public protocol TkyDesktopEventSinkCapProxy: Sendable {
    func DesktopEventSink_onDesktopEvent(_ kind: String, _ id: String, _ payload: String) throws
}

public final class TkyClosureEventSink: TkyDesktopEventSink, @unchecked Sendable {
    private let handler: @Sendable (TkyDesktopEvent) -> Void

    public init(_ handler: @escaping @Sendable (TkyDesktopEvent) -> Void) {
        self.handler = handler
    }

    public func emit(_ event: TkyDesktopEvent) {
        handler(event)
    }
}

public final class TkyDesktopEventPump: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.tsukuyomi.appkit.event-pump", qos: .userInitiated)
    private let lock = NSLock()
    private var sink: (any TkyDesktopEventSink)?
    private var stopped = false

    public init(sink: (any TkyDesktopEventSink)? = nil) {
        self.sink = sink
    }

    public func setSink(_ sink: (any TkyDesktopEventSink)?) {
        lock.lock()
        self.sink = sink
        self.stopped = false
        lock.unlock()
    }

    public func enqueue(_ event: TkyDesktopEvent) {
        lock.lock()
        guard !stopped, let currentSink = sink else {
            lock.unlock()
            return
        }
        queue.async {
            currentSink.emit(event)
        }
        lock.unlock()
    }

    public func stopAndDrain() {
        lock.lock()
        stopped = true
        lock.unlock()
        queue.sync {}
        lock.lock()
        sink = nil
        lock.unlock()
    }
}

public enum TkyDesktopActivationPolicy: String, Equatable, Sendable, Codable {
    case regular
    case accessory
    case prohibited

    @MainActor
    public var nsPolicy: NSApplication.ActivationPolicy {
        switch self {
        case .regular: return .regular
        case .accessory: return .accessory
        case .prohibited: return .prohibited
        }
    }
}

public struct TkyWindowBounds: Equatable, Sendable, Codable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct TkyDesktopWindowConfig: Equatable, Sendable, Codable {
    public let title: String
    public let width: Double
    public let height: Double
    public let minWidth: Double
    public let minHeight: Double
    public let defaultVisible: Bool
    public let hideOnClose: Bool
    public let moveToActiveSpace: Bool
    public let bounds: TkyWindowBounds?

    private enum CodingKeys: String, CodingKey {
        case title
        case width
        case height
        case minWidth
        case minHeight
        case defaultVisible
        case hideOnClose
        case moveToActiveSpace
        case bounds
    }

    public init(
        title: String = "Tsukuyomi",
        width: Double = 720,
        height: Double = 440,
        minWidth: Double = 480,
        minHeight: Double = 300,
        defaultVisible: Bool = false,
        hideOnClose: Bool = true,
        moveToActiveSpace: Bool = false,
        bounds: TkyWindowBounds? = nil
    ) {
        self.title = title
        self.width = width
        self.height = height
        self.minWidth = minWidth
        self.minHeight = minHeight
        self.defaultVisible = defaultVisible
        self.hideOnClose = hideOnClose
        self.moveToActiveSpace = moveToActiveSpace
        self.bounds = bounds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try c.decode(String.self, forKey: .title)
        self.width = try c.decode(Double.self, forKey: .width)
        self.height = try c.decode(Double.self, forKey: .height)
        self.minWidth = try c.decode(Double.self, forKey: .minWidth)
        self.minHeight = try c.decode(Double.self, forKey: .minHeight)
        self.defaultVisible = try c.decode(Bool.self, forKey: .defaultVisible)
        self.hideOnClose = try c.decode(Bool.self, forKey: .hideOnClose)
        self.moveToActiveSpace = try c.decodeIfPresent(Bool.self, forKey: .moveToActiveSpace) ?? false
        self.bounds = try c.decodeIfPresent(TkyWindowBounds.self, forKey: .bounds)
    }
}

public struct TkyDesktopAppConfig: Equatable, Sendable, Codable {
    public let appName: String
    public let activationPolicy: TkyDesktopActivationPolicy
    public let backgroundLaunch: Bool
    public let window: TkyDesktopWindowConfig

    public init(
        appName: String = "Tsukuyomi",
        activationPolicy: TkyDesktopActivationPolicy = .regular,
        backgroundLaunch: Bool = false,
        window: TkyDesktopWindowConfig = TkyDesktopWindowConfig()
    ) {
        self.appName = appName
        self.activationPolicy = activationPolicy
        self.backgroundLaunch = backgroundLaunch
        self.window = window
    }

    public static func fromJsonString(_ json: String) throws -> TkyDesktopAppConfig {
        guard let data = json.data(using: .utf8) else {
            throw TkyTypedError(tag: TkyTypedError.swiftBridgeErrorTag, message: "invalid UTF-8 app config JSON")
        }
        return try JSONDecoder().decode(TkyDesktopAppConfig.self, from: data)
    }
}

public struct TkyMenuItemSpec: Equatable, Sendable, Codable {
    public let id: String
    public let title: String
    public let keyEquivalent: String
    public let modifiers: [String]
    public let isSeparator: Bool

    public init(
        id: String,
        title: String,
        keyEquivalent: String = "",
        modifiers: [String] = [],
        isSeparator: Bool = false
    ) {
        self.id = id
        self.title = title
        self.keyEquivalent = keyEquivalent
        self.modifiers = modifiers
        self.isSeparator = isSeparator
    }

    public static func separator() -> TkyMenuItemSpec {
        return TkyMenuItemSpec(id: "", title: "", isSeparator: true)
    }

    @MainActor
    public var nsModifierMask: NSEvent.ModifierFlags {
        var mask: NSEvent.ModifierFlags = []
        for raw in modifiers {
            switch raw.lowercased() {
            case "cmd", "command", "meta", "super", "mod": mask.insert(.command)
            case "ctrl", "control": mask.insert(.control)
            case "alt", "opt", "option": mask.insert(.option)
            case "shift": mask.insert(.shift)
            default: break
            }
        }
        return mask
    }

    public static func defaults(appName: String) -> [TkyMenuItemSpec] {
        return [
            TkyMenuItemSpec(id: "copy", title: "Copy", keyEquivalent: "c", modifiers: ["cmd"]),
            TkyMenuItemSpec(id: "close_window", title: "Close Window", keyEquivalent: "w", modifiers: ["cmd"]),
            TkyMenuItemSpec.separator(),
            TkyMenuItemSpec(id: "quit", title: "Quit \(appName)", keyEquivalent: "q", modifiers: ["cmd"]),
        ]
    }

    public static func arrayFromJsonString(_ json: String) throws -> [TkyMenuItemSpec] {
        guard let data = json.data(using: .utf8) else {
            throw TkyTypedError(tag: TkyTypedError.swiftBridgeErrorTag, message: "invalid UTF-8 menu items JSON")
        }
        return try JSONDecoder().decode([TkyMenuItemSpec].self, from: data)
    }
}

public struct TkyStatusTrayConfig: Equatable, Sendable, Codable {
    public let tooltip: String
    public let title: String
    public let iconPath: String?
    public let symbolName: String?
    public let isTemplate: Bool
    public let menuItems: [TkyMenuItemSpec]

    public init(
        tooltip: String = "",
        title: String = "",
        iconPath: String? = nil,
        symbolName: String? = nil,
        isTemplate: Bool = true,
        menuItems: [TkyMenuItemSpec] = []
    ) {
        self.tooltip = tooltip
        self.title = title
        self.iconPath = iconPath
        self.symbolName = symbolName
        self.isTemplate = isTemplate
        self.menuItems = menuItems
    }

    public static func fromJsonString(_ json: String) throws -> TkyStatusTrayConfig {
        guard let data = json.data(using: .utf8) else {
            throw TkyTypedError(tag: TkyTypedError.swiftBridgeErrorTag, message: "invalid UTF-8 tray config JSON")
        }
        return try JSONDecoder().decode(TkyStatusTrayConfig.self, from: data)
    }

    public static func resolveTrayIconPath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty else { return nil }
        if !rawPath.hasPrefix("/") {
            let nsPath = rawPath as NSString
            let dir = nsPath.deletingLastPathComponent
            let fileName = nsPath.lastPathComponent
            let ext = (fileName as NSString).pathExtension
            let stem = (fileName as NSString).deletingPathExtension
            if !stem.isEmpty {
                let extArg: String? = ext.isEmpty ? nil : ext
                let bundled: String? = dir.isEmpty
                    ? Bundle.main.path(forResource: stem, ofType: extArg)
                    : Bundle.main.path(forResource: stem, ofType: extArg, inDirectory: dir)
                if let bundled, FileManager.default.fileExists(atPath: bundled) {
                    return bundled
                }
            }
        }
        if FileManager.default.fileExists(atPath: rawPath) {
            return rawPath
        }
        return nil
    }
}

public struct TkyHotkeyRegistrationSpec: Equatable, Sendable, Codable {
    public let id: String
    public let shortcut: String

    public init(id: String, shortcut: String) {
        self.id = id
        self.shortcut = shortcut
    }

    public static func arrayFromJsonString(_ json: String) throws -> [TkyHotkeyRegistrationSpec] {
        guard let data = json.data(using: .utf8) else {
            throw TkyTypedError(tag: TkyTypedError.swiftBridgeErrorTag, message: "invalid UTF-8 hotkeys JSON")
        }
        return try JSONDecoder().decode([TkyHotkeyRegistrationSpec].self, from: data)
    }
}

public func tkyResolveBundleResourcePath(name: String, ext: String) -> String? {
    guard !name.isEmpty else { return nil }
    let extArg: String? = ext.isEmpty ? nil : ext
    if let bundled = Bundle.main.path(forResource: name, ofType: extArg),
       FileManager.default.fileExists(atPath: bundled) {
        return bundled
    }
    return nil
}

public func tkyCheckSystemPermissionStatus(_ kindName: String) -> String {
    switch kindName {
    case "accessibility":
        return AXIsProcessTrusted() ? "granted" : "denied"
    default:
        return "unsupported"
    }
}

public func tkyRequestSystemPermissionStatus(_ kindName: String) -> String {
    switch kindName {
    case "accessibility":
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts) ? "granted" : "denied"
    default:
        return "unsupported"
    }
}

public func tkyCheckOsMainThread() throws -> Bool {
    return try tkyRunOnMainThread { () -> Bool in
        return pthread_main_np() == 1
    }
}

public struct TkyNormalizedShortcut: Equatable, Sendable {
    public let canonical: String
    public let modifiers: [String]
    public let key: String
    public let carbonModifiers: UInt32
    public let carbonKeyCode: UInt32
}

public enum TkyHotkeyError: Error, Equatable, Sendable {
    case invalidShortcut(String)
    case duplicateShortcut(String)
    case duplicateId(String)
    case carbonRegisterFailed(OSStatus)
}

@MainActor
public final class TkyHotkeyManager {
    private static let hotkeySignature: OSType = 0x544B5948 // "TKYH"

    private struct Registration {
        let leaseToken: UInt64
        let id: String
        let canonical: String
        let hotKeyId: UInt32
        let hotKeyRef: EventHotKeyRef?
    }

    private let useSystemCarbon: Bool
    private var nextLeaseToken: UInt64 = 1
    private var nextHotKeyId: UInt32 = 1
    private var registrationsByLease: [UInt64: Registration] = [:]
    private var leaseByCanonical: [String: UInt64] = [:]
    private var leaseById: [String: UInt64] = [:]
    private var leaseByHotKeyId: [UInt32: UInt64] = [:]
    private var eventHandlerRef: EventHandlerRef?
    public var onHotkey: ((String, String) -> Void)?

    public init(useSystemCarbon: Bool = true) {
        self.useSystemCarbon = useSystemCarbon
    }

    public var activeCount: Int {
        return registrationsByLease.count
    }

    public static func normalizeShortcut(_ raw: String) -> TkyNormalizedShortcut? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard parts.count >= 2 else { return nil }
        var mods = Set<String>()
        var keyToken: String? = nil

        for part in parts {
            guard !part.isEmpty else { return nil }
            switch part {
            case "cmd", "cmdorctrl", "command", "meta", "mod", "super", "win":
                mods.insert("cmd")
            case "ctrl", "control":
                mods.insert("ctrl")
            case "alt", "opt", "option":
                mods.insert("alt")
            case "shift":
                mods.insert("shift")
            default:
                guard keyToken == nil else { return nil }
                keyToken = normalizeKeyToken(part)
                guard keyToken != nil else { return nil }
            }
        }
        guard !mods.isEmpty, let key = keyToken, let keyCode = carbonKeyCode(for: key) else {
            return nil
        }

        let orderedMods = ["alt", "cmd", "ctrl", "shift"].filter { mods.contains($0) }
        // Keep canonical ordering matching GlossShift contract: cmd, ctrl, alt, shift + key.
        let canonicalOrder = ["cmd", "ctrl", "alt", "shift"].filter { mods.contains($0) }
        var carbonMods: UInt32 = 0
        for m in orderedMods {
            switch m {
            case "cmd": carbonMods |= UInt32(cmdKey)
            case "ctrl": carbonMods |= UInt32(controlKey)
            case "alt": carbonMods |= UInt32(optionKey)
            case "shift": carbonMods |= UInt32(shiftKey)
            default: break
            }
        }
        let canonical = (canonicalOrder + [key]).joined(separator: "+")
        return TkyNormalizedShortcut(
            canonical: canonical,
            modifiers: canonicalOrder,
            key: key,
            carbonModifiers: carbonMods,
            carbonKeyCode: keyCode
        )
    }

    private static func normalizeKeyToken(_ raw: String) -> String? {
        if raw.count == 1, let ch = raw.utf8.first {
            if (ch >= 97 && ch <= 122) || (ch >= 48 && ch <= 57) {
                return raw
            }
            switch raw {
            case "-", "=", "[", "]", "\\", ";", "'", ",", ".", "/", "`":
                return raw
            default:
                return nil
            }
        }
        if raw.hasPrefix("key"), raw.count == 4, let ch = raw.utf8.last, ch >= 97 && ch <= 122 {
            return String(UnicodeScalar(ch))
        }
        if raw.hasPrefix("digit"), raw.count == 6, let ch = raw.utf8.last, ch >= 48 && ch <= 57 {
            return String(UnicodeScalar(ch))
        }
        switch raw {
        case "space": return "space"
        case "enter", "return": return "enter"
        case "tab": return "tab"
        case "escape", "esc": return "escape"
        case "backspace": return "backspace"
        case "delete": return "delete"
        case "minus": return "-"
        case "equal": return "="
        case "bracketleft": return "["
        case "bracketright": return "]"
        case "backslash": return "\\"
        case "semicolon": return ";"
        case "quote": return "'"
        case "comma": return ","
        case "period": return "."
        case "slash": return "/"
        case "backquote": return "`"
        default: return nil
        }
    }

    private static func carbonKeyCode(for key: String) -> UInt32? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
            "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon,
            "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
            "/": kVK_ANSI_Slash, "`": kVK_ANSI_Grave,
            "space": kVK_Space, "enter": kVK_Return, "tab": kVK_Tab,
            "escape": kVK_Escape, "backspace": kVK_Delete, "delete": kVK_ForwardDelete,
        ]
        guard let code = map[key] else { return nil }
        return UInt32(code)
    }

    private func installEventHandlerIfNeeded() throws {
        guard useSystemCarbon, eventHandlerRef == nil else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef? = nil
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyId = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyId
                )
                guard paramStatus == noErr,
                      hotKeyId.signature == TkyHotkeyManager.hotkeySignature else {
                    return OSStatus(eventNotHandledErr)
                }
                let hkId = hotKeyId.id
                let handled = MainActor.assumeIsolated {
                    let mgr = Unmanaged<TkyHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                    return mgr.fire(hotKeyId: hkId)
                }
                return handled ? noErr : OSStatus(eventNotHandledErr)
            },
            1,
            &spec,
            selfPtr,
            &handlerRef
        )
        guard status == noErr else {
            throw TkyHotkeyError.carbonRegisterFailed(status)
        }
        eventHandlerRef = handlerRef
    }

    private func fire(hotKeyId: UInt32) -> Bool {
        guard let lease = leaseByHotKeyId[hotKeyId],
              let reg = registrationsByLease[lease] else {
            return false
        }
        onHotkey?(reg.id, reg.canonical)
        return true
    }

    public func register(id: String, shortcut: String) throws -> UInt64 {
        guard !id.isEmpty, let norm = Self.normalizeShortcut(shortcut) else {
            throw TkyHotkeyError.invalidShortcut(shortcut)
        }
        if leaseByCanonical[norm.canonical] != nil {
            throw TkyHotkeyError.duplicateShortcut(norm.canonical)
        }
        if leaseById[id] != nil {
            throw TkyHotkeyError.duplicateId(id)
        }

        try installEventHandlerIfNeeded()

        let lease = nextLeaseToken
        nextLeaseToken &+= 1
        if nextLeaseToken == 0 { nextLeaseToken = 1 }

        let hkId = nextHotKeyId
        nextHotKeyId &+= 1
        if nextHotKeyId == 0 { nextHotKeyId = 1 }

        var ref: EventHotKeyRef? = nil
        if useSystemCarbon {
            let carbonId = EventHotKeyID(signature: Self.hotkeySignature, id: hkId)
            let status = RegisterEventHotKey(
                norm.carbonKeyCode,
                norm.carbonModifiers,
                carbonId,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            guard status == noErr else {
                throw TkyHotkeyError.carbonRegisterFailed(status)
            }
        }

        let reg = Registration(
            leaseToken: lease,
            id: id,
            canonical: norm.canonical,
            hotKeyId: hkId,
            hotKeyRef: ref
        )
        registrationsByLease[lease] = reg
        leaseByCanonical[norm.canonical] = lease
        leaseById[id] = lease
        leaseByHotKeyId[hkId] = lease
        return lease
    }

    @discardableResult
    public func unregister(leaseToken: UInt64) -> Bool {
        guard let reg = registrationsByLease.removeValue(forKey: leaseToken) else {
            return false
        }
        leaseByCanonical.removeValue(forKey: reg.canonical)
        leaseById.removeValue(forKey: reg.id)
        leaseByHotKeyId.removeValue(forKey: reg.hotKeyId)
        if let ref = reg.hotKeyRef {
            UnregisterEventHotKey(ref)
        }
        return true
    }

    public func unregisterAll() {
        let leases = Array(registrationsByLease.keys)
        for lease in leases {
            _ = unregister(leaseToken: lease)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    @discardableResult
    public func simulateHotkey(shortcut: String) -> Bool {
        guard let norm = Self.normalizeShortcut(shortcut),
              let lease = leaseByCanonical[norm.canonical],
              let reg = registrationsByLease[lease] else {
            return false
        }
        onHotkey?(reg.id, reg.canonical)
        return true
    }
}

// MARK: - GAP-12: Interactive AppKit Widget Backing

public enum TkyPaneRenderMode: String, Equatable, Sendable, Codable {
    case plain
    case markdown
}

public struct TkyActionButtonSpec: Equatable, Sendable, Codable {
    public let id: String
    public let title: String
    public let isEnabled: Bool
    public let isPrimary: Bool

    public init(id: String, title: String, isEnabled: Bool = true, isPrimary: Bool = false) {
        self.id = id
        self.title = title
        self.isEnabled = isEnabled
        self.isPrimary = isPrimary
    }
}

public struct TkyPaneSnapshot: Equatable, Sendable, Codable {
    public let id: String
    public let title: String
    public let content: String
    public let mode: TkyPaneRenderMode
    public let copyButtonId: String
    public let copyButtonTitle: String

    public init(
        id: String,
        title: String,
        content: String,
        mode: TkyPaneRenderMode = .plain,
        copyButtonId: String = "",
        copyButtonTitle: String = "Copy"
    ) {
        self.id = id
        self.title = title
        self.content = content
        self.mode = mode
        self.copyButtonId = copyButtonId
        self.copyButtonTitle = copyButtonTitle
    }
}

public struct TkyPanelProgress: Equatable, Sendable, Codable {
    public let permille: Int?
    public let detail: String

    private enum CodingKeys: String, CodingKey {
        case permille
        case detail
    }

    public init(permille: Int? = nil, detail: String = "") {
        self.permille = permille
        self.detail = detail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.permille = try c.decodeIfPresent(Int.self, forKey: .permille)
        self.detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
    }
}

public struct TkyDesktopPanelSnapshot: Equatable, Sendable, Codable {
    public let title: String
    public let subtitle: String
    public let toggleId: String
    public let toggleLabel: String
    public let toggleOn: Bool
    public let statusText: String
    public let isError: Bool
    public let progress: TkyPanelProgress?
    public let statusAction: TkyActionButtonSpec?
    public let leftPane: TkyPaneSnapshot
    public let rightPane: TkyPaneSnapshot
    public let actions: [TkyActionButtonSpec]

    private enum CodingKeys: String, CodingKey {
        case title
        case subtitle
        case toggleId
        case toggleLabel
        case toggleOn
        case statusText
        case isError
        case progress
        case statusAction
        case leftPane
        case rightPane
        case actions
    }

    public init(
        title: String,
        subtitle: String = "",
        toggleId: String = "plain_mode",
        toggleLabel: String = "Plain text",
        toggleOn: Bool = false,
        statusText: String = "",
        isError: Bool = false,
        progress: TkyPanelProgress? = nil,
        statusAction: TkyActionButtonSpec? = nil,
        leftPane: TkyPaneSnapshot,
        rightPane: TkyPaneSnapshot,
        actions: [TkyActionButtonSpec] = []
    ) {
        self.title = title
        self.subtitle = subtitle
        self.toggleId = toggleId
        self.toggleLabel = toggleLabel
        self.toggleOn = toggleOn
        self.statusText = statusText
        self.isError = isError
        self.progress = progress
        self.statusAction = statusAction
        self.leftPane = leftPane
        self.rightPane = rightPane
        self.actions = actions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try c.decode(String.self, forKey: .title)
        self.subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        self.toggleId = try c.decode(String.self, forKey: .toggleId)
        self.toggleLabel = try c.decode(String.self, forKey: .toggleLabel)
        self.toggleOn = try c.decode(Bool.self, forKey: .toggleOn)
        self.statusText = try c.decode(String.self, forKey: .statusText)
        self.isError = try c.decode(Bool.self, forKey: .isError)
        self.progress = try c.decodeIfPresent(TkyPanelProgress.self, forKey: .progress)
        self.statusAction = try c.decodeIfPresent(TkyActionButtonSpec.self, forKey: .statusAction)
        self.leftPane = try c.decode(TkyPaneSnapshot.self, forKey: .leftPane)
        self.rightPane = try c.decode(TkyPaneSnapshot.self, forKey: .rightPane)
        self.actions = try c.decodeIfPresent([TkyActionButtonSpec].self, forKey: .actions) ?? []
    }

    public static func fromJsonString(_ json: String) throws -> TkyDesktopPanelSnapshot {
        guard let data = json.data(using: .utf8) else {
            throw TkyTypedError(tag: TkyTypedError.swiftBridgeErrorTag, message: "invalid UTF-8 panel snapshot JSON")
        }
        return try JSONDecoder().decode(TkyDesktopPanelSnapshot.self, from: data)
    }
}

/// XSS-safe pure-AppKit Markdown -> NSAttributedString renderer.
/// Raw HTML and math are disabled (html=false, math=false); links are restricted to http/https.
public enum TkyMarkdownAttributedRenderer {
    public static func isAllowedLinkURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            return nil
        }
        return url
    }

    public static func render(
        _ markdown: String,
        baseFontSize: CGFloat = 13,
        textColor: NSColor = .labelColor
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let baseFont = NSFont.systemFont(ofSize: baseFontSize)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(11, baseFontSize - 1), weight: .regular)
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var inFence = false
        var fenceLines: [String] = []

        func appendNewlineIfNeeded() {
            if out.length > 0 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .foregroundColor: textColor]))
            }
        }

        func flushFence() {
            let block = fenceLines.joined(separator: "\n")
            fenceLines.removeAll()
            appendNewlineIfNeeded()
            out.append(NSAttributedString(string: block, attributes: [
                .font: codeFont,
                .foregroundColor: textColor,
                .backgroundColor: NSColor.quaternaryLabelColor,
            ]))
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inFence {
                    flushFence()
                    inFence = false
                } else {
                    inFence = true
                }
                continue
            }
            if inFence {
                fenceLines.append(line)
                continue
            }
            appendNewlineIfNeeded()

            if trimmed.hasPrefix("### ") {
                out.append(renderInline(String(trimmed.dropFirst(4)), size: baseFontSize + 1, weight: .semibold, color: textColor))
            } else if trimmed.hasPrefix("## ") {
                out.append(renderInline(String(trimmed.dropFirst(3)), size: baseFontSize + 2.5, weight: .semibold, color: textColor))
            } else if trimmed.hasPrefix("# ") {
                out.append(renderInline(String(trimmed.dropFirst(2)), size: baseFontSize + 4, weight: .bold, color: textColor))
            } else if trimmed.hasPrefix("> ") {
                out.append(NSAttributedString(string: "│ ", attributes: [.font: baseFont, .foregroundColor: NSColor.secondaryLabelColor]))
                out.append(renderInline(String(trimmed.dropFirst(2)), size: baseFontSize, weight: .regular, color: .secondaryLabelColor))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                out.append(NSAttributedString(string: "• ", attributes: [.font: baseFont, .foregroundColor: textColor]))
                out.append(renderInline(String(trimmed.dropFirst(2)), size: baseFontSize, weight: .regular, color: textColor))
            } else {
                out.append(renderInline(line, size: baseFontSize, weight: .regular, color: textColor))
            }
        }
        // Tolerate unclosed streaming code fences without dropping content.
        if inFence && !fenceLines.isEmpty {
            flushFence()
        }
        return out
    }

    private static func renderInline(
        _ line: String,
        size: CGFloat,
        weight: NSFont.Weight,
        color: NSColor
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let baseFont = NSFont.systemFont(ofSize: size, weight: weight)
        let boldFont = NSFont.systemFont(ofSize: size, weight: .bold)
        let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(11, size - 1), weight: .regular)

        let chars = Array(line)
        var i = 0
        var plainBuf = ""

        func flushPlain() {
            if !plainBuf.isEmpty {
                out.append(NSAttributedString(string: plainBuf, attributes: [.font: baseFont, .foregroundColor: color]))
                plainBuf.removeAll(keepingCapacity: true)
            }
        }

        while i < chars.count {
            let ch = chars[i]
            if ch == "`" {
                if let end = chars[(i + 1)...].firstIndex(of: "`") {
                    flushPlain()
                    let code = String(chars[(i + 1)..<end])
                    out.append(NSAttributedString(string: code, attributes: [
                        .font: codeFont,
                        .foregroundColor: color,
                        .backgroundColor: NSColor.quaternaryLabelColor,
                    ]))
                    i = end + 1
                    continue
                }
            }
            if ch == "*", i + 1 < chars.count, chars[i + 1] == "*" {
                var end: Int? = nil
                var j = i + 2
                while j + 1 < chars.count {
                    if chars[j] == "*" && chars[j + 1] == "*" { end = j; break }
                    j += 1
                }
                if let close = end {
                    flushPlain()
                    let inner = String(chars[(i + 2)..<close])
                    out.append(NSAttributedString(string: inner, attributes: [.font: boldFont, .foregroundColor: color]))
                    i = close + 2
                    continue
                }
            }
            if ch == "*" {
                if let end = chars[(i + 1)...].firstIndex(of: "*"), end > i + 1 {
                    flushPlain()
                    let inner = String(chars[(i + 1)..<end])
                    out.append(NSAttributedString(string: inner, attributes: [.font: italicFont, .foregroundColor: color]))
                    i = end + 1
                    continue
                }
            }
            if ch == "[", let closeBracket = chars[(i + 1)...].firstIndex(of: "]"),
               closeBracket + 1 < chars.count, chars[closeBracket + 1] == "(",
               let closeParen = chars[(closeBracket + 2)...].firstIndex(of: ")") {
                let label = String(chars[(i + 1)..<closeBracket])
                let rawUrl = String(chars[(closeBracket + 2)..<closeParen])
                flushPlain()
                if let safeUrl = isAllowedLinkURL(rawUrl) {
                    out.append(NSAttributedString(string: label, attributes: [
                        .font: baseFont,
                        .foregroundColor: NSColor.linkColor,
                        .link: safeUrl,
                    ]))
                } else {
                    out.append(NSAttributedString(string: label, attributes: [.font: baseFont, .foregroundColor: color]))
                }
                i = closeParen + 1
                continue
            }
            plainBuf.append(ch)
            i += 1
        }
        flushPlain()
        return out
    }
}

@MainActor
public final class TkyInteractivePanelView: NSView {
    public let titleLabel = NSTextField(labelWithString: "")
    public let subtitleLabel = NSTextField(labelWithString: "")
    public let toggleLabel = NSTextField(labelWithString: "Plain text")
    public let modeSwitch = NSSwitch()
    public let statusLabel = NSTextField(labelWithString: "")
    public let progressIndicator = NSProgressIndicator()
    public let progressDetailLabel = NSTextField(labelWithString: "")
    public let statusActionButton = NSButton(title: "", target: nil, action: nil)

    public let leftPaneTitle = NSTextField(labelWithString: "Source")
    public let leftCopyButton = NSButton(title: "Copy", target: nil, action: nil)
    public let leftScrollView = NSScrollView()
    public let leftTextView = NSTextView()

    public let rightPaneTitle = NSTextField(labelWithString: "Translation")
    public let rightCopyButton = NSButton(title: "Copy", target: nil, action: nil)
    public let rightScrollView = NSScrollView()
    public let rightTextView = NSTextView()

    public let actionsStack = NSStackView()
    public private(set) var actionButtons: [String: NSButton] = [:]
    public private(set) var currentSnapshot: TkyDesktopPanelSnapshot?
    public var onEvent: ((TkyDesktopEvent) -> Void)?

    private var currentToggleId: String = "plain_mode"
    private var statusActionId: String = ""
    private var leftCopyId: String = ""
    private var rightCopyId: String = ""
    private var actionOrder: [String] = []
    private var buttonIdsByObject: [ObjectIdentifier: String] = [:]

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayout()
    }

    public required init?(coder: NSCoder) {
        return nil
    }

    private static func configureTextView(_ tv: NSTextView, in scrollView: NSScrollView) {
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = true
        tv.importsGraphics = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.allowsUndo = false
        tv.textContainerInset = NSSize(width: 8, height: 8)
        tv.autoresizingMask = [.width]
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = true

        scrollView.documentView = tv
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
    }

    private func setupLayout() {
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        subtitleLabel.font = NSFont.systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.isHidden = true

        toggleLabel.font = NSFont.systemFont(ofSize: 12)
        toggleLabel.textColor = .secondaryLabelColor
        statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        progressIndicator.style = .bar
        progressIndicator.controlSize = .small
        progressIndicator.minValue = 0.0
        progressIndicator.maxValue = 1000.0
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.isHidden = true
        progressIndicator.translatesAutoresizingMaskIntoConstraints = false

        progressDetailLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        progressDetailLabel.textColor = .secondaryLabelColor
        progressDetailLabel.lineBreakMode = .byTruncatingTail
        progressDetailLabel.isHidden = true
        progressDetailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statusActionButton.target = self
        statusActionButton.action = #selector(handleButtonAction(_:))
        statusActionButton.controlSize = .small
        statusActionButton.isHidden = true
        statusActionButton.isEnabled = false
        statusActionButton.setContentHuggingPriority(.required, for: .horizontal)
        statusActionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        modeSwitch.target = self
        modeSwitch.action = #selector(handleSwitchChanged(_:))

        leftCopyButton.target = self
        leftCopyButton.action = #selector(handleButtonAction(_:))
        rightCopyButton.target = self
        rightCopyButton.action = #selector(handleButtonAction(_:))

        Self.configureTextView(leftTextView, in: leftScrollView)
        Self.configureTextView(rightTextView, in: rightScrollView)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let headerRow = NSStackView(views: [titleLabel, headerSpacer, toggleLabel, modeSwitch])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8

        let statusInfoStack = NSStackView(views: [statusLabel, progressIndicator, progressDetailLabel])
        statusInfoStack.orientation = .vertical
        statusInfoStack.alignment = .leading
        statusInfoStack.spacing = 3
        statusInfoStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusInfoStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusRow = NSStackView(views: [statusInfoStack, statusActionButton])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.distribution = .fill
        statusRow.spacing = 10

        let leftHeaderSpacer = NSView()
        leftHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let leftHeader = NSStackView(views: [leftPaneTitle, leftHeaderSpacer, leftCopyButton])
        leftHeader.orientation = .horizontal
        leftHeader.alignment = .centerY
        leftPaneTitle.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let leftCol = NSStackView(views: [leftHeader, leftScrollView])
        leftCol.orientation = .vertical
        leftCol.alignment = .leading
        leftCol.spacing = 4

        let rightHeaderSpacer = NSView()
        rightHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let rightHeader = NSStackView(views: [rightPaneTitle, rightHeaderSpacer, rightCopyButton])
        rightHeader.orientation = .horizontal
        rightHeader.alignment = .centerY
        rightPaneTitle.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let rightCol = NSStackView(views: [rightHeader, rightScrollView])
        rightCol.orientation = .vertical
        rightCol.alignment = .leading
        rightCol.spacing = 4

        let panesRow = NSStackView(views: [leftCol, rightCol])
        panesRow.orientation = .horizontal
        panesRow.distribution = .fillEqually
        panesRow.spacing = 12

        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 8

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footerRow = NSStackView(views: [footerSpacer, actionsStack])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY

        let rootStack = NSStackView(views: [headerRow, subtitleLabel, statusRow, panesRow, footerRow])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            subtitleLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            statusRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            progressIndicator.widthAnchor.constraint(equalTo: statusInfoStack.widthAnchor),
            panesRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            panesRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            leftHeader.widthAnchor.constraint(equalTo: leftCol.widthAnchor),
            leftScrollView.widthAnchor.constraint(equalTo: leftCol.widthAnchor),
            rightHeader.widthAnchor.constraint(equalTo: rightCol.widthAnchor),
            rightScrollView.widthAnchor.constraint(equalTo: rightCol.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
        ])
    }

    public func applySnapshot(_ snapshot: TkyDesktopPanelSnapshot) {
        currentSnapshot = snapshot
        titleLabel.stringValue = snapshot.title
        subtitleLabel.stringValue = snapshot.subtitle
        subtitleLabel.isHidden = snapshot.subtitle.isEmpty
        currentToggleId = snapshot.toggleId
        toggleLabel.stringValue = snapshot.toggleLabel
        modeSwitch.state = snapshot.toggleOn ? .on : .off
        statusLabel.stringValue = snapshot.statusText
        statusLabel.textColor = snapshot.isError ? .systemRed : .secondaryLabelColor

        if let prog = snapshot.progress {
            progressIndicator.isHidden = false
            if let pm = prog.permille {
                let clamped = Double(min(1000, max(0, pm)))
                if progressIndicator.isIndeterminate {
                    progressIndicator.stopAnimation(nil)
                    progressIndicator.isIndeterminate = false
                }
                progressIndicator.doubleValue = clamped
            } else {
                if !progressIndicator.isIndeterminate {
                    progressIndicator.isIndeterminate = true
                }
                progressIndicator.startAnimation(nil)
            }
            progressDetailLabel.stringValue = prog.detail
            progressDetailLabel.isHidden = prog.detail.isEmpty
        } else {
            progressIndicator.stopAnimation(nil)
            progressIndicator.isHidden = true
            progressDetailLabel.stringValue = ""
            progressDetailLabel.isHidden = true
        }

        buttonIdsByObject.removeAll()
        if let act = snapshot.statusAction, !act.id.isEmpty {
            statusActionId = act.id
            statusActionButton.title = act.title
            statusActionButton.isEnabled = act.isEnabled
            statusActionButton.keyEquivalent = act.isPrimary ? "\r" : ""
            statusActionButton.isHidden = false
            buttonIdsByObject[ObjectIdentifier(statusActionButton)] = act.id
        } else {
            statusActionId = ""
            statusActionButton.isHidden = true
            statusActionButton.isEnabled = false
            statusActionButton.keyEquivalent = ""
        }

        leftPaneTitle.stringValue = snapshot.leftPane.title
        leftCopyButton.title = snapshot.leftPane.copyButtonTitle
        leftCopyButton.isHidden = snapshot.leftPane.copyButtonId.isEmpty
        leftCopyId = snapshot.leftPane.copyButtonId
        if !leftCopyId.isEmpty {
            buttonIdsByObject[ObjectIdentifier(leftCopyButton)] = leftCopyId
        }
        Self.applyPaneContent(snapshot.leftPane, to: leftTextView)

        rightPaneTitle.stringValue = snapshot.rightPane.title
        rightCopyButton.title = snapshot.rightPane.copyButtonTitle
        rightCopyButton.isHidden = snapshot.rightPane.copyButtonId.isEmpty
        rightCopyId = snapshot.rightPane.copyButtonId
        if !rightCopyId.isEmpty {
            buttonIdsByObject[ObjectIdentifier(rightCopyButton)] = rightCopyId
        }
        Self.applyPaneContent(snapshot.rightPane, to: rightTextView)

        let nextIds = snapshot.actions.map { $0.id }
        if nextIds == actionOrder {
            for spec in snapshot.actions {
                if let btn = actionButtons[spec.id] {
                    btn.title = spec.title
                    btn.isEnabled = spec.isEnabled
                    btn.keyEquivalent = spec.isPrimary ? "\r" : ""
                    buttonIdsByObject[ObjectIdentifier(btn)] = spec.id
                }
            }
        } else {
            for arranged in actionsStack.arrangedSubviews {
                actionsStack.removeArrangedSubview(arranged)
                arranged.removeFromSuperview()
            }
            actionButtons.removeAll()
            actionOrder = nextIds
            for spec in snapshot.actions {
                let btn = NSButton(title: spec.title, target: self, action: #selector(handleButtonAction(_:)))
                btn.isEnabled = spec.isEnabled
                btn.keyEquivalent = spec.isPrimary ? "\r" : ""
                actionsStack.addArrangedSubview(btn)
                actionButtons[spec.id] = btn
                buttonIdsByObject[ObjectIdentifier(btn)] = spec.id
            }
        }
    }

    private static func applyPaneContent(_ pane: TkyPaneSnapshot, to textView: NSTextView) {
        guard let storage = textView.textStorage else { return }
        switch pane.mode {
        case .plain:
            let attr = NSAttributedString(
                string: pane.content,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13),
                    .foregroundColor: NSColor.labelColor,
                ]
            )
            storage.setAttributedString(attr)
        case .markdown:
            storage.setAttributedString(TkyMarkdownAttributedRenderer.render(pane.content))
        }
    }

    @objc private func handleSwitchChanged(_ sender: NSSwitch) {
        onEvent?(.toggleChanged(id: currentToggleId, isOn: sender.state == .on))
    }

    @objc private func handleButtonAction(_ sender: NSButton) {
        guard let id = buttonIdsByObject[ObjectIdentifier(sender)] else { return }
        onEvent?(.buttonClicked(id: id))
    }

    public func simulateToggle(isOn: Bool) {
        modeSwitch.state = isOn ? .on : .off
        handleSwitchChanged(modeSwitch)
    }

    @discardableResult
    public func simulateButtonClick(id: String) -> Bool {
        if id == statusActionId && !statusActionId.isEmpty {
            guard statusActionButton.isEnabled && !statusActionButton.isHidden else {
                return false
            }
            onEvent?(.buttonClicked(id: id))
            return true
        }
        if id == leftCopyId && !leftCopyId.isEmpty {
            onEvent?(.buttonClicked(id: id))
            return true
        }
        if id == rightCopyId && !rightCopyId.isEmpty {
            onEvent?(.buttonClicked(id: id))
            return true
        }
        guard let btn = actionButtons[id], btn.isEnabled else {
            return false
        }
        onEvent?(.buttonClicked(id: id))
        return true
    }
}

@MainActor
public final class TkyLiveAppKitController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let activeLock = NSLock()
    nonisolated(unsafe) private static var activeController: TkyLiveAppKitController?

    public let panelView: TkyInteractivePanelView
    public let hotkeyManager: TkyHotkeyManager
    public let eventPump: TkyDesktopEventPump
    public private(set) var window: NSWindow?
    public private(set) var windowConfig: TkyDesktopWindowConfig = TkyDesktopWindowConfig()
    public private(set) var statusItem: NSStatusItem?
    public private(set) var activeTrayLeaseToken: UInt64 = 0
    public private(set) var isWindowVisible: Bool = false

    private var trayLeaseSeq: UInt64 = 1
    private var trayMenu: NSMenu?
    private var menuActionIdsByItem: [ObjectIdentifier: String] = [:]
    private var trayActionIdsByItem: [ObjectIdentifier: String] = [:]
    private var isStopping: Bool = false

    public init(useSystemCarbon: Bool = true, sink: (any TkyDesktopEventSink)? = nil) {
        self.panelView = TkyInteractivePanelView(frame: NSRect(x: 0, y: 0, width: 720, height: 440))
        self.hotkeyManager = TkyHotkeyManager(useSystemCarbon: useSystemCarbon)
        self.eventPump = TkyDesktopEventPump(sink: sink)
        super.init()
        self.panelView.onEvent = { [weak self] ev in
            self?.eventPump.enqueue(ev)
        }
        self.hotkeyManager.onHotkey = { [weak self] id, shortcut in
            self?.eventPump.enqueue(.hotkeyTriggered(id: id, shortcut: shortcut))
        }
    }

    public static func currentActive() -> TkyLiveAppKitController? {
        activeLock.lock()
        defer { activeLock.unlock() }
        return activeController
    }

    private static func setActive(_ controller: TkyLiveAppKitController?) {
        activeLock.lock()
        activeController = controller
        activeLock.unlock()
    }

    nonisolated public static func postSnapshot(_ snapshot: TkyDesktopPanelSnapshot) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                currentActive()?.panelView.applySnapshot(snapshot)
            }
        }
    }

    nonisolated public static func postSnapshotJson(_ json: String) throws {
        let snapshot = try TkyDesktopPanelSnapshot.fromJsonString(json)
        postSnapshot(snapshot)
    }

    nonisolated public static func postRevealWindow() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                currentActive()?.revealAndFocusWindow()
            }
        }
    }

    nonisolated public static func postHideWindow() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                currentActive()?.hideWindow()
            }
        }
    }

    nonisolated public static func postSetWindowTitle(_ title: String) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                currentActive()?.setWindowTitle(title)
            }
        }
    }

    nonisolated public static func postStopMainLoop() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                currentActive()?.stopMainLoop()
            }
        }
    }

    private func applyActiveSpaceBehavior(to win: NSWindow, enabled: Bool) {
        if enabled {
            // Full assignment guarantees no AppKit NSInvalidArgumentException from
            // combining .canJoinAllSpaces with .moveToActiveSpace and clears any
            // leftover .fullScreenPrimary / .fullScreenNone flags.
            win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        } else {
            win.collectionBehavior = []
        }
    }

    private func activateApplication() {
        // On macOS 14+, cooperative NSApp.activate() can be ignored when triggered
        // from a global hotkey while another app owns foreground focus or another
        // Space is active. Use NSApp.activate(ignoringOtherApps: true) so
        // hotkey-driven reveals reliably foreground the panel across apps/Spaces
        // with zero Swift 5/6 deprecation warnings.
        NSApp?.activate(ignoringOtherApps: true)
    }

    public func configureWindow(_ config: TkyDesktopWindowConfig) {
        self.windowConfig = config
        if let existing = window, (existing is NSPanel) != config.moveToActiveSpace {
            existing.delegate = nil
            existing.orderOut(nil)
            existing.contentView = nil
            window = nil
            isWindowVisible = false
        }
        let win: NSWindow
        if let existing = window {
            win = existing
        } else if config.moveToActiveSpace {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: max(1, config.width), height: max(1, config.height)),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            panel.hidesOnDeactivate = false
            panel.isFloatingPanel = false
            panel.becomesKeyOnlyIfNeeded = false
            win = panel
        } else {
            win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: max(1, config.width), height: max(1, config.height)),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
        }
        win.title = config.title
        win.minSize = NSSize(width: max(0, config.minWidth), height: max(0, config.minHeight))
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.contentView = panelView
        applyActiveSpaceBehavior(to: win, enabled: config.moveToActiveSpace)
        if let bounds = config.bounds {
            win.setFrame(NSRect(x: bounds.x, y: bounds.y, width: max(1, bounds.width), height: max(1, bounds.height)), display: false)
        } else {
            win.center()
        }
        window = win
    }

    public func setWindowBounds(_ bounds: TkyWindowBounds) {
        window?.setFrame(
            NSRect(x: bounds.x, y: bounds.y, width: max(1, bounds.width), height: max(1, bounds.height)),
            display: isWindowVisible
        )
    }

    public func setWindowTitle(_ title: String) {
        window?.title = title
    }

    public func revealAndFocusWindow() {
        guard let win = window else { return }
        if windowConfig.moveToActiveSpace {
            applyActiveSpaceBehavior(to: win, enabled: true)
            if !win.isOnActiveSpace {
                // Detach from any previous Space before activating or ordering front so
                // macOS never jumps back to an older Space when re-invoked on another Space.
                win.orderOut(nil)
            }
        }
        if win.isMiniaturized {
            win.deminiaturize(nil)
        }
        activateApplication()
        win.makeKeyAndOrderFront(nil)
        isWindowVisible = true
        eventPump.enqueue(.windowFocused)
    }

    public func hideWindow() {
        window?.orderOut(nil)
        isWindowVisible = false
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if windowConfig.hideOnClose {
            sender.orderOut(nil)
            isWindowVisible = false
            eventPump.enqueue(.windowClosed)
            return false
        }
        isWindowVisible = false
        eventPump.enqueue(.windowClosed)
        return true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        eventPump.enqueue(.appWillTerminate)
        hotkeyManager.unregisterAll()
    }

    public func installAppMenu(appName: String, items: [TkyMenuItemSpec]? = nil) {
        let specs = items ?? TkyMenuItemSpec.defaults(appName: appName)
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: appName)
        menuActionIdsByItem.removeAll()
        for spec in specs {
            if spec.isSeparator {
                appMenu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(
                title: spec.title,
                action: #selector(handleAppMenuItem(_:)),
                keyEquivalent: spec.keyEquivalent
            )
            item.keyEquivalentModifierMask = spec.nsModifierMask
            item.target = self
            appMenu.addItem(item)
            menuActionIdsByItem[ObjectIdentifier(item)] = spec.id
        }
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        NSApp?.mainMenu = mainMenu
    }

    @objc private func handleAppMenuItem(_ sender: NSMenuItem) {
        guard let id = menuActionIdsByItem[ObjectIdentifier(sender)] else { return }
        eventPump.enqueue(.menuAction(id: id))
    }

    @discardableResult
    public func installTray(_ config: TkyStatusTrayConfig) -> UInt64 {
        if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
        trayLeaseSeq &+= 1
        if trayLeaseSeq == 0 { trayLeaseSeq = 1 }
        let lease = trayLeaseSeq
        activeTrayLeaseToken = lease

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            var loadedImage: NSImage? = nil
            if let path = config.iconPath,
               let resolvedPath = TkyStatusTrayConfig.resolveTrayIconPath(path) {
                loadedImage = NSImage(contentsOfFile: resolvedPath)
            }
            if loadedImage == nil, let symbol = config.symbolName, !symbol.isEmpty {
                loadedImage = NSImage(systemSymbolName: symbol, accessibilityDescription: config.tooltip)
            }
            if let img = loadedImage {
                img.isTemplate = config.isTemplate
                button.image = img
            } else {
                button.title = config.title
            }
            button.toolTip = config.tooltip
            button.target = self
            button.action = #selector(handleTrayClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        trayActionIdsByItem.removeAll()
        if config.menuItems.isEmpty {
            trayMenu = nil
        } else {
            let menu = NSMenu()
            for spec in config.menuItems {
                if spec.isSeparator {
                    menu.addItem(.separator())
                    continue
                }
                let mItem = NSMenuItem(
                    title: spec.title,
                    action: #selector(handleTrayMenuItem(_:)),
                    keyEquivalent: spec.keyEquivalent
                )
                mItem.keyEquivalentModifierMask = spec.nsModifierMask
                mItem.target = self
                menu.addItem(mItem)
                trayActionIdsByItem[ObjectIdentifier(mItem)] = spec.id
            }
            trayMenu = menu
        }
        statusItem = item
        return lease
    }

    @discardableResult
    public func removeTray(leaseToken: UInt64) -> Bool {
        guard activeTrayLeaseToken != 0, leaseToken == activeTrayLeaseToken else {
            return false
        }
        if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
        trayMenu = nil
        trayActionIdsByItem.removeAll()
        activeTrayLeaseToken = 0
        return true
    }

    @objc private func handleTrayClick(_ sender: NSStatusBarButton) {
        let isRightClick = NSApp?.currentEvent?.type == .rightMouseUp
        if isRightClick, let menu = trayMenu, let item = statusItem {
            item.menu = menu
            sender.performClick(nil)
            item.menu = nil
        } else {
            eventPump.enqueue(.trayClicked)
        }
    }

    @objc private func handleTrayMenuItem(_ sender: NSMenuItem) {
        guard let id = trayActionIdsByItem[ObjectIdentifier(sender)] else { return }
        eventPump.enqueue(.menuAction(id: id))
    }

    public func registerHotkey(id: String, shortcut: String) throws -> UInt64 {
        return try hotkeyManager.register(id: id, shortcut: shortcut)
    }

    @discardableResult
    public func unregisterHotkey(leaseToken: UInt64) -> Bool {
        return hotkeyManager.unregister(leaseToken: leaseToken)
    }

    public func stopMainLoop() {
        guard !isStopping else { return }
        isStopping = true
        NSApp?.stop(nil)
        if let ev = NSEvent.otherEvent(
            with: .applicationDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 0,
            data1: 0,
            data2: 0
        ) {
            NSApp?.postEvent(ev, atStart: true)
        }
    }

    public func teardown() {
        hotkeyManager.unregisterAll()
        if activeTrayLeaseToken != 0 {
            _ = removeTray(leaseToken: activeTrayLeaseToken)
        }
        panelView.onEvent = nil
        window?.delegate = nil
        window?.orderOut(nil)
        window = nil
        isWindowVisible = false
        eventPump.stopAndDrain()
        if Self.currentActive() === self {
            Self.setActive(nil)
        }
    }

    nonisolated public static func runAppKitMainLoop(
        config: TkyDesktopAppConfig,
        useSystemCarbon: Bool = true,
        sink: (any TkyDesktopEventSink)? = nil,
        onReady: (@MainActor @Sendable (TkyLiveAppKitController) -> Void)? = nil
    ) throws {
        try tkyRunOnMainThread {
            let controller = TkyLiveAppKitController(useSystemCarbon: useSystemCarbon, sink: sink)
            controller.runPreparedMainLoopOnMainThread(config: config, sink: sink, onReady: onReady)
        }
    }

    private func runPreparedMainLoopOnMainThread(
        config: TkyDesktopAppConfig,
        sink: (any TkyDesktopEventSink)?,
        onReady: (@MainActor @Sendable (TkyLiveAppKitController) -> Void)?
    ) {
        let app = NSApplication.shared
        app.setActivationPolicy(config.activationPolicy.nsPolicy)
        isStopping = false
        eventPump.setSink(sink)
        configureWindow(config.window)
        installAppMenu(appName: config.appName)
        app.delegate = self
        Self.setActive(self)

        let bg = config.backgroundLaunch || CommandLine.arguments.contains("--background")
        if !bg && config.window.defaultVisible {
            revealAndFocusWindow()
        } else {
            hideWindow()
        }
        onReady?(self)
        app.run()
        teardown()
    }

    public func runMainLoop(
        config: TkyDesktopAppConfig,
        sink: (any TkyDesktopEventSink)? = nil,
        onReady: (@MainActor @Sendable (TkyLiveAppKitController) -> Void)? = nil
    ) throws {
        let controller = self
        try tkyRunOnMainThread {
            controller.runPreparedMainLoopOnMainThread(config: config, sink: sink, onReady: onReady)
        }
    }
}
