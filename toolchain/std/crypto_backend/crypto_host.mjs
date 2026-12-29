export function createJsHost(host) {
  function dispatchNode(op, a, b, c, n) {
    const crypto = process.getBuiltinModule("crypto");
    const { Buffer } = process.getBuiltinModule("buffer");
    switch (op) {
      case 1n:
      case 2n:
      case 10n:
      case 11n:
        return crypto
          .createHash({ 1: "sha256", 2: "sha512", 10: "md5", 11: "sha1" }[op])
          .update(a)
          .digest();
      case 3n:
      case 4n:
        return crypto
          .createHmac(op === 3n ? "sha256" : "sha512", a)
          .update(b)
          .digest();
      case 5n:
        return [Number(a.length === b.length && crypto.timingSafeEqual(a, b))];
      case 6n:
      case 7n: {
        if (a.length !== 32) {
          if (op === 6n) return [];
          throw new Error("Invalid Ed25519 seed");
        }
        // RFC 8410 PKCS#8 wrapper around the raw Ed25519 seed.
        const der = Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), a]);
        try {
          const key = crypto.createPrivateKey({ key: der, format: "der", type: "pkcs8" });
          if (op === 7n) return crypto.sign(null, b, key);
          return Buffer.from(crypto.createPublicKey(key).export({ format: "jwk" }).x, "base64url");
        } finally {
          der.fill(0);
        }
      }
      case 8n: {
        if (a.length !== 32 || c.length !== 64) return [0];
        const key = crypto.createPublicKey({
          format: "jwk",
          key: { kty: "OKP", crv: "Ed25519", x: Buffer.from(a).toString("base64url") },
        });
        return [Number(crypto.verify(null, b, key, c))];
      }
      case 9n: {
        if (n <= 0n || n > 8160n) return [];
        const { createRequire } = process.getBuiltinModule("module");
        const base = host.isDirectRun
          ? (process.env.TKY_EFFECT_ENTRY ?? process.getBuiltinModule("path").resolve("tky.mjs"))
          : host.metaUrl;
        const load = createRequire(base);
        try {
          const { expand } = load("@noble/hashes/hkdf.js");
          const { sha256 } = load("@noble/hashes/sha2.js");
          return expand(sha256, a, b, Number(n));
        } catch (error) {
          throw new Error("HKDF-Expand requires @noble/hashes 2.0.1", { cause: error });
        }
      }
      case 12n: {
        if (a.length !== 32 || n < 0n || n > 0xffffffffn) return [];
        const iv = Buffer.alloc(16);
        iv.writeUInt32LE(Number(n));
        const cipher = crypto.createCipheriv("chacha20", a, iv);
        return Buffer.concat([cipher.update(Buffer.alloc(64)), cipher.final()]);
      }
      case 13n:
      case 14n: {
        try {
          const key =
            op === 13n
              ? crypto.createPrivateKey({ key: a, format: "der", type: "pkcs8" })
              : crypto.createPublicKey({ key: a, format: "der", type: "spki" });
          if (
            key.asymmetricKeyType !== "rsa" ||
            key.asymmetricKeyDetails.modulusLength < 2048 ||
            key.asymmetricKeyDetails.modulusLength > 8192
          ) {
            return [];
          }
          const options = { key, padding: crypto.constants.RSA_PKCS1_PADDING };
          if (op === 13n) return crypto.sign("sha256", b, options);
          return [Number(crypto.verify("sha256", b, options, c))];
        } catch {
          return [];
        }
      }
      default:
        throw new Error("Unsupported crypto operation");
    }
  }

  function output(result) {
    const arr = host.allocByteArray(result);
    if (typeof result.fill === "function") result.fill(0);
    return arr;
  }

  async function webDispatch(op, a, b, c) {
    const subtle = globalThis.crypto?.subtle;
    if (!subtle) throw new Error("WebCrypto requires a secure context");
    switch (op) {
      case 1n:
      case 2n:
      case 11n:
        return new Uint8Array(
          await subtle.digest({ 1: "SHA-256", 2: "SHA-512", 11: "SHA-1" }[op], a),
        );
      case 3n:
      case 4n: {
        const alg = { name: "HMAC", hash: op === 3n ? "SHA-256" : "SHA-512" };
        const key = await subtle.importKey("raw", a, alg, false, ["sign"]);
        return new Uint8Array(await subtle.sign("HMAC", key, b));
      }
      case 6n:
      case 7n: {
        if (a.length !== 32) throw new Error("Invalid Ed25519 seed");
        const der = new Uint8Array(48);
        der.set([48, 46, 2, 1, 0, 48, 5, 6, 3, 43, 101, 112, 4, 34, 4, 32]);
        der.set(a, 16);
        try {
          const key = await subtle.importKey("pkcs8", der, "Ed25519", op === 6n, ["sign"]);
          if (op === 7n) return new Uint8Array(await subtle.sign("Ed25519", key, b));
          const { x } = await subtle.exportKey("jwk", key);
          return Uint8Array.from(atob(x.replaceAll("-", "+").replaceAll("_", "/")), (ch) =>
            ch.charCodeAt(0),
          );
        } finally {
          der.fill(0);
        }
      }
      case 8n: {
        if (a.length !== 32 || c.length !== 64) return [0];
        const key = await subtle.importKey("raw", a, "Ed25519", false, ["verify"]);
        return [Number(await subtle.verify("Ed25519", key, c, b))];
      }
      case 13n:
      case 14n: {
        const alg = { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" };
        const sign = op === 13n;
        const key = await subtle.importKey(sign ? "pkcs8" : "spki", a, alg, false, [
          sign ? "sign" : "verify",
        ]);
        if (key.algorithm.modulusLength < 2048 || key.algorithm.modulusLength > 8192) return [];
        if (sign) return new Uint8Array(await subtle.sign(alg, key, b));
        return [Number(await subtle.verify(alg, key, c, b))];
      }
      case 9n:
        return [];
      default:
        throw new Error("Unsupported WebCrypto operation " + op);
    }
  }

  if (host.isNode) {
    return {
      dispatch(_ctx, op, ap, bp, cp, n) {
        const a = host.readByteArray(ap);
        const b = host.readByteArray(bp);
        const c = host.readByteArray(cp);
        try {
          return output(dispatchNode(op, a, b, c, n));
        } finally {
          a.fill(0);
          b.fill(0);
          c.fill(0);
        }
      },
    };
  }

  return {
    dispatch: new WebAssembly.Suspending(async (_ctx, op, ap, bp, cp, _n) => {
      const a = host.readByteArray(ap);
      const b = host.readByteArray(bp);
      const c = host.readByteArray(cp);
      let result;
      try {
        result = await webDispatch(op, a, b, c);
      } catch (err) {
        if (op !== 6n && op !== 9n && op !== 13n && op !== 14n) throw err;
        result = [];
      } finally {
        a.fill(0);
        b.fill(0);
        c.fill(0);
      }
      return output(result);
    }),
  };
}
