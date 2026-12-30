# `@git` (`std/git`)

Local Git repository inspection and staging backed by pure-Rust `gix` (`gitoxide`, `MIT OR Apache-2.0`) on `native`, with target-scoped `tky.pkg` delegation across `native`, `wasm-jspi`, and `wasm-cm` and zero compiler hardcoding.

## Guarantees

- Pure Rust `gix` only (`default-features = false`, `zlib-rs` + pure-Rust SHA-1/SHA-256). No `libgit2`, `OpenSSL`, `libcurl`, `libssh2`, or spawned `git` CLI processes.
- Stateless `Repo { gitDir, workDir, isBare }` records — no raw C/Rust handles cross the `.tky` boundary.
- 0-byte selective linking: binaries not referencing `LayerLive` link zero `tky_git_*` / `gix` symbols.
- Fail-closed `Unsupported` for network (`lsRemote`, `fetch`, `clone`) and unimplemented porcelain (`push`, `rebase`, `merge`, `stash`).

## Layers

- `LayerLive`: target backend (`libtky_git_bridge.a` on `native`, `git_host.mjs` on `wasm-jspi`, `HostUnavailable` fallback matching `git.wit` on `wasm-cm`).
- `LayerMemory` / `LayerMemoryShared`: pure `.tky` in-memory `Git` implementation with zero foreign imports.
- `LayerJsHost` / `layerJsHost`: explicit JSON host adapter injection.

See [GIT_HOST.md](https://github.com/totto2727-org/tsukuyomi-lang/blob/main/toolchain/std/git/GIT_HOST.md) and [git.wit](https://github.com/totto2727-org/tsukuyomi-lang/blob/main/toolchain/std/git/git.wit).
