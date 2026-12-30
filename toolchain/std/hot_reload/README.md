# `std/hot_reload`

Host-boundary development hot reload for native guest shared libraries (`.dylib`/`.so` via `tky build --emit-shared`) and Web Wasm modules (`/__tky_hmr`).

The host retains `tky_rt`, OS handles, and `Schema`-validated state, folding active `@scope` cleanups in strict LIFO order before swapping guest modules.

## Key API

- Types: `NativeGuestModule`, `NativeHotReloadHost`
- Lifecycle: `openGuestModule`, `closeGuestModule`, `initNativeHost`, `registerHostScopeCleanup`, `swapToModule`
- Calls & diagnostics: `renderCurrentGuest`, `callGuestCustom2`, `liveAllocations`
