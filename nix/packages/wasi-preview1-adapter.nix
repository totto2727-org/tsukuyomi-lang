# Bytecode Alliance Wasmtime v52.0.1 WASI preview1 -> preview2 Command adapter.
# Used by `wasm-tools component new --adapt wasi_snapshot_preview1=...` to wrap
# pure LLVM Wasm32 Command modules into WASI 0.2 Components without Binaryen.
{ fetchurl }:
fetchurl {
  name = "wasi_snapshot_preview1.command.wasm";
  url = "https://github.com/bytecodealliance/wasmtime/releases/download/v52.0.1/wasi_snapshot_preview1.command.wasm";
  hash = "sha256-5M50FXsk2M/uHBEL9D+ksDbGFIN5b3/mMR1CvYGBKKY=";
}
