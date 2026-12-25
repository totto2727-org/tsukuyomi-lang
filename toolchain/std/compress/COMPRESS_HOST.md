# `std/compress` Host Delegation (`tky.pkg` Target Dispatch)

`std/compress` delegates codec operations through target-scoped files declared in `toolchain/std/compress/tky.pkg`:

- **`native`**: `backend_native.tky` calls `foreign c pure "tky_compress_dispatch"` backed by `libtky_compress_bridge.a` (`crates/tky-compress-bridge`).
- **`wasm-jspi`**: `backend_wasm_jspi.tky` calls `foreign wasm pure async "tky_compress" "dispatch"` implemented in `compress_host.mjs` using Web `CompressionStream`/`DecompressionStream` with `node:zlib` fallback for `brotli`/`zstd` (and optional `globalThis.__tkyCompressHost` override).
- **`wasm-cm`**: `backend_wasm_cm.tky` imports `tsukuyomi:compress/codec@0.1.0` declared in `compress.wit` and links `compress.component.wasm` via `wac plug` with SHA-256 verification against `manifest.sha256`.

Status codes: `0=Ok`, `1=UnexpectedEof`, `2=InvalidMagic`, `3=InvalidHeader`, `4=ChecksumMismatch`, `5=LengthMismatch`, `6=LimitExceeded`, `7=UnsupportedAlgorithm`, `8=CorruptStream`, `9=BackendFailure`.
