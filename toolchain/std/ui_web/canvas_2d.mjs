// Pure browser CanvasRenderingContext2D & SVG namespace DOM bridge (@ui_web).
// Zero Rust/Skia/Wasm bloat: replays TCNV v1 binary display lists directly onto
// standard browser <canvas> 2D contexts and creates SVG nodes via createElementNS.

export const SVG_NS = "http://www.w3.org/2000/svg";

const TCNV_MAGIC = [0x54, 0x43, 0x4e, 0x56]; // "TCNV"
const TCNV_VERSION = 1;
const MAX_OPS = 1_000_000;
const MAX_STOPS = 256;
const MAX_DASH = 256;
const MAX_STR_BYTES = 1_048_576;

const FILL_RULES = ["nonzero", "evenodd"];
const LINE_CAPS = ["butt", "round", "square"];
const LINE_JOINS = ["miter", "round", "bevel"];
const TEXT_ALIGNS = ["left", "center", "right"];
const TEXT_BASELINES = ["alphabetic", "top", "middle", "bottom"];

const HTML_TAGS = new Map([
  ["box", "div"],
  ["stack", "div"],
  ["row", "div"],
  ["column", "div"],
  ["grid", "div"],
  ["scroll-view", "div"],
  ["scroll_view", "div"],
  ["virtual-list", "div"],
  ["virtual_list", "div"],
  ["popover", "div"],
  ["tabs", "div"],
  ["text", "span"],
  ["text-input", "input"],
  ["text_input", "input"],
  ["checkbox", "input"],
  ["switch", "input"],
  ["modal", "dialog"],
  ["image", "img"],
]);

const SAFE_HTML_TAGS = new Set([
  "div", "span", "button", "input", "select", "dialog", "menu", "img", "canvas",
  "section", "article", "aside", "main", "nav", "header", "footer",
  "h1", "h2", "h3", "h4", "h5", "h6",
  "p", "a", "ul", "ol", "li", "label", "option", "textarea",
  "table", "thead", "tbody", "tr", "th", "td",
  "strong", "em", "pre", "code", "form",
]);

const SAFE_SVG_TAGS = new Set([
  "svg", "text", "path", "circle", "ellipse", "rect", "line", "polyline",
  "polygon", "g", "defs", "linearGradient", "radialGradient", "stop",
  "tspan", "clipPath", "use",
]);

const URL_BEARING_ATTRS = new Set([
  "href", "src", "action", "formaction", "srcset", "data",
  "poster", "cite", "background", "ping", "xlink:href",
]);

function hasCtrlByte(s) {
  for (let i = 0; i < s.length; i += 1) {
    const code = s.charCodeAt(i);
    if (code < 32 || code === 127) return true;
  }
  return false;
}

function compactLowerStr(s) {
  let out = "";
  for (let i = 0; i < s.length; i += 1) {
    const code = s.charCodeAt(i);
    if (code <= 32 || code === 127) continue;
    out += s[i].toLowerCase();
  }
  return out;
}

function isSafeRelSegByte(code) {
  return (
    (code >= 48 && code <= 57) ||
    (code >= 65 && code <= 90) ||
    (code >= 97 && code <= 122) ||
    code === 45 ||
    code === 95 ||
    code === 46 ||
    code === 126 ||
    code === 37 ||
    code >= 128
  );
}

function isSafeBareRelativeUrl(s) {
  if (!s || hasCtrlByte(s) || s.includes("\\")) return false;
  let stop = s.length;
  for (let i = 0; i < s.length; i += 1) {
    const code = s.charCodeAt(i);
    if (code === 47 || code === 63 || code === 35) {
      stop = i;
      break;
    }
  }
  if (stop === 0) return s.charCodeAt(0) === 63;
  for (let i = 0; i < stop; i += 1) {
    if (!isSafeRelSegByte(s.charCodeAt(i))) return false;
  }
  return true;
}

function isSafeHtmlUrlValue(raw, allowMailto) {
  if (typeof raw !== "string") return false;
  const trimmed = raw.trim();
  if (!trimmed || hasCtrlByte(trimmed)) return false;
  if (trimmed.startsWith("//") || trimmed.startsWith("\\\\") || trimmed.startsWith("/\\") || trimmed.startsWith("\\/")) {
    return false;
  }
  const compact = compactLowerStr(trimmed);
  if (
    compact.startsWith("javascript:") ||
    compact.startsWith("vbscript:") ||
    compact.startsWith("data:") ||
    compact.startsWith("file:") ||
    compact.startsWith("blob:")
  ) {
    return false;
  }
  if (compact.startsWith("http://") || compact.startsWith("https://")) return true;
  if (allowMailto && compact.startsWith("mailto:")) return true;
  if (allowMailto && trimmed.startsWith("#")) return true;
  if (
    trimmed.startsWith("/") &&
    !trimmed.startsWith("//") &&
    !trimmed.startsWith("/\\") &&
    !compact.startsWith("//") &&
    !compact.startsWith("/\\")
  ) {
    return true;
  }
  if (trimmed.startsWith("./") || trimmed.startsWith("../")) {
    return !trimmed.includes("\\");
  }
  return isSafeBareRelativeUrl(trimmed) && isSafeBareRelativeUrl(compact);
}

function hasDangerousSvgToken(compact) {
  return (
    compact.includes("javascript:") ||
    compact.includes("vbscript:") ||
    compact.includes("data:") ||
    compact.includes("expression(") ||
    compact.includes("@import")
  );
}

function isSafeLocalSvgRef(raw) {
  return /^#[A-Za-z_][A-Za-z0-9_.:-]*$/.test(raw);
}

function isSafeDomAttrName(name) {
  if (typeof name !== "string" || !/^[A-Za-z][A-Za-z0-9_-]*$/.test(name)) return false;
  const lower = name.toLowerCase();
  if (lower.startsWith("on") || lower === "style" || lower === "srcdoc") return false;
  return true;
}

function isSafeDomAttrValue(el, name, val) {
  if (typeof val !== "string") return false;
  const lower = name.toLowerCase();
  const isSvg = el?.namespaceURI === SVG_NS;
  if (isSvg) {
    if (hasCtrlByte(val)) return false;
    if (lower !== "aria-label" && val.includes("\\")) return false;
    const compact = compactLowerStr(val);
    if (hasDangerousSvgToken(compact)) return false;
    if (lower === "href" || lower === "xlink:href") return isSafeLocalSvgRef(val.trim());
    if (lower === "xmlns") return val === SVG_NS;
    if (compact.includes("url(")) {
      const re = /url\(([^)]*)\)/gi;
      let match;
      let found = false;
      while ((match = re.exec(val)) !== null) {
        found = true;
        const inner = match[1].trim().replace(/^(['"])(.*)\1$/, "$2").trim();
        if (hasDangerousSvgToken(compactLowerStr(inner)) || !isSafeLocalSvgRef(inner)) return false;
      }
      if (!found) return false;
    }
    return true;
  }
  if (!URL_BEARING_ATTRS.has(lower)) return true;
  if (lower === "href") return isSafeHtmlUrlValue(val, true);
  if (lower === "srcset") {
    const parts = val.split(",").map((p) => p.trim()).filter(Boolean);
    return parts.length > 0 && parts.every((p) => isSafeHtmlUrlValue(p.split(/\s+/)[0] ?? "", false));
  }
  if (lower === "ping") {
    const parts = val.split(/\s+/).filter(Boolean);
    return parts.length > 0 && parts.every((p) => isSafeHtmlUrlValue(p, false));
  }
  return isSafeHtmlUrlValue(val, false);
}

const textDecoder = new TextDecoder("utf-8", { fatal: true });

export function hexToBytes(hex) {
  if (typeof hex !== "string" || hex.length % 2 !== 0) {
    throw new RangeError("TCNV hex payload must be an even-length string");
  }
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i += 1) {
    const hi = parseHexNibble(hex.charCodeAt(i * 2));
    const lo = parseHexNibble(hex.charCodeAt(i * 2 + 1));
    if (hi < 0 || lo < 0) {
      throw new RangeError(`Invalid hex digit at offset ${i * 2}`);
    }
    out[i] = (hi << 4) | lo;
  }
  return out;
}

function parseHexNibble(code) {
  if (code >= 48 && code <= 57) return code - 48;
  if (code >= 65 && code <= 70) return code - 55;
  if (code >= 97 && code <= 102) return code - 87;
  return -1;
}

function rgbaToCss(r, g, b, a) {
  if (a >= 255) return `rgb(${r}, ${g}, ${b})`;
  return `rgba(${r}, ${g}, ${b}, ${a / 255})`;
}

function fontCss(family, size, weight) {
  const safeFamily = family.replaceAll('"', '\\"');
  return `${weight} ${size}px "${safeFamily}"`;
}

class WireReader {
  constructor(bytes, slots) {
    if (bytes instanceof Uint8Array) {
      this.bytes = bytes;
    } else if (ArrayBuffer.isView(bytes)) {
      this.bytes = new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    } else if (bytes instanceof ArrayBuffer) {
      this.bytes = new Uint8Array(bytes);
    } else {
      throw new TypeError("TCNV payload must be Uint8Array, ArrayBufferView, or ArrayBuffer");
    }
    this.view = new DataView(this.bytes.buffer, this.bytes.byteOffset, this.bytes.byteLength);
    this.pos = 0;
    this.slots = slots ?? [];
  }

  ensure(n) {
    if (this.pos + n > this.bytes.length) {
      throw new RangeError(`TCNV truncated at offset ${this.pos} (need ${n} bytes)`);
    }
  }

  u8() {
    this.ensure(1);
    const v = this.bytes[this.pos];
    this.pos += 1;
    return v;
  }

  u16() {
    this.ensure(2);
    const v = this.view.getUint16(this.pos, true);
    this.pos += 2;
    return v;
  }

  u32() {
    this.ensure(4);
    const v = this.view.getUint32(this.pos, true);
    this.pos += 4;
    return v;
  }

  f64() {
    this.ensure(8);
    const v = this.view.getFloat64(this.pos, true);
    this.pos += 8;
    return v;
  }

  rgba() {
    this.ensure(4);
    const r = this.bytes[this.pos];
    const g = this.bytes[this.pos + 1];
    const b = this.bytes[this.pos + 2];
    const a = this.bytes[this.pos + 3];
    this.pos += 4;
    return [r, g, b, a];
  }

  num() {
    const tag = this.u8();
    if (tag === 0) return this.f64();
    if (tag === 1) {
      const idx = this.u32();
      return idx < this.slots.length ? Number(this.slots[idx]) : 0;
    }
    throw new RangeError(`Invalid TCNV CanvasNum tag ${tag} at offset ${this.pos - 1}`);
  }

  str() {
    const len = this.u32();
    if (len > MAX_STR_BYTES) {
      throw new RangeError(`TCNV string length ${len} exceeds limit`);
    }
    this.ensure(len);
    const slice = this.bytes.subarray(this.pos, this.pos + len);
    this.pos += len;
    return textDecoder.decode(slice);
  }

  paint(ctx) {
    const tag = this.u8();
    if (tag === 0) {
      const [r, g, b, a] = this.rgba();
      return rgbaToCss(r, g, b, a);
    }
    if (tag === 1) {
      const x0 = this.num();
      const y0 = this.num();
      const x1 = this.num();
      const y1 = this.num();
      const count = this.u16();
      if (count > MAX_STOPS) throw new RangeError(`TCNV gradient stop count ${count} > ${MAX_STOPS}`);
      const grad = ctx.createLinearGradient(x0, y0, x1, y1);
      for (let i = 0; i < count; i += 1) {
        const off = Math.min(1, Math.max(0, this.num()));
        const [r, g, b, a] = this.rgba();
        grad.addColorStop(off, rgbaToCss(r, g, b, a));
      }
      return grad;
    }
    if (tag === 2) {
      const x0 = this.num();
      const y0 = this.num();
      const r0 = this.num();
      const x1 = this.num();
      const y1 = this.num();
      const r1 = this.num();
      const count = this.u16();
      if (count > MAX_STOPS) throw new RangeError(`TCNV gradient stop count ${count} > ${MAX_STOPS}`);
      const grad = ctx.createRadialGradient(x0, y0, r0, x1, y1, r1);
      for (let i = 0; i < count; i += 1) {
        const off = Math.min(1, Math.max(0, this.num()));
        const [r, g, b, a] = this.rgba();
        grad.addColorStop(off, rgbaToCss(r, g, b, a));
      }
      return grad;
    }
    throw new RangeError(`Invalid TCNV PaintStyle tag ${tag} at offset ${this.pos - 1}`);
  }
}

function drawRoundRectFallback(ctx, x, y, w, h, r) {
  const clamped = Math.max(0, Math.min(r, Math.abs(w) / 2, Math.abs(h) / 2));
  ctx.moveTo(x + clamped, y);
  ctx.arcTo(x + w, y, x + w, y + h, clamped);
  ctx.arcTo(x + w, y + h, x, y + h, clamped);
  ctx.arcTo(x, y + h, x, y, clamped);
  ctx.arcTo(x, y, x + w, y, clamped);
  ctx.closePath();
}

export function replayCanvasOps(ctx, opsBytes, slots = []) {
  const r = new WireReader(opsBytes, slots);
  r.ensure(12);
  for (let i = 0; i < 4; i += 1) {
    if (r.bytes[i] !== TCNV_MAGIC[i]) {
      throw new RangeError("Invalid TCNV magic header");
    }
  }
  r.pos = 4;
  const version = r.u16();
  if (version !== TCNV_VERSION) {
    throw new RangeError(`Unsupported TCNV version ${version}`);
  }
  const flags = r.u16();
  if (flags !== 0) {
    throw new RangeError(`Non-zero TCNV flags ${flags}`);
  }
  const opCount = r.u32();
  if (opCount > MAX_OPS) {
    throw new RangeError(`TCNV op_count ${opCount} exceeds limit`);
  }

  for (let i = 0; i < opCount; i += 1) {
    const op = r.u8();
    switch (op) {
      case 0x01: ctx.save(); break;
      case 0x02: ctx.restore(); break;
      case 0x03: ctx.transform(r.num(), r.num(), r.num(), r.num(), r.num(), r.num()); break;
      case 0x04: ctx.setTransform(r.num(), r.num(), r.num(), r.num(), r.num(), r.num()); break;
      case 0x05: ctx.setTransform(1, 0, 0, 1, 0, 0); break;
      case 0x06: ctx.globalAlpha = Math.min(1, Math.max(0, r.num())); break;
      case 0x07: {
        const [cr, cg, cb, ca] = r.rgba();
        ctx.shadowColor = rgbaToCss(cr, cg, cb, ca);
        ctx.shadowBlur = Math.max(0, r.num());
        ctx.shadowOffsetX = r.num();
        ctx.shadowOffsetY = r.num();
        break;
      }
      case 0x08:
        ctx.shadowColor = "rgba(0, 0, 0, 0)";
        ctx.shadowBlur = 0;
        ctx.shadowOffsetX = 0;
        ctx.shadowOffsetY = 0;
        break;
      case 0x09: ctx.fillStyle = r.paint(ctx); break;
      case 0x0a: ctx.strokeStyle = r.paint(ctx); break;
      case 0x0b: ctx.lineWidth = r.num(); break;
      case 0x0c: {
        const cap = r.u8();
        if (cap > 2) throw new RangeError(`Invalid LineCap ${cap}`);
        ctx.lineCap = LINE_CAPS[cap];
        break;
      }
      case 0x0d: {
        const join = r.u8();
        if (join > 2) throw new RangeError(`Invalid LineJoin ${join}`);
        ctx.lineJoin = LINE_JOINS[join];
        break;
      }
      case 0x0e: ctx.miterLimit = r.num(); break;
      case 0x0f: {
        const count = r.u16();
        if (count > MAX_DASH) throw new RangeError(`TCNV dash count ${count} > ${MAX_DASH}`);
        const segs = [];
        for (let d = 0; d < count; d += 1) segs.push(r.num());
        ctx.setLineDash(segs);
        ctx.lineDashOffset = r.num();
        break;
      }
      case 0x10: ctx.beginPath(); break;
      case 0x11: ctx.moveTo(r.num(), r.num()); break;
      case 0x12: ctx.lineTo(r.num(), r.num()); break;
      case 0x13: ctx.quadraticCurveTo(r.num(), r.num(), r.num(), r.num()); break;
      case 0x14: ctx.bezierCurveTo(r.num(), r.num(), r.num(), r.num(), r.num(), r.num()); break;
      case 0x15: {
        const x = r.num();
        const y = r.num();
        const rad = r.num();
        const sa = r.num();
        const ea = r.num();
        const ccw = r.u8();
        if (ccw !== 0 && ccw !== 1) throw new RangeError(`Invalid arc ccw flag ${ccw}`);
        ctx.arc(x, y, rad, sa, ea, ccw === 1);
        break;
      }
      case 0x16: ctx.rect(r.num(), r.num(), r.num(), r.num()); break;
      case 0x17: {
        const x = r.num();
        const y = r.num();
        const w = r.num();
        const h = r.num();
        const rad = r.num();
        if (typeof ctx.roundRect === "function") ctx.roundRect(x, y, w, h, rad);
        else drawRoundRectFallback(ctx, x, y, w, h, rad);
        break;
      }
      case 0x18: ctx.closePath(); break;
      case 0x19: {
        const rule = r.u8();
        if (rule > 1) throw new RangeError(`Invalid FillRule ${rule}`);
        ctx.fill(FILL_RULES[rule]);
        break;
      }
      case 0x1a: ctx.stroke(); break;
      case 0x1b: {
        const rule = r.u8();
        if (rule > 1) throw new RangeError(`Invalid FillRule ${rule}`);
        ctx.clip(FILL_RULES[rule]);
        break;
      }
      case 0x1c: ctx.fillRect(r.num(), r.num(), r.num(), r.num()); break;
      case 0x1d: ctx.strokeRect(r.num(), r.num(), r.num(), r.num()); break;
      case 0x1e: ctx.clearRect(r.num(), r.num(), r.num(), r.num()); break;
      case 0x1f: {
        const family = r.str();
        const size = r.num();
        const weight = r.u16();
        ctx.font = fontCss(family, size, weight);
        break;
      }
      case 0x20: {
        const align = r.u8();
        if (align > 2) throw new RangeError(`Invalid TextAlign ${align}`);
        ctx.textAlign = TEXT_ALIGNS[align];
        break;
      }
      case 0x21: {
        const bl = r.u8();
        if (bl > 3) throw new RangeError(`Invalid TextBaseline ${bl}`);
        ctx.textBaseline = TEXT_BASELINES[bl];
        break;
      }
      case 0x22: ctx.fillText(r.str(), r.num(), r.num()); break;
      case 0x23: ctx.strokeText(r.str(), r.num(), r.num()); break;
      default:
        throw new RangeError(`Unknown TCNV opcode 0x${op.toString(16)} at offset ${r.pos - 1}`);
    }
  }

  if (r.pos !== r.bytes.length) {
    throw new RangeError(`Trailing bytes in TCNV stream: cursor=${r.pos} length=${r.bytes.length}`);
  }
}

export function applyDomOpBatch(doc, root, nodes, ops, strings, options = {}) {
  if (ops.length % 5 !== 0) {
    throw new RangeError(`Invalid DomOpBatch length ${ops.length}`);
  }
  const slots = options.slots ?? [];
  const getNode = (id) => {
    if (!nodes.has(id)) throw new RangeError(`Unknown DOM handle ${id}`);
    return nodes.get(id);
  };
  let focusId;
  for (let i = 0; i < ops.length; i += 5) {
    const op = Number(ops[i]);
    const id = Number(ops[i + 1]);
    const a = Number(ops[i + 2]);
    const b = Number(ops[i + 3]);
    const strIdx = Number(ops[i + 4]);
    const text = strIdx >= 0 ? strings[strIdx] : "";

    if (op === 10) continue; // OpBatchCommit
    if (op === 0) {
      // arg1 === 1 signals SVG namespace (createElementNS).
      const el =
        a === 1
          ? doc.createElementNS(SVG_NS, SAFE_SVG_TAGS.has(text) ? text : "g")
          : doc.createElement(HTML_TAGS.get(text) ?? (SAFE_HTML_TAGS.has(text) ? text : "div"));
      if (a !== 1 && (text === "checkbox" || text === "switch")) el.type = "checkbox";
      nodes.set(id, el);
      continue;
    }

    const el = getNode(id);
    switch (op) {
      case 1: el.appendChild(getNode(a)); break;
      case 2: el.insertBefore(getNode(a), getNode(b)); break;
      case 3:
        for (const [k, child] of nodes) {
          if (el === child || (el.contains && el.contains(child))) nodes.delete(k);
        }
        if (el.remove) el.remove();
        break;
      case 4: el.textContent = text; break;
      case 5: {
        const val = strings[a] ?? "";
        if (!isSafeDomAttrName(text) || !isSafeDomAttrValue(el, text, val)) break;
        if (text === "value" && "value" in el) {
          if (el.value !== val) el.value = val;
        } else {
          el.setAttribute(text, val);
        }
        break;
      }
      case 6:
        if (el.style) el.style.cssText = text;
        break;
      case 7:
        ["disabled", "selected", "checked", "expanded"].forEach((flag, bit) =>
          el.setAttribute("aria-" + flag, String(Boolean(a & (1 << bit))))
        );
        el.tabIndex = b;
        if (text) el.setAttribute("data-testid", text);
        else if (el.removeAttribute) el.removeAttribute("data-testid");
        break;
      case 8: {
        const [x, y] = text.split(",");
        if (el.style) {
          Object.assign(el.style, {
            position: "absolute",
            left: `${x}px`,
            top: `${y}px`,
            width: `${a}px`,
            height: `${b}px`,
          });
        }
        break;
      }
      case 9: focusId = id; break;
      case 11: {
        // OpSetSvgMarkup: text is already sanitized by std/ui sanitizeSvg before reaching the bridge.
        if (options.onSvgMarkup) {
          options.onSvgMarkup(el, text);
        } else if ("innerHTML" in el) {
          el.innerHTML = text;
        }
        break;
      }
      case 12: {
        // OpDrawCanvasOps: text is lowercase hex-encoded TCNV v1 bytes.
        const bytes = hexToBytes(text);
        if (el.getContext) {
          const ctx = el.getContext("2d");
          if (ctx) replayCanvasOps(ctx, bytes, slots);
        }
        break;
      }
      default:
        throw new RangeError(`Unknown DomOpCode ${op}`);
    }
  }
  if (focusId !== undefined) {
    const target = getNode(focusId);
    if (target.focus) target.focus();
  }
  if (root && options.appendRoots) {
    for (const rootEl of options.appendRoots) root.appendChild(rootEl);
  }
}
