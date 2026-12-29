// Target wasm-jspi offscreen host module for std/ui_web (`tky_ui_offscreen`).
// Loads the 0-import `image.core.wasm` submodule on demand ONLY when
// OffscreenJspiHostLayer is live after MIR DCE.

export function createJsHost(host) {
  const REQUIRED_EXPORTS = [
    "memory",
    "alloc",
    "dealloc",
    "render_canvas_ops",
    "render_svg",
    "decode_image",
    "encode_image",
    "encode_image_with_src_format",
    "resize_image",
  ];
  const HEADER_BYTES = 20;
  const STATUS_OK = 0;
  const enc = new TextEncoder();
  const dec = new TextDecoder("utf-8", { fatal: true });

  function parseHexNibble(code) {
    if (code >= 48 && code <= 57) return code - 48;
    if (code >= 65 && code <= 70) return code - 55;
    if (code >= 97 && code <= 102) return code - 87;
    return -1;
  }

  function hexToBytes(hex) {
    if (!hex) return new Uint8Array(0);
    if (typeof hex !== "string" || hex.length % 2 !== 0) {
      throw new RangeError("Expected even-length hex payload");
    }
    const out = new Uint8Array(hex.length / 2);
    for (let i = 0; i < out.length; i += 1) {
      const hi = parseHexNibble(hex.charCodeAt(i * 2));
      const lo = parseHexNibble(hex.charCodeAt(i * 2 + 1));
      if (hi < 0 || lo < 0) throw new RangeError(`Invalid hex digit at offset ${i * 2}`);
      out[i] = (hi << 4) | lo;
    }
    return out;
  }

  function bytesToHex(bytes) {
    let out = "";
    for (let i = 0; i < bytes.length; i += 1) {
      out += bytes[i].toString(16).padStart(2, "0");
    }
    return out;
  }

  function parseSlotsCsv(csv) {
    if (!csv) return new Float64Array(0);
    if (csv.startsWith("f64le:")) {
      const bytes = hexToBytes(csv.slice(6));
      if (bytes.length % 8 !== 0) throw new RangeError("Invalid f64le slot payload length");
      const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
      const out = new Float64Array(bytes.length / 8);
      for (let i = 0; i < out.length; i += 1) out[i] = dv.getFloat64(i * 8, true);
      return out;
    }
    const parts = csv.split(",").map((s) => Number(s.trim()));
    const out = new Float64Array(parts.length);
    for (let i = 0; i < parts.length; i += 1) out[i] = Number.isFinite(parts[i]) ? parts[i] : 0;
    return out;
  }

  function packFontsCsv(fontsHexCsv) {
    if (!fontsHexCsv) return new Uint8Array(4);
    const bufs = fontsHexCsv.split(",").filter((s) => s.length > 0).map((h) => hexToBytes(h));
    let total = 4;
    for (const f of bufs) total += 4 + f.length;
    const out = new Uint8Array(total);
    const dv = new DataView(out.buffer);
    dv.setUint32(0, bufs.length, true);
    let pos = 4;
    for (const f of bufs) {
      dv.setUint32(pos, f.length, true);
      pos += 4;
      out.set(f, pos);
      pos += f.length;
    }
    return out;
  }

  function formatErr(err) {
    return `ERR:${err instanceof Error ? err.message : String(err)}`;
  }

  let cachedPromise = null;

  async function loadCore() {
    if (!cachedPromise) {
      cachedPromise = (async () => {
        let source = globalThis.__tkyImageCoreWasm;
        if (!source && host.isNode && typeof process !== "undefined" && typeof process.getBuiltinModule === "function") {
          const fs = process.getBuiltinModule("fs");
          const envPath = process.env.TKY_IMAGE_CORE_WASM;
          const compDir = process.env.TKY_WASM_COMPONENT_DIR;
          const target = envPath || (compDir ? `${compDir}/image.core.wasm` : "");
          if (!target) {
            throw new Error("TKY_IMAGE_CORE_WASM or TKY_WASM_COMPONENT_DIR must be set for LayerOffscreen on wasm-jspi");
          }
          source = fs.readFileSync(target);
        }
        if (!source) {
          throw new Error("No image.core.wasm source configured (set globalThis.__tkyImageCoreWasm)");
        }
        const mod =
          source instanceof WebAssembly.Module
            ? source
            : await WebAssembly.compile(source instanceof ArrayBuffer ? source : new Uint8Array(source));
        const imports = WebAssembly.Module.imports(mod);
        if (imports.length !== 0) {
          throw new Error(`image.core.wasm must have 0 imports (found ${imports.length})`);
        }
        const instance = await WebAssembly.instantiate(mod, {});
        const exports = instance.exports;
        for (const name of REQUIRED_EXPORTS) {
          if (!(name in exports)) throw new Error(`image.core.wasm missing export "${name}"`);
        }
        const { memory, alloc, dealloc } = exports;
        function withBytes(bytes, fn) {
          const len = bytes.length;
          const ptr = len > 0 ? alloc(len) >>> 0 : 0;
          if (len > 0 && ptr === 0) throw new Error("image.core.wasm alloc failed");
          try {
            if (len > 0) new Uint8Array(memory.buffer, ptr, len).set(bytes);
            return fn(ptr, len);
          } finally {
            if (len > 0) dealloc(ptr, len);
          }
        }
        function invokeWithHeader(call) {
          const hdrPtr = alloc(HEADER_BYTES) >>> 0;
          if (hdrPtr === 0) throw new Error("image.core.wasm header alloc failed");
          let outPtr = 0;
          let outLen = 0;
          try {
            new Uint8Array(memory.buffer, hdrPtr, HEADER_BYTES).fill(0);
            call(hdrPtr);
            const dv = new DataView(memory.buffer, hdrPtr, HEADER_BYTES);
            const status = dv.getUint32(0, true);
            outPtr = dv.getUint32(4, true);
            outLen = dv.getUint32(8, true);
            const w = dv.getUint32(12, true);
            const h = dv.getUint32(16, true);
            const payload = outLen > 0 ? new Uint8Array(memory.buffer, outPtr, outLen).slice() : new Uint8Array(0);
            if (status !== STATUS_OK) {
              return formatErr(payload.length > 0 ? dec.decode(payload) : `image.core.wasm status ${status}`);
            }
            return `OK:${w}:${h}:${bytesToHex(payload)}`;
          } finally {
            if (outPtr !== 0 && outLen > 0) dealloc(outPtr, outLen);
            dealloc(hdrPtr, HEADER_BYTES);
          }
        }
        return { exports, withBytes, invokeWithHeader };
      })();
    }
    return await cachedPromise;
  }

  return {
    render_canvas_hex: new WebAssembly.Suspending(async (_ctx, w, h, sm, fmt, opsPtr, slotsPtr) => {
      try {
        const core = await loadCore();
        const opsBytes = hexToBytes(host.readString(opsPtr));
        const slots = parseSlotsCsv(host.readString(slotsPtr));
        const slotsBytes = new Uint8Array(slots.buffer, slots.byteOffset, slots.byteLength);
        const scale = Math.max(0.001, Number(sm) / 1000);
        const out = core.withBytes(opsBytes, (opP, opN) =>
          core.withBytes(slotsBytes, (slP) =>
            core.invokeWithHeader((hdr) =>
              core.exports.render_canvas_ops(Number(w) >>> 0, Number(h) >>> 0, scale, opP, opN, slP, slots.length, Number(fmt) >>> 0, hdr)
            )
          )
        );
        return host.allocString(out);
      } catch (err) {
        return host.allocString(formatErr(err));
      }
    }),
    render_svg_hex: new WebAssembly.Suspending(async (_ctx, w, h, sm, fmt, svgPtr, fontsPtr) => {
      try {
        const core = await loadCore();
        const svgBytes = enc.encode(host.readString(svgPtr));
        const fontsPack = packFontsCsv(host.readString(fontsPtr));
        const scale = Math.max(0.001, Number(sm) / 1000);
        const out = core.withBytes(svgBytes, (sP, sN) =>
          core.withBytes(fontsPack, (fP, fN) =>
            core.invokeWithHeader((hdr) =>
              core.exports.render_svg(sP, sN, Number(w) >>> 0, Number(h) >>> 0, scale, fP, fN, Number(fmt) >>> 0, hdr)
            )
          )
        );
        return host.allocString(out);
      } catch (err) {
        return host.allocString(formatErr(err));
      }
    }),
    decode_image_hex: new WebAssembly.Suspending(async (_ctx, hexPtr) => {
      try {
        const core = await loadCore();
        const inBytes = hexToBytes(host.readString(hexPtr));
        const out = core.withBytes(inBytes, (p, n) => core.invokeWithHeader((hdr) => core.exports.decode_image(p, n, hdr)));
        return host.allocString(out);
      } catch (err) {
        return host.allocString(formatErr(err));
      }
    }),
    encode_image_hex: new WebAssembly.Suspending(async (_ctx, w, h, sf, df, hexPtr) => {
      try {
        const core = await loadCore();
        const inBytes = hexToBytes(host.readString(hexPtr));
        const out = core.withBytes(inBytes, (p, n) =>
          core.invokeWithHeader((hdr) =>
            core.exports.encode_image_with_src_format(
              p,
              n,
              Number(w) >>> 0,
              Number(h) >>> 0,
              Number(sf) >>> 0,
              Number(df) >>> 0,
              hdr
            )
          )
        );
        return host.allocString(out);
      } catch (err) {
        return host.allocString(formatErr(err));
      }
    }),
    resize_image_hex: new WebAssembly.Suspending(async (_ctx, sw, sh, dw, dh, fmt, hexPtr) => {
      try {
        const core = await loadCore();
        const inBytes = hexToBytes(host.readString(hexPtr));
        const out = core.withBytes(inBytes, (p, n) =>
          core.invokeWithHeader((hdr) =>
            core.exports.resize_image(p, n, Number(sw) >>> 0, Number(sh) >>> 0, Number(dw) >>> 0, Number(dh) >>> 0, Number(fmt) >>> 0, hdr)
          )
        );
        return host.allocString(out);
      } catch (err) {
        return host.allocString(formatErr(err));
      }
    }),
  };
}
