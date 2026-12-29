import AppKit
import CoreGraphics
import CoreText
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
