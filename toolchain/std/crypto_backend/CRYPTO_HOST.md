# Wasm crypto hosts

`std/crypto_backend` owns its target-specific crypto backends through `tky.pkg`:

- `native`: `backend_native.tky` binds `tky_crypto_dispatch`, `tky_rt_file_content_sig`, and streaming `tky_crypto_sha256_file_bin` (backed by 64 KiB `aws-lc-rs` `tky_crypto_file_digest`) from `libtky_crypto_bridge.a`.
- `wasm-jspi`: `backend_wasm_jspi.tky` declares `foreign wasm pure async "tky_crypto" "dispatch"`, and `target wasm-jspi { js_host [...] }` attaches `crypto_host.mjs`.
- `wasm-cm`: `backend_wasm_cm.tky` provides pure Tsukuyomi SHA-256 (op 1), HMAC-SHA256 (op 3), timing-safe comparison (op 5), HKDF-SHA256 Expand (op 9), and ChaCha20 block (op 12) with zero external Wasm imports, preserving the WASI 0.2 17-import invariant. Unsupported ops fail closed via the statically linked `tky_crypto_unsupported_trap` runtime trap.

| Operation | Node (`wasm-jspi`) | Browser (`wasm-jspi`, WebCrypto) | `wasm-cm` |
| --- | --- | --- | --- |
| SHA-256 (1) | Node crypto | SubtleCrypto digest | Pure `.tky` |
| SHA-512 (2), SHA-1 (11) | Node crypto | SubtleCrypto digest | Trap (fail-closed) |
| HMAC-SHA256 (3) | Node crypto | SubtleCrypto sign | Pure `.tky` |
| HMAC-SHA512 (4) | Node crypto | SubtleCrypto sign | Trap (fail-closed) |
| Timing-safe compare (5) | Node crypto | Unsupported error | Pure `.tky` |
| Ed25519 (6, 7, 8) | Node crypto | SubtleCrypto Ed25519 | Trap (fail-closed) |
| HKDF-SHA256 Expand (9) | `@noble/hashes@2.0.1` | Empty (backend error) | Pure `.tky` |
| MD5 (10) | Node crypto | Unsupported error | Trap (fail-closed) |
| ChaCha20 (12) | Node crypto | Unsupported error | Pure `.tky` |
| RS256 (13, 14) | Node crypto | SubtleCrypto RSASSA-PKCS1-v1_5 | Trap (fail-closed) |

Run `tky test --no-sync std/crypto_backend` from `toolchain/` to verify both Node and WebCrypto JSPI paths against `crypto_host.mjs`.
