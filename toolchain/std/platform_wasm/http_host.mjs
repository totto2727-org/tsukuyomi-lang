export function createJsHost(host) {
  async function performWasmHttpFetch(ctx, rawReq) {
    const reqPrefix = "__TKY_WASM_HTTP_FETCH_V1__:";
    const okPrefix = "__TKY_WASM_HTTP_OK_V1__:";
    const errPrefix = "__TKY_WASM_HTTP_ERR_V1__:";
    const encodeErr = (code, msg) => `${errPrefix}${code}:${String(msg)}`;
    const bytes = host.utf8Enc.encode(rawReq);
    let pos = host.utf8Enc.encode(reqPrefix).length;
    const readInt = () => {
      let colon = -1;
      for (let i = pos; i < bytes.length; i++) {
        if (bytes[i] === 58) {
          colon = i;
          break;
        }
      }
      if (colon < 0) throw new Error("malformed HTTP request frame");
      const num = Number(host.utf8Dec.decode(bytes.subarray(pos, colon)));
      pos = colon + 1;
      return num;
    };
    const readStr = () => {
      const n = readInt();
      if (!Number.isFinite(n) || n < 0 || pos + n > bytes.length) {
        throw new Error("malformed HTTP request string length");
      }
      const out = host.utf8Dec.decode(bytes.subarray(pos, pos + n));
      pos += n;
      return out;
    };
    let method = "GET";
    let url = "";
    let body = "";
    let followRedirects = true;
    let timeoutMs = 0;
    const headers = {};
    try {
      method = readStr() || "GET";
      url = readStr();
      body = readStr();
      const hcount = readInt();
      for (let i = 0; i < hcount; i++) {
        const k = readStr();
        const v = readStr();
        if (k) headers[k] = v;
      }
      if (pos < bytes.length) {
        followRedirects = readInt() !== 0;
        if (pos < bytes.length) {
          const parsedTimeout = readInt();
          if (Number.isFinite(parsedTimeout) && parsedTimeout > 0) {
            timeoutMs = Math.floor(parsedTimeout);
          }
        }
      }
    } catch (err) {
      return encodeErr(5, err?.message ?? String(err));
    }
    if (!url.startsWith("http://") && !url.startsWith("https://")) {
      return encodeErr(3, `invalid HTTP URL: ${url}`);
    }
    if (typeof globalThis.fetch !== "function") {
      return encodeErr(4, "globalThis.fetch is not available in this host");
    }
    const maxBodyBytes = 16 * 1024 * 1024;
    const maxHeadersBytes = 1 * 1024 * 1024;
    const controller = new AbortController();
    const unsub = host.onFiberCancel(ctx, () => controller.abort());
    const timer = timeoutMs > 0
      ? setTimeout(() => {
        const err = new Error("HTTP request timed out");
        err.name = "TimeoutError";
        controller.abort(err);
      }, timeoutMs)
      : null;
    try {
      const upperMethod = method.toUpperCase();
      const init = {
        method: upperMethod,
        headers,
        signal: controller.signal,
        redirect: followRedirects ? "follow" : "manual",
      };
      if (upperMethod !== "GET" && upperMethod !== "HEAD" && body.length > 0) {
        init.body = body;
      }
      const resp = await globalThis.fetch(url, init);
      if (!followRedirects && resp.type === "opaqueredirect") {
        await resp.body?.cancel?.().catch(() => {});
        return encodeErr(5, "HTTP redirect is not allowed");
      }
      if (!followRedirects && resp.status >= 300 && resp.status < 400) {
        await resp.body?.cancel?.().catch(() => {});
        return `${okPrefix}${resp.status}:0:0:`;
      }
      const reader = resp.body?.getReader();
      const decoder = new TextDecoder();
      let respBody = "";
      let received = 0;
      let decodedBytes = 0;
      if (reader) {
        try {
          for (;;) {
            const { done, value } = await reader.read();
            if (done) break;
            received += value.byteLength;
            if (received > maxBodyBytes) {
              controller.abort();
              await reader.cancel();
              return encodeErr(4, "response body too large");
            }
            const piece = decoder.decode(value, { stream: true });
            decodedBytes += host.utf8Enc.encode(piece).length;
            if (decodedBytes > maxBodyBytes) {
              controller.abort();
              await reader.cancel();
              return encodeErr(4, "response body too large");
            }
            respBody += piece;
          }
          const tail = decoder.decode();
          decodedBytes += host.utf8Enc.encode(tail).length;
          if (decodedBytes > maxBodyBytes) {
            return encodeErr(4, "response body too large");
          }
          respBody += tail;
        } finally {
          reader.releaseLock();
        }
      }
      const bodyBytesLen = host.utf8Enc.encode(respBody).length;
      if (bodyBytesLen > maxBodyBytes) {
        return encodeErr(4, "response body too large");
      }
      const hdrEntries = [];
      let hdrBytes = 0;
      resp.headers.forEach((v, k) => {
        const lk = String(k).toLowerCase();
        const sv = String(v);
        const lkLen = host.utf8Enc.encode(lk).length;
        const svLen = host.utf8Enc.encode(sv).length;
        const entry = `${lkLen}:${lk}${svLen}:${sv}`;
        hdrBytes += host.utf8Enc.encode(entry).length;
        if (hdrBytes <= maxHeadersBytes) {
          hdrEntries.push(entry);
        }
      });
      if (hdrBytes > maxHeadersBytes) {
        return encodeErr(4, "response headers too large");
      }
      return `${okPrefix}${resp.status}:${bodyBytesLen}:${respBody}${hdrEntries.length}:${hdrEntries.join("")}`;
    } catch (err) {
      const msg = err?.message ?? String(err);
      const isTimeout = err?.name === "AbortError" || err?.name === "TimeoutError";
      return encodeErr(isTimeout ? 2 : 1, msg);
    } finally {
      if (timer !== null) clearTimeout(timer);
      unsub();
    }
  }

  return {
    fetch: new WebAssembly.Suspending(async (ctx, reqPtr) => {
      const rawReq = host.readString(reqPtr);
      const respWire = await performWasmHttpFetch(ctx, rawReq);
      return host.allocString(respWire);
    }),
  };
}
