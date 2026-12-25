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
    } catch (err) {
      return encodeErr(5, err?.message ?? String(err));
    }
    if (!url.startsWith("http://") && !url.startsWith("https://")) {
      return encodeErr(3, `invalid HTTP URL: ${url}`);
    }
    if (typeof globalThis.fetch !== "function") {
      return encodeErr(4, "globalThis.fetch is not available in this host");
    }
    const controller = new AbortController();
    const unsub = host.onFiberCancel(ctx, () => controller.abort());
    try {
      const upperMethod = method.toUpperCase();
      const init = { method: upperMethod, headers, signal: controller.signal };
      if (upperMethod !== "GET" && upperMethod !== "HEAD" && body.length > 0) {
        init.body = body;
      }
      const resp = await globalThis.fetch(url, init);
      const reader = resp.body?.getReader();
      const decoder = new TextDecoder();
      let respBody = "";
      let received = 0;
      if (reader) {
        try {
          for (;;) {
            const { done, value } = await reader.read();
            if (done) break;
            received += value.byteLength;
            if (received > 16 * 1024 * 1024) {
              controller.abort();
              await reader.cancel();
              return encodeErr(4, "response body too large");
            }
            respBody += decoder.decode(value, { stream: true });
          }
          respBody += decoder.decode();
        } finally {
          reader.releaseLock();
        }
      }
      const bodyBytesLen = host.utf8Enc.encode(respBody).length;
      const hdrEntries = [];
      resp.headers.forEach((v, k) => {
        const lk = String(k).toLowerCase();
        const sv = String(v);
        hdrEntries.push(
          `${host.utf8Enc.encode(lk).length}:${lk}${host.utf8Enc.encode(sv).length}:${sv}`,
        );
      });
      return `${okPrefix}${resp.status}:${bodyBytesLen}:${respBody}${hdrEntries.length}:${hdrEntries.join("")}`;
    } catch (err) {
      const msg = err?.message ?? String(err);
      const isTimeout = err?.name === "AbortError" || err?.name === "TimeoutError";
      return encodeErr(isTimeout ? 2 : 1, msg);
    } finally {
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
