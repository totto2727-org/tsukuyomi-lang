// Browser-only Web Canvas2D / OffscreenCanvas service provider for LayerWebCanvas.
// Intentionally imports ONLY ./canvas_2d.mjs: 0 bytes of Rust, Skia, resvg, or image.core.wasm.

import { hexToBytes, replayCanvasOps } from "./canvas_2d.mjs";

const FORMAT_RGBA8 = 0;
const FORMAT_PNG = 1;
const MAX_DIM = 8192;
const MAX_PIXELS = 4 * 1024 * 1024;
const MAX_OUTPUT_BYTES = MAX_PIXELS * 4;

function validateDimensions(w, h, label) {
  if (!Number.isInteger(w) || !Number.isInteger(h) || w <= 0 || h <= 0) {
    throw new RangeError(`${label} dimensions must be positive integers`);
  }
  if (w > MAX_DIM || h > MAX_DIM || w * h > MAX_PIXELS) {
    throw new RangeError(`${label} dimensions exceed pixel budget (${MAX_DIM} max dim, ${MAX_PIXELS} max pixels)`);
  }
}

function computeScaledDims(width, height, scaleMilli, label) {
  const w = Number(width);
  const h = Number(height);
  const sm = Number(scaleMilli);
  if (!Number.isFinite(w) || !Number.isFinite(h) || w <= 0 || h <= 0) {
    throw new RangeError(`${label} dimensions must be positive`);
  }
  if (!Number.isFinite(sm) || sm <= 0) {
    throw new RangeError(`${label} scale must be finite and positive`);
  }
  const scale = Math.max(0.001, sm / 1000);
  const pxW = Math.ceil(w * scale);
  const pxH = Math.ceil(h * scale);
  validateDimensions(pxW, pxH, label);
  return { pxW, pxH, scale };
}

function bytesToHex(bytes) {
  if (bytes.length > MAX_OUTPUT_BYTES) {
    throw new RangeError(`Output payload exceeds byte limit (${MAX_OUTPUT_BYTES})`);
  }
  let out = "";
  for (let i = 0; i < bytes.length; i += 1) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

function parseSlotsCsv(csv) {
  if (!csv) return [];
  if (typeof csv === "string" && csv.startsWith("f64le:")) {
    const bytes = hexToBytes(csv.slice(6));
    if (bytes.length % 8 !== 0) {
      throw new RangeError(`Expected f64le slot payload length multiple of 8, got ${bytes.length}`);
    }
    const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const out = Array.from({ length: bytes.length / 8 });
    for (let i = 0; i < out.length; i += 1) {
      out[i] = dv.getFloat64(i * 8, true);
    }
    return out;
  }
  return csv
    .split(",")
    .map((part) => Number(part.trim()))
    .map((v) => (Number.isFinite(v) ? v : 0));
}

function formatOk(width, height, bytes) {
  return `OK:${width}:${height}:${bytesToHex(bytes)}`;
}

function formatErr(err) {
  return `ERR:${err instanceof Error ? err.message : String(err)}`;
}

function defaultCreateCanvas(width, height) {
  if (typeof OffscreenCanvas === "function") {
    return new OffscreenCanvas(width, height);
  }
  if (typeof document !== "undefined" && typeof document.createElement === "function") {
    const el = document.createElement("canvas");
    el.width = width;
    el.height = height;
    return el;
  }
  throw new Error("No browser OffscreenCanvas or document.createElement('canvas') available");
}

async function canvasToPngBytes(canvas, options) {
  if (options.encodePng) {
    const ctx = canvas.getContext("2d");
    const img = ctx.getImageData(0, 0, canvas.width, canvas.height);
    return new Uint8Array(await options.encodePng(canvas.width, canvas.height, img.data));
  }
  if (typeof canvas.convertToBlob === "function") {
    const blob = await canvas.convertToBlob({ type: "image/png" });
    return new Uint8Array(await blob.arrayBuffer());
  }
  if (typeof canvas.toBlob === "function") {
    const blob = await new Promise((resolve, reject) => {
      canvas.toBlob((b) => (b ? resolve(b) : reject(new Error("canvas.toBlob returned null"))), "image/png");
    });
    return new Uint8Array(await blob.arrayBuffer());
  }
  throw new Error("Canvas PNG export unavailable");
}

async function exportCanvasResult(canvas, formatCode, options) {
  if (Number(formatCode) === FORMAT_PNG) {
    const pngBytes = await canvasToPngBytes(canvas, options);
    return formatOk(canvas.width, canvas.height, pngBytes);
  }
  const ctx = canvas.getContext("2d");
  const img = ctx.getImageData(0, 0, canvas.width, canvas.height);
  return formatOk(canvas.width, canvas.height, new Uint8Array(img.data.buffer, img.data.byteOffset, img.data.byteLength));
}

export function createWebCanvasService(options = {}) {
  const createCanvas = options.createCanvas ?? defaultCreateCanvas;

  return {
    async renderCanvasHex(width, height, scaleMilli, formatCode, opsHex, slotsCsv) {
      try {
        const { pxW, pxH, scale } = computeScaledDims(width, height, scaleMilli, "Canvas");
        const canvas = createCanvas(pxW, pxH);
        const ctx = canvas.getContext("2d");
        if (!ctx) return formatErr("2D context unavailable");
        if (ctx.scale) ctx.scale(scale, scale);
        replayCanvasOps(ctx, hexToBytes(opsHex), parseSlotsCsv(slotsCsv));
        return await exportCanvasResult(canvas, formatCode, options);
      } catch (err) {
        return formatErr(err);
      }
    },

    async renderSvgHex(width, height, scaleMilli, formatCode, svgMarkup) {
      try {
        const { pxW, pxH, scale } = computeScaledDims(width, height, scaleMilli, "SVG");
        if (typeof svgMarkup !== "string" || !svgMarkup.includes("<svg")) {
          return formatErr("Expected sanitized inline SVG markup");
        }
        const canvas = createCanvas(pxW, pxH);
        const ctx = canvas.getContext("2d");
        if (!ctx) return formatErr("2D context unavailable");
        if (options.drawSvg) {
          await options.drawSvg(ctx, svgMarkup, pxW, pxH, scale);
        } else if (typeof Blob === "function" && typeof createImageBitmap === "function") {
          const blob = new Blob([svgMarkup], { type: "image/svg+xml;charset=utf-8" });
          const bmp = await createImageBitmap(blob);
          try {
            ctx.drawImage(bmp, 0, 0, pxW, pxH);
          } finally {
            bmp.close?.();
          }
        } else {
          return formatErr("Browser SVG rasterization (Blob + createImageBitmap) unavailable");
        }
        return await exportCanvasResult(canvas, formatCode, options);
      } catch (err) {
        return formatErr(err);
      }
    },

    async decodeImageHex(inputHex) {
      try {
        const bytes = hexToBytes(inputHex);
        if (options.decodeImage) {
          const res = await options.decodeImage(bytes);
          validateDimensions(res.width, res.height, "Image");
          return formatOk(res.width, res.height, res.bytes);
        }
        if (typeof Blob === "function" && typeof createImageBitmap === "function") {
          const bmp = await createImageBitmap(new Blob([bytes]));
          try {
            validateDimensions(bmp.width, bmp.height, "Image");
            const canvas = createCanvas(bmp.width, bmp.height);
            const ctx = canvas.getContext("2d");
            ctx.drawImage(bmp, 0, 0);
            const img = ctx.getImageData(0, 0, bmp.width, bmp.height);
            return formatOk(bmp.width, bmp.height, new Uint8Array(img.data.buffer, img.data.byteOffset, img.data.byteLength));
          } finally {
            bmp.close?.();
          }
        }
        return formatErr("Browser image decode unavailable");
      } catch (err) {
        return formatErr(err);
      }
    },

    async encodeImageHex(width, height, srcFmt, dstFmt, inputHex) {
      try {
        const w = Number(width);
        const h = Number(height);
        validateDimensions(w, h, "Encode");
        const bytes = hexToBytes(inputHex);
        if (Number(dstFmt) === FORMAT_RGBA8) return formatOk(w, h, bytes);
        if (Number(srcFmt) === FORMAT_PNG && Number(dstFmt) === FORMAT_PNG) return formatOk(w, h, bytes);
        if (options.encodePng) {
          return formatOk(w, h, new Uint8Array(await options.encodePng(w, h, bytes)));
        }
        const canvas = createCanvas(w, h);
        const ctx = canvas.getContext("2d");
        const imgData = new ImageData(new Uint8ClampedArray(bytes), w, h);
        ctx.putImageData(imgData, 0, 0);
        return formatOk(w, h, await canvasToPngBytes(canvas, options));
      } catch (err) {
        return formatErr(err);
      }
    },

    async resizeImageHex(srcW, srcH, dstW, dstH, formatCode, inputHex) {
      try {
        const sw = Number(srcW);
        const sh = Number(srcH);
        const dw = Number(dstW);
        const dh = Number(dstH);
        validateDimensions(sw, sh, "Source resize");
        validateDimensions(dw, dh, "Target resize");
        const bytes = hexToBytes(inputHex);
        if (options.resizeImage) {
          const res = await options.resizeImage(sw, sh, dw, dh, Number(formatCode), bytes);
          return formatOk(dw, dh, res.bytes);
        }
        const srcCanvas = createCanvas(sw, sh);
        const sCtx = srcCanvas.getContext("2d");
        sCtx.putImageData(new ImageData(new Uint8ClampedArray(bytes), sw, sh), 0, 0);
        const dstCanvas = createCanvas(dw, dh);
        const dCtx = dstCanvas.getContext("2d");
        dCtx.drawImage(srcCanvas, 0, 0, dw, dh);
        return await exportCanvasResult(dstCanvas, formatCode, options);
      } catch (err) {
        return formatErr(err);
      }
    },
  };
}

export function makeLayerWebCanvas(Layer, Effect, WebCanvasHostTag, options = {}) {
  const raw = createWebCanvasService(options);
  return Layer.succeed(WebCanvasHostTag, {
    renderCanvasHex: (...args) => Effect.promise(() => raw.renderCanvasHex(...args)),
    renderSvgHex: (...args) => Effect.promise(() => raw.renderSvgHex(...args)),
    decodeImageHex: (...args) => Effect.promise(() => raw.decodeImageHex(...args)),
    encodeImageHex: (...args) => Effect.promise(() => raw.encodeImageHex(...args)),
    resizeImageHex: (...args) => Effect.promise(() => raw.resizeImageHex(...args)),
  });
}
