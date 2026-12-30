# `std/compress`

Target-scoped compression and decompression (`CompressBackend` capability): native Rust (`flate2`/`zlib-rs`, `zstd`, `brotli`), `wasm-jspi` (`CompressionStream` / `node:zlib`), and `wasm-cm` (`compress.wit` component plug).

## Key API

- Types & capability: `Algorithm`, `CompressBackend`, `RealCompressLayer`
- Metadata: `algorithmName`, `algorithmFromName`, `minLevel`, `maxLevel`, `defaultLevel`, `isValidLevel`
- Operations: `compressOp`, `decompressOp`

See [COMPRESS_HOST.md](https://github.com/totto2727-org/tsukuyomi-lang/blob/main/toolchain/std/compress/COMPRESS_HOST.md) for host bridge details.
