# Host Contract for `@highlight` (`std/highlight`)

`std/highlight` dispatches across targets exclusively through `tky.pkg` with zero compiler hardcoding:

- **`native`**: `backend_native.tky` declares private `foreign rust pure` bindings to `libtky_treesitter_bridge.a` (`toolchain/std/bridges/tky-treesitter-bridge`). Each grammar is a separate archive member. `c/grammar_link.c` loads an anchor with `dlsym`, which is not a linker reference. A constant language argument that reaches `tky_treesitter_highlight` emits a strong reference to that anchor, so only those grammars are linked. Programs that do not reference `LayerLive` link zero Tree-sitter symbols. A dynamic language string does not pull a grammar.
- **`wasm-jspi`**: `backend_wasm_jspi.tky` declares `foreign wasm pure async "tky_highlight"` imports satisfied by `highlight_host.mjs`. The host module initializes `web-tree-sitter` lazily on first call and caches per-language `.wasm` grammars and queries. Configure via:
  - `globalThis.__tkyTreeSitterConfig`: `{ module?, initOptions?, languages?, loadLanguageWasm?, grammarUrls?, highlightQueries? }`.
  - `globalThis.__tkyHighlightHost(language, source)` and `globalThis.__tkyHighlightLanguages()` for custom hosts or tests.
- **`wasm-cm`**: `highlight.wit` defines the `tsukuyomi:highlight/highlighter@0.1.0` host contract. Without a plugged component, `backend_wasm_cm.tky` returns a structured `HostUnavailable` result so callers fall back cleanly to plain escaped text and `cmd/tky_wasm` keeps its 17-import WASI 0.2 surface.

## JSON Response Envelope

Successful highlight response:

```json
{"ok":true,"language":"rust","spans":[{"start":0,"end":2,"scope":"keyword"}]}
```

Error response:

```json
{"ok":false,"kind":"unsupported_language","message":"unsupported highlight language: unknown"}
```
