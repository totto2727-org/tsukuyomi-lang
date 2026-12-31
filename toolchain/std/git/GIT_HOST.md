# Host Contract for `@git` (`std/git`)

`std/git` dispatches across targets exclusively through `tky.pkg` with zero compiler hardcoding:

- **`native`**: `backend_native.tky` declares a private `foreign rust "tky_git_dispatch_bin"` binding (`with { Ffi, Fs }`, exposed under `LayerLive : Git with { Ffi, Fs }`) to `libtky_git_bridge.a` (`toolchain/std/bridges/tky-git-bridge`), using a length-delimited binary protocol over `MutableBuffer` (zero `Array Int` round-trips, NUL-safe binary blobs). Programs that do not reference `LayerLive` link zero `gix` or `tky_git_*` symbols.
- **`wasm-jspi`**: `backend_wasm_jspi.tky` declares `foreign wasm pure async "tky_git" "dispatch"` imports satisfied by `git_host.mjs`. Provide `globalThis.__tkyGitHost(request)` (or use `layerJsHost` in `.tky` / JS) to handle operations; when absent, calls fail closed with `GitError.HostUnavailable`.
- **`wasm-cm`**: `git.wit` defines the `tsukuyomi:git/vcs@0.1.0` host contract. Without a plugged component, `backend_wasm_cm.tky` returns `GitError.HostUnavailable` with zero imports so `cmd/tky_wasm` keeps its minimal WASI 0.2 surface.

## Native Binary ABI

- `tky_git_dispatch_bin(req_ptr, req_len, out_ptr, out_len)` — writes into a thread-local buffer (copied synchronously by `tky_mut_buf_from_raw`).
- `tky_git_dispatch_alloc(req_ptr, req_len, out_ptr, out_len)` + `tky_git_free(ptr, len)` — heap-allocated buffer API for direct C callers.
- `tky_git_tls_clear()` — releases cached TLS response memory.

## JSON Envelope (`wasm-jspi` / `LayerJsHost`)

Success: `{"ok":true,"value":...}` (for `readBlob`, `"dataBase64"` carries raw bytes; `"data"` is accepted as a UTF-8 fallback).
Error: `{"ok":false,"kind":"not_a_repository|invalid_ref|object_not_found|dirty_worktree|conflict|io|transport|unsupported|host_unavailable","message":"..."}`.
