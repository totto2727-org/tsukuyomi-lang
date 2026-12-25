// Pure browser island lifecycle, HTML/SVG createElementNS DOM patcher, and TCNV v1 Canvas2D
// replay wrapper extension for std/ui_web (0 bytes offscreen rasterizer / Wasm submodule).

let __tkyRt = null;

export function __tkyBindWrapperRuntime(rt) {
  __tkyRt = rt;
}

const SVG_NS = "http://www.w3.org/2000/svg";
const TCNV_MAGIC = [0x54, 0x43, 0x4e, 0x56];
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

const pages = new WeakMap();
const mounted = new WeakMap();
const textDecoder = new TextDecoder("utf-8", { fatal: true });

const tags = new Map(Object.entries({
  box: "div",
  stack: "div",
  row: "div",
  column: "div",
  grid: "div",
  popover: "div",
  tabs: "div",
  "scroll-view": "div",
  scroll_view: "div",
  "virtual-list": "div",
  virtual_list: "div",
  text: "span",
  "text-input": "input",
  text_input: "input",
  checkbox: "input",
  switch: "input",
  modal: "dialog",
  image: "img",
}));

function parseHexNibble(code) {
  if (code >= 48 && code <= 57) return code - 48;
  if (code >= 65 && code <= 70) return code - 55;
  if (code >= 97 && code <= 102) return code - 87;
  return -1;
}

function hexToBytes(hex) {
  if (typeof hex !== "string" || hex.length % 2 !== 0) {
    throw new RangeError("TCNV hex payload must be an even-length string");
  }
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i += 1) {
    const hi = parseHexNibble(hex.charCodeAt(i * 2));
    const lo = parseHexNibble(hex.charCodeAt(i * 2 + 1));
    if (hi < 0 || lo < 0) throw new RangeError("Invalid hex digit at offset " + i * 2);
    out[i] = (hi << 4) | lo;
  }
  return out;
}

function rgbaToCss(r, g, b, a) {
  if (a >= 255) return `rgb(${r}, ${g}, ${b})`;
  return `rgba(${r}, ${g}, ${b}, ${a / 255})`;
}

class WireReader {
  constructor(bytes, slots) {
    this.bytes = bytes;
    this.view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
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
    const out = [this.bytes[this.pos], this.bytes[this.pos + 1], this.bytes[this.pos + 2], this.bytes[this.pos + 3]];
    this.pos += 4;
    return out;
  }

  num() {
    const tag = this.u8();
    if (tag === 0) return this.f64();
    if (tag === 1) {
      const idx = this.u32();
      return idx < this.slots.length ? Number(this.slots[idx]) : 0;
    }
    throw new RangeError(`Invalid TCNV CanvasNum tag ${tag}`);
  }

  str() {
    const len = this.u32();
    if (len > MAX_STR_BYTES) throw new RangeError(`TCNV string length ${len} exceeds limit`);
    this.ensure(len);
    const out = textDecoder.decode(this.bytes.subarray(this.pos, this.pos + len));
    this.pos += len;
    return out;
  }

  paint(ctx) {
    const tag = this.u8();
    if (tag === 0) {
      const [r, g, b, a] = this.rgba();
      return rgbaToCss(r, g, b, a);
    }
    if (tag === 1) {
      const grad = ctx.createLinearGradient(this.num(), this.num(), this.num(), this.num());
      const count = this.u16();
      if (count > MAX_STOPS) throw new RangeError(`TCNV gradient stop count ${count} > ${MAX_STOPS}`);
      for (let i = 0; i < count; i += 1) {
        const off = Math.min(1, Math.max(0, this.num()));
        const [r, g, b, a] = this.rgba();
        grad.addColorStop(off, rgbaToCss(r, g, b, a));
      }
      return grad;
    }
    if (tag === 2) {
      const grad = ctx.createRadialGradient(this.num(), this.num(), this.num(), this.num(), this.num(), this.num());
      const count = this.u16();
      if (count > MAX_STOPS) throw new RangeError(`TCNV gradient stop count ${count} > ${MAX_STOPS}`);
      for (let i = 0; i < count; i += 1) {
        const off = Math.min(1, Math.max(0, this.num()));
        const [r, g, b, a] = this.rgba();
        grad.addColorStop(off, rgbaToCss(r, g, b, a));
      }
      return grad;
    }
    throw new RangeError(`Invalid TCNV PaintStyle tag ${tag}`);
  }
}

function drawRoundRectFallback(ctx, x, y, w, h, r) {
  const c = Math.max(0, Math.min(r, Math.abs(w) / 2, Math.abs(h) / 2));
  ctx.moveTo(x + c, y);
  ctx.arcTo(x + w, y, x + w, y + h, c);
  ctx.arcTo(x + w, y + h, x, y + h, c);
  ctx.arcTo(x, y + h, x, y, c);
  ctx.arcTo(x, y, x + w, y, c);
  ctx.closePath();
}

function replayCanvasOps(ctx, opsBytes, slots = []) {
  const r = new WireReader(opsBytes, slots);
  r.ensure(12);
  for (let i = 0; i < 4; i += 1) {
    if (r.bytes[i] !== TCNV_MAGIC[i]) throw new RangeError("Invalid TCNV magic header");
  }
  r.pos = 4;
  if (r.u16() !== TCNV_VERSION) throw new RangeError("Unsupported TCNV version");
  if (r.u16() !== 0) throw new RangeError("Non-zero TCNV flags");
  const opCount = r.u32();
  if (opCount > MAX_OPS) throw new RangeError("TCNV op_count exceeds limit");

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
      case 0x0c: ctx.lineCap = LINE_CAPS[r.u8()]; break;
      case 0x0d: ctx.lineJoin = LINE_JOINS[r.u8()]; break;
      case 0x0e: ctx.miterLimit = r.num(); break;
      case 0x0f: {
        const count = r.u16();
        if (count > MAX_DASH) throw new RangeError("TCNV dash count exceeds limit");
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
      case 0x15: ctx.arc(r.num(), r.num(), r.num(), r.num(), r.num(), r.u8() === 1); break;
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
      case 0x19: ctx.fill(FILL_RULES[r.u8()]); break;
      case 0x1a: ctx.stroke(); break;
      case 0x1b: ctx.clip(FILL_RULES[r.u8()]); break;
      case 0x1c: ctx.fillRect(r.num(), r.num(), r.num(), r.num()); break;
      case 0x1d: ctx.strokeRect(r.num(), r.num(), r.num(), r.num()); break;
      case 0x1e: ctx.clearRect(r.num(), r.num(), r.num(), r.num()); break;
      case 0x1f: {
        const family = r.str().replaceAll('"', '\\"');
        const size = r.num();
        const weight = r.u16();
        ctx.font = `${weight} ${size}px "${family}"`;
        break;
      }
      case 0x20: ctx.textAlign = TEXT_ALIGNS[r.u8()]; break;
      case 0x21: ctx.textBaseline = TEXT_BASELINES[r.u8()]; break;
      case 0x22: ctx.fillText(r.str(), r.num(), r.num()); break;
      case 0x23: ctx.strokeText(r.str(), r.num(), r.num()); break;
      default: throw new RangeError(`Unknown TCNV opcode 0x${op.toString(16)}`);
    }
  }
  if (r.pos !== r.bytes.length) throw new RangeError("Trailing bytes in TCNV stream");
}

function makePage(doc, context) {
  const { Effect, loadModule } = __tkyRt;
  const pending = Effect.runPromise(loadModule()).then(async (mod) => {
    const call = (name, ...args) =>
      mod.effects[name] ? Effect.runPromise(mod.effects[name](...args)) : undefined;
    const state = await call("islandInit", JSON.stringify(context));
    const clients = new Set();
    const source = {};
    let tail = Promise.resolve();
    const enqueue = (task) => {
      const result = tail.then(task);
      tail = result.catch(() => {});
      return result;
    };
    const update = async () => {
      for (const client of clients) await client.render();
    };
    const receive = ({ detail }) => {
      if (detail?.source === source || typeof detail?.json !== "string" || !mod.effects.islandReceive) return;
      enqueue(async () => {
        await call("islandReceive", state, detail.json);
        await update();
      }).catch((error) => doc.dispatchEvent(new CustomEvent("tky:error", { detail: error })));
    };
    doc.addEventListener("tky:message", receive);
    return {
      mod,
      state,
      clients,
      source,
      update,
      enqueue,
      call,
      idle: () => tail,
      close() {
        doc.removeEventListener("tky:message", receive);
        pages.delete(doc);
        return enqueue(async () => {
          try {
            await call("islandDispose", state);
          } finally {
            state?.release?.();
          }
        });
      },
    };
  }).catch((error) => {
    pages.delete(doc);
    throw error;
  });
  pages.set(doc, pending);
  return pending;
}

function applyBatch(root, nodes, batch, hydrateFlag) {
  if (!batch) return;
  const [slab, strings, count] = batch.fields;
  let ops;
  try {
    ops = Array.from(slab.data, Number);
  } finally {
    slab.release();
  }
  if (ops.length !== Number(count) * 5) throw new RangeError("Invalid DomOpBatch length");
  const doc = root.ownerDocument;
  const node = (id) => {
    if (!nodes.has(id)) throw new RangeError("Unknown DOM handle " + id);
    return nodes.get(id);
  };
  const fragment = doc.createDocumentFragment();
  let focus;
  for (let i = 0; i < ops.length; i += 5) {
    const [op, id, a, b, index] = ops.slice(i, i + 5);
    if (op === 10) continue;
    const text = index >= 0 ? strings[index] : "";
    if (op === 0) {
      const el =
        a === 1
          ? doc.createElementNS(strings[b] || SVG_NS, text || "g")
          : doc.createElement(tags.get(text) || text || "div");
      if (a !== 1 && (text === "checkbox" || text === "switch")) el.type = "checkbox";
      nodes.set(id, el);
      fragment.append(el);
      continue;
    }
    const el = node(id);
    switch (op) {
      case 1: el.append(node(a)); break;
      case 2: el.insertBefore(node(a), node(b)); break;
      case 3:
        for (const [key, child] of nodes) {
          if (el.contains && el.contains(child)) nodes.delete(key);
        }
        el.remove();
        break;
      case 4: el.textContent = text; break;
      case 5:
        if (text === "value" && "value" in el) {
          if (el.value !== strings[a]) el.value = strings[a];
        } else {
          el.setAttribute(text, strings[a]);
        }
        break;
      case 6: el.style.cssText = text; break;
      case 7:
        ["disabled", "selected", "checked", "expanded"].forEach((flag, bit) =>
          el.setAttribute("aria-" + flag, String(Boolean(a & (1 << bit))))
        );
        el.tabIndex = b;
        if (text) el.dataset.testid = text;
        else el.removeAttribute("data-testid");
        break;
      case 8: {
        const [x, y] = text.split(",");
        Object.assign(el.style, {
          position: "absolute",
          left: x + "px",
          top: y + "px",
          width: a + "px",
          height: b + "px",
        });
        break;
      }
      case 9: focus = id; break;
      case 11:
        if ("innerHTML" in el) el.innerHTML = text;
        break;
      case 12: {
        const bytes = hexToBytes(text);
        if (el.getContext) {
          const ctx = el.getContext("2d");
          if (ctx) replayCanvasOps(ctx, bytes, []);
        }
        break;
      }
      default: throw new RangeError("Unknown DOM op " + op);
    }
  }
  if (hydrateFlag) {
    const actual = root.querySelectorAll("*");
    const intended = fragment.querySelectorAll("*");
    const ids = new Map(Array.from(nodes, ([id, el]) => [el, id]));
    if (actual.length !== intended.length) throw new Error("Island hydration length mismatch");
    intended.forEach((el, i) => {
      if (el.localName !== actual[i].localName) throw new Error("Island hydration tag mismatch");
      nodes.set(ids.get(el), actual[i]);
    });
  } else {
    root.append(fragment);
  }
  if (focus !== undefined) node(focus).focus();
}

async function connect(root, context, mode) {
  const doc = root.ownerDocument;
  if (!root.hasAttribute("data-tky-island")) root.dataset.tkyIsland = "app";
  const page = await (pages.get(doc) || makePage(doc, context));
  const { mod, state, clients } = page;
  const name = root.dataset.tkyIsland || "app";
  const nodes = new Map();
  const events = new AbortController();
  const apply = (batch) => applyBatch(root, nodes, batch, false);
  const client = {
    module: mod,
    state,
    apply,
    idle: page.idle,
    async render() {
      apply(await page.call("islandRender", state, name));
    },
    refresh() {
      return page.enqueue(() => {
        if (clients.has(client)) return client.render();
      });
    },
    dispatch(slot, type, value) {
      return page.enqueue(async () => {
        if (!clients.has(client)) return;
        const result = await page.call("islandEvent", state, name, slot, type, value);
        if (typeof result !== "string") apply(result);
        else if (result) {
          doc.dispatchEvent(new CustomEvent("tky:message", { detail: { source: page.source, json: result } }));
        }
        await page.update();
      });
    },
    async dispose() {
      if (!clients.delete(client)) return;
      events.abort();
      mounted.delete(root);
      try {
        await (clients.size ? page.idle() : page.close());
      } finally {
        nodes.clear();
      }
    },
  };
  clients.add(client);
  try {
    if (mode === "mount") root.replaceChildren();
    const initial = await page.enqueue(() =>
      page.call(mode === "mount" ? "islandMount" : "islandHydrate", state, name)
    );
    applyBatch(root, nodes, initial, mode === "hydrate");
    for (const el of root.querySelectorAll("[data-tky-node]")) {
      if (el.closest("[data-tky-island]") === root) nodes.set(Number(el.dataset.tkyNode), el);
    }
    for (const type of ["click", "input", "change", "keydown", "submit", "focusin", "focusout"]) {
      root.addEventListener(
        type,
        (event) => {
          const target = event.target.closest("[data-tky-slot]");
          if (!target || !root.contains(target) || target.closest("[data-tky-island]") !== root) return;
          const value = event.key ?? (target.type === "checkbox" ? String(target.checked) : target.value ?? "");
          client
            .dispatch(target.dataset.tkySlot, type, value)
            .catch((error) => root.dispatchEvent(new CustomEvent("tky:error", { detail: error, bubbles: true })));
        },
        { signal: events.signal }
      );
    }
    await client.refresh();
    return client;
  } catch (error) {
    await client.dispose();
    throw error;
  }
}

function start(root, context, mode) {
  if (!mounted.has(root)) {
    const pending = connect(root, context, mode).catch((error) => {
      mounted.delete(root);
      throw error;
    });
    mounted.set(root, pending);
  }
  return mounted.get(root);
}

export function mount(root, context = {}) {
  return start(root, context, "mount");
}

export function hydrate(root, context = {}) {
  return start(root, context, "hydrate");
}
