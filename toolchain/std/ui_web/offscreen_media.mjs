// Offscreen media providers for LayerOffscreen (0-import image.core.wasm) and
// layerJsHostOffscreen (explicit JS host adapter injection).
// Zero npm dependencies; runs in Node, Cloudflare Workers (workerd), Deno, Bun, and headless hosts.

export const REQUIRED_IMAGE_CORE_EXPORTS = [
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
const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder("utf-8", { fatal: true });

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

function parseHexNibble(code) {
  if (code >= 48 && code <= 57) return code - 48;
  if (code >= 65 && code <= 70) return code - 55;
  if (code >= 97 && code <= 102) return code - 87;
  return -1;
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
  if (typeof csv === "string" && csv.startsWith("f64le:")) {
    const bytes = hexToBytes(csv.slice(6));
    if (bytes.length % 8 !== 0) {
      throw new RangeError(`Expected f64le slot payload length multiple of 8, got ${bytes.length}`);
    }
    const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const out = new Float64Array(bytes.length / 8);
    for (let i = 0; i < out.length; i += 1) {
      out[i] = dv.getFloat64(i * 8, true);
    }
    return out;
  }
  const parts = csv.split(",").map((s) => Number(s.trim()));
  const out = new Float64Array(parts.length);
  for (let i = 0; i < parts.length; i += 1) {
    out[i] = Number.isFinite(parts[i]) ? parts[i] : 0;
  }
  return out;
}

function packFontsCsv(fontsHexCsv) {
  if (!fontsHexCsv) return new Uint8Array(4);
  const fontBufs = fontsHexCsv
    .split(",")
    .filter((s) => s.length > 0)
    .map((h) => hexToBytes(h));
  let total = 4;
  for (const f of fontBufs) total += 4 + f.length;
  const out = new Uint8Array(total);
  const dv = new DataView(out.buffer);
  dv.setUint32(0, fontBufs.length, true);
  let pos = 4;
  for (const f of fontBufs) {
    dv.setUint32(pos, f.length, true);
    pos += 4;
    out.set(f, pos);
    pos += f.length;
  }
  return out;
}

function formatOk(width, height, bytes) {
  return `OK:${width}:${height}:${bytesToHex(bytes)}`;
}

function formatErr(err) {
  return `ERR:${err instanceof Error ? err.message : String(err)}`;
}

export async function loadImageCoreWasm(source) {
  let mod;
  if (source instanceof WebAssembly.Module) {
    mod = source;
  } else if (source instanceof Uint8Array || source instanceof ArrayBuffer) {
    mod = await WebAssembly.compile(source);
  } else {
    throw new TypeError("loadImageCoreWasm expects WebAssembly.Module, Uint8Array, or ArrayBuffer");
  }

  // Strictly enforce 0-import self-contained core submodule invariant.
  const imports = WebAssembly.Module.imports(mod);
  if (imports.length !== 0) {
    throw new Error(
      `image.core.wasm must have 0 imports (found ${imports.length}: ${imports.map((i) => `${i.module}.${i.name}`).join(", ")})`
    );
  }

  const instance = await WebAssembly.instantiate(mod, {});
  const exports = instance.exports;
  for (const name of REQUIRED_IMAGE_CORE_EXPORTS) {
    if (!(name in exports)) {
      throw new Error(`image.core.wasm missing required export "${name}"`);
    }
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
      const outWidth = dv.getUint32(12, true);
      const outHeight = dv.getUint32(16, true);
      const payload = outLen > 0 ? new Uint8Array(memory.buffer, outPtr, outLen).slice() : new Uint8Array(0);
      if (status !== STATUS_OK) {
        const msg = payload.length > 0 ? textDecoder.decode(payload) : `image.core.wasm error status ${status}`;
        return formatErr(msg);
      }
      return formatOk(outWidth, outHeight, payload);
    } finally {
      if (outPtr !== 0 && outLen > 0) dealloc(outPtr, outLen);
      dealloc(hdrPtr, HEADER_BYTES);
    }
  }

  return {
    module: mod,
    exports,
    importCount: imports.length,
    offscreenMode: () => "wasm-core",

    renderCanvasHex(width, height, scaleMilli, formatCode, opsHex, slotsCsv) {
      try {
        const opsBytes = hexToBytes(opsHex);
        const slots = parseSlotsCsv(slotsCsv);
        const slotsBytes = new Uint8Array(slots.buffer, slots.byteOffset, slots.byteLength);
        const scale = Math.max(0.001, Number(scaleMilli) / 1000);
        return withBytes(opsBytes, (opsPtr, opsLen) =>
          withBytes(slotsBytes, (slotsPtr) =>
            invokeWithHeader((hdrPtr) =>
              exports.render_canvas_ops(
                Number(width) >>> 0,
                Number(height) >>> 0,
                scale,
                opsPtr,
                opsLen,
                slotsPtr,
                slots.length,
                Number(formatCode) >>> 0,
                hdrPtr
              )
            )
          )
        );
      } catch (err) {
        return formatErr(err);
      }
    },

    renderSvgHex(width, height, scaleMilli, formatCode, svgMarkup, fontsHexCsv) {
      try {
        const svgBytes = textEncoder.encode(svgMarkup);
        const fontsPack = packFontsCsv(fontsHexCsv);
        const scale = Math.max(0.001, Number(scaleMilli) / 1000);
        return withBytes(svgBytes, (svgPtr, svgLen) =>
          withBytes(fontsPack, (fontsPtr, fontsLen) =>
            invokeWithHeader((hdrPtr) =>
              exports.render_svg(
                svgPtr,
                svgLen,
                Number(width) >>> 0,
                Number(height) >>> 0,
                scale,
                fontsPtr,
                fontsLen,
                Number(formatCode) >>> 0,
                hdrPtr
              )
            )
          )
        );
      } catch (err) {
        return formatErr(err);
      }
    },

    decodeImageHex(inputHex) {
      try {
        const inBytes = hexToBytes(inputHex);
        return withBytes(inBytes, (inPtr, inLen) =>
          invokeWithHeader((hdrPtr) => exports.decode_image(inPtr, inLen, hdrPtr))
        );
      } catch (err) {
        return formatErr(err);
      }
    },

    encodeImageHex(width, height, srcFmt, dstFmt, inputHex) {
      try {
        const inBytes = hexToBytes(inputHex);
        return withBytes(inBytes, (inPtr, inLen) =>
          invokeWithHeader((hdrPtr) =>
            exports.encode_image_with_src_format(
              inPtr,
              inLen,
              Number(width) >>> 0,
              Number(height) >>> 0,
              Number(srcFmt) >>> 0,
              Number(dstFmt) >>> 0,
              hdrPtr
            )
          )
        );
      } catch (err) {
        return formatErr(err);
      }
    },

    resizeImageHex(srcW, srcH, dstW, dstH, formatCode, inputHex) {
      try {
        const inBytes = hexToBytes(inputHex);
        return withBytes(inBytes, (inPtr, inLen) =>
          invokeWithHeader((hdrPtr) =>
            exports.resize_image(
              inPtr,
              inLen,
              Number(srcW) >>> 0,
              Number(srcH) >>> 0,
              Number(dstW) >>> 0,
              Number(dstH) >>> 0,
              Number(formatCode) >>> 0,
              hdrPtr
            )
          )
        );
      } catch (err) {
        return formatErr(err);
      }
    },
  };
}

export function createJsHostOffscreenService(adapter) {
  if (!adapter || typeof adapter !== "object") {
    throw new TypeError("createJsHostOffscreenService expects a host adapter object");
  }
  const name = typeof adapter.name === "string" && adapter.name.length > 0 ? adapter.name : "js-adapter";
  const unpackFonts = (csv) =>
    csv ? csv.split(",").filter((s) => s.length > 0).map((h) => hexToBytes(h)) : [];

  return {
    adapterName: () => name,
    offscreenMode: () => name,

    async renderCanvasHex(width, height, scaleMilli, formatCode, opsHex, slotsCsv) {
      try {
        const res = await adapter.renderCanvasOps({
          width: Number(width),
          height: Number(height),
          scale: Math.max(0.001, Number(scaleMilli) / 1000),
          format: Number(formatCode) === 1 ? "png" : "rgba8",
          opsBytes: hexToBytes(opsHex),
          slots: Array.from(parseSlotsCsv(slotsCsv)),
        });
        return formatOk(res.width, res.height, res.bytes);
      } catch (err) {
        return formatErr(err);
      }
    },

    async renderSvgHex(width, height, scaleMilli, formatCode, svgMarkup, fontsHexCsv) {
      try {
        const res = await adapter.renderSvg({
          svgMarkup,
          width: Number(width),
          height: Number(height),
          scale: Math.max(0.001, Number(scaleMilli) / 1000),
          format: Number(formatCode) === 1 ? "png" : "rgba8",
          fonts: unpackFonts(fontsHexCsv),
        });
        return formatOk(res.width, res.height, res.bytes);
      } catch (err) {
        return formatErr(err);
      }
    },

    async decodeImageHex(inputHex) {
      try {
        const res = await adapter.decodeImage({ bytes: hexToBytes(inputHex) });
        return formatOk(res.width, res.height, res.bytes);
      } catch (err) {
        return formatErr(err);
      }
    },

    async encodeImageHex(width, height, srcFmt, dstFmt, inputHex) {
      try {
        const res = await adapter.encodeImage({
          width: Number(width),
          height: Number(height),
          srcFormat: Number(srcFmt) === 1 ? "png" : "rgba8",
          dstFormat: Number(dstFmt) === 1 ? "png" : "rgba8",
          bytes: hexToBytes(inputHex),
        });
        return formatOk(res.width ?? Number(width), res.height ?? Number(height), res.bytes);
      } catch (err) {
        return formatErr(err);
      }
    },

    async resizeImageHex(srcW, srcH, dstW, dstH, formatCode, inputHex) {
      try {
        const res = await adapter.resizeImage({
          srcWidth: Number(srcW),
          srcHeight: Number(srcH),
          dstWidth: Number(dstW),
          dstHeight: Number(dstH),
          format: Number(formatCode) === 1 ? "png" : "rgba8",
          bytes: hexToBytes(inputHex),
        });
        return formatOk(res.width ?? Number(dstW), res.height ?? Number(dstH), res.bytes);
      } catch (err) {
        return formatErr(err);
      }
    },
  };
}

export async function createOffscreenCoreService(options = {}) {
  if (options.wasmModule || options.wasmBytes) {
    return await loadImageCoreWasm(options.wasmModule ?? options.wasmBytes);
  }
  throw new TypeError("createOffscreenCoreService requires { wasmModule } or { wasmBytes }");
}

export async function makeLayerOffscreen(Layer, Effect, OffscreenMediaHostTag, options = {}) {
  const svc = await createOffscreenCoreService(options);
  return Layer.succeed(OffscreenMediaHostTag, {
    offscreenMode: () => Effect.sync(() => svc.offscreenMode()),
    renderCanvasHex: (...args) => Effect.promise(() => Promise.resolve(svc.renderCanvasHex(...args))),
    renderSvgHex: (...args) => Effect.promise(() => Promise.resolve(svc.renderSvgHex(...args))),
    decodeImageHex: (...args) => Effect.promise(() => Promise.resolve(svc.decodeImageHex(...args))),
    encodeImageHex: (...args) => Effect.promise(() => Promise.resolve(svc.encodeImageHex(...args))),
    resizeImageHex: (...args) => Effect.promise(() => Promise.resolve(svc.resizeImageHex(...args))),
  });
}

export function layerJsHostOffscreen(Layer, Effect, JsHostOffscreenTag, adapter) {
  const svc = createJsHostOffscreenService(adapter);
  return Layer.succeed(JsHostOffscreenTag, {
    adapterName: () => Effect.sync(() => svc.adapterName()),
    renderCanvasHex: (...args) => Effect.promise(() => Promise.resolve(svc.renderCanvasHex(...args))),
    renderSvgHex: (...args) => Effect.promise(() => Promise.resolve(svc.renderSvgHex(...args))),
    decodeImageHex: (...args) => Effect.promise(() => Promise.resolve(svc.decodeImageHex(...args))),
    encodeImageHex: (...args) => Effect.promise(() => Promise.resolve(svc.encodeImageHex(...args))),
    resizeImageHex: (...args) => Effect.promise(() => Promise.resolve(svc.resizeImageHex(...args))),
  });
}
