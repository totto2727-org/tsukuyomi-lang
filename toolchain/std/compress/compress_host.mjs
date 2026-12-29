// Target wasm-jspi host module for std/compress (CompressionStream/DecompressionStream + node:zlib fallback).

export function createJsHost(host) {
  function statusResult(code, payload) {
    const out = new Uint8Array(1 + (payload ? payload.length : 0));
    out[0] = code;
    if (payload && payload.length > 0) out.set(payload, 1);
    return out;
  }

  function opMeta(op) {
    switch (op) {
      case 1n: return { format: "gzip", decompress: false };
      case 2n: return { format: "gzip", decompress: true };
      case 3n: return { format: "deflate", decompress: false };
      case 4n: return { format: "deflate", decompress: true };
      case 5n: return { format: "deflate-raw", decompress: false };
      case 6n: return { format: "deflate-raw", decompress: true };
      case 7n: return { format: "zstd", decompress: false };
      case 8n: return { format: "zstd", decompress: true };
      case 9n: return { format: "brotli", decompress: false };
      case 10n: return { format: "brotli", decompress: true };
      default: return null;
    }
  }

  function validateInput(meta, input, limitBig) {
    if (!meta.decompress) return 0;
    if (limitBig < 0n) return 6;
    if (meta.format === "gzip") {
      if (input.length >= 2 && (input[0] !== 0x1f || input[1] !== 0x8b)) return 2;
      if (input.length < 18) return 1;
      if (input[2] !== 8) return 3;
    } else if (meta.format === "deflate") {
      if (input.length < 6) return 1;
      const cmf = input[0];
      const flg = input[1];
      if ((cmf & 0x0f) !== 8 || (cmf >> 4) > 7 || ((cmf * 256 + flg) % 31) !== 0 || (flg & 0x20) !== 0) {
        return 3;
      }
    } else if (meta.format === "zstd") {
      if (input.length < 4) return 1;
      const isFrame = input[0] === 0x28 && input[1] === 0xb5 && input[2] === 0x2f && input[3] === 0xfd;
      const isSkip = input[0] >= 0x50 && input[0] <= 0x5f && input[1] === 0x2a && input[2] === 0x4d && input[3] === 0x18;
      if (!isFrame && !isSkip) return 2;
    } else if (input.length === 0) {
      return 1;
    }
    return 0;
  }

  function mapErrStatus(format, err) {
    if (err?.code === "ERR_BUFFER_TOO_LARGE") return 6;
    const msg = String(err?.message ?? err ?? "").toLowerCase();
    if (msg.includes("checksum") || msg.includes("data check") || msg.includes("crc") || msg.includes("adler") || msg.includes("data corruption")) return 4;
    if (msg.includes("content size") || msg.includes("length check") || msg.includes("isize") || msg.includes("incorrect length")) return 5;
    if (msg.includes("unknown frame") || msg.includes("magic")) return 2;
    if (msg.includes("header") || msg.includes("method")) return 3;
    if (msg.includes("unexpected end") || msg.includes("unexpected eof") || msg.includes("incomplete") || msg.includes("truncated")) return 1;
    if (format === "gzip" && msg.includes("integrity check")) return 4;
    return 8;
  }

  function concatChunks(chunks, total) {
    const out = new Uint8Array(total);
    let off = 0;
    for (const c of chunks) {
      out.set(c, off);
      off += c.byteLength;
    }
    return out;
  }

  function isUnsupportedStreamErr(err) {
    return err instanceof TypeError || String(err?.name ?? "") === "TypeError";
  }

  function parseLevelParam(meta, limitBig) {
    if (meta.decompress) return { ok: true, level: null };
    if (limitBig < 0n) return { ok: false, status: 10 };
    if (limitBig === 0n) return { ok: true, level: null };
    const maxParam = meta.format === "brotli" ? 12n : meta.format === "zstd" ? 23n : 10n;
    const minParam = meta.format === "brotli" ? 1n : 2n;
    if (limitBig < minParam || limitBig > maxParam) return { ok: false, status: 10 };
    return { ok: true, level: Number(limitBig - 1n) };
  }

  function nodeFallback(meta, input, maxBytes, level) {
    if (!(host.isNode && typeof process !== "undefined" && process.versions?.node && typeof process.getBuiltinModule === "function")) {
      return statusResult(7, null);
    }
    const zlib = process.getBuiltinModule("zlib");
    const opts = { maxOutputLength: Math.max(1, maxBytes) };
    try {
      if (meta.format === "gzip") {
        if (!meta.decompress) {
          const zopts = level === null ? undefined : { level };
          return statusResult(0, new Uint8Array(zlib.gzipSync(input, zopts)));
        }
        const out = zlib.gunzipSync(input, opts);
        if (out.byteLength > maxBytes) return statusResult(6, null);
        return statusResult(0, new Uint8Array(out));
      }
      if (meta.format === "deflate") {
        if (!meta.decompress) {
          const zopts = level === null ? undefined : { level };
          return statusResult(0, new Uint8Array(zlib.deflateSync(input, zopts)));
        }
        const out = zlib.inflateSync(input, opts);
        if (out.byteLength > maxBytes) return statusResult(6, null);
        return statusResult(0, new Uint8Array(out));
      }
      if (meta.format === "deflate-raw") {
        if (!meta.decompress) {
          const zopts = level === null ? undefined : { level };
          return statusResult(0, new Uint8Array(zlib.deflateRawSync(input, zopts)));
        }
        const out = zlib.inflateRawSync(input, opts);
        if (out.byteLength > maxBytes) return statusResult(6, null);
        return statusResult(0, new Uint8Array(out));
      }
      if (meta.format === "brotli") {
        if (typeof zlib.brotliCompressSync !== "function" || typeof zlib.brotliDecompressSync !== "function") {
          return statusResult(7, null);
        }
        if (!meta.decompress) {
          const bopts = level === null || zlib.constants?.BROTLI_PARAM_QUALITY === undefined
            ? undefined
            : { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: level } };
          return statusResult(0, new Uint8Array(zlib.brotliCompressSync(input, bopts)));
        }
        const out = zlib.brotliDecompressSync(input, opts);
        if (out.byteLength > maxBytes) return statusResult(6, null);
        return statusResult(0, new Uint8Array(out));
      }
      if (meta.format === "zstd") {
        if (typeof zlib.zstdCompressSync !== "function" || typeof zlib.zstdDecompressSync !== "function") {
          return statusResult(7, null);
        }
        if (!meta.decompress) {
          const params = {};
          if (zlib.constants?.ZSTD_c_checksumFlag !== undefined) params[zlib.constants.ZSTD_c_checksumFlag] = 1;
          if (level !== null && zlib.constants?.ZSTD_c_compressionLevel !== undefined) {
            params[zlib.constants.ZSTD_c_compressionLevel] = level;
          }
          const zopts = Object.keys(params).length > 0 ? { params } : undefined;
          return statusResult(0, new Uint8Array(zlib.zstdCompressSync(input, zopts)));
        }
        const out = zlib.zstdDecompressSync(input, opts);
        if (out.byteLength > maxBytes) return statusResult(6, null);
        return statusResult(0, new Uint8Array(out));
      }
      return statusResult(7, null);
    } catch (err) {
      return statusResult(mapErrStatus(meta.format, err), null);
    }
  }

  async function webDispatch(op, input, limitBig) {
    const meta = opMeta(op);
    if (!meta) return statusResult(7, null);
    const bad = validateInput(meta, input, limitBig);
    if (bad !== 0) return statusResult(bad, null);
    const parsedLevel = parseLevelParam(meta, limitBig);
    if (!parsedLevel.ok) return statusResult(parsedLevel.status, null);
    const level = parsedLevel.level;
    const maxBytes = meta.decompress
      ? Number(limitBig > BigInt(Number.MAX_SAFE_INTEGER) ? BigInt(Number.MAX_SAFE_INTEGER) : limitBig)
      : Infinity;
    if (typeof globalThis.__tkyCompressHost === "function") {
      const custom = await globalThis.__tkyCompressHost(Number(op), input, meta.decompress ? maxBytes : Number(limitBig));
      if (custom instanceof Uint8Array) return custom;
      return statusResult(9, null);
    }
    if (host.isNode && typeof process !== "undefined" && process.versions?.node && typeof process.getBuiltinModule === "function") {
      return nodeFallback(meta, input, maxBytes, level);
    }
    if (!meta.decompress && level !== null) return statusResult(7, null);
    const StreamCtor = meta.decompress ? globalThis.DecompressionStream : globalThis.CompressionStream;
    let stream;
    if (typeof StreamCtor === "function") {
      try {
        stream = new StreamCtor(meta.format);
      } catch (err) {
        if (isUnsupportedStreamErr(err)) return nodeFallback(meta, input, maxBytes, level);
        return statusResult(9, null);
      }
    } else {
      return nodeFallback(meta, input, maxBytes, level);
    }
    const writer = stream.writable.getWriter();
    const reader = stream.readable.getReader();
    let limitExceeded = false;
    let writeErr = null;
    const writeSliceBytes = 4096;
    const writeDone = (async () => {
      try {
        for (let off = 0; off < input.byteLength; off += writeSliceBytes) {
          if (limitExceeded) return;
          const end = Math.min(input.byteLength, off + writeSliceBytes);
          await writer.write(input.subarray(off, end));
        }
        if (!limitExceeded) await writer.close();
      } catch (err) {
        if (!limitExceeded) writeErr = err;
      }
    })();
    const chunks = [];
    let total = 0;
    try {
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        const chunk = value instanceof Uint8Array ? value : new Uint8Array(value);
        total += chunk.byteLength;
        if (meta.decompress && total > maxBytes) {
          limitExceeded = true;
          writer.abort("decompression output limit exceeded").catch(() => {});
          reader.cancel("decompression output limit exceeded").catch(() => {});
          return statusResult(6, null);
        }
        chunks.push(chunk);
      }
      await writeDone;
      if (writeErr) return statusResult(mapErrStatus(meta.format, writeErr), null);
      return statusResult(0, concatChunks(chunks, total));
    } catch (err) {
      if (limitExceeded) return statusResult(6, null);
      await writeDone;
      return statusResult(mapErrStatus(meta.format, err), null);
    }
  }

  return {
    dispatch: new WebAssembly.Suspending(async (_ctx, op, dataPtr, limitBig) => {
      const input = host.readByteArray(dataPtr);
      const result = await webDispatch(op, input, limitBig);
      return host.allocByteArray(result);
    }),
  };
}
