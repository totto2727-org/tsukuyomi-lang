# `@highlight` (`std/highlight`)

Stateless multi-language syntax highlighting backed by Tree-sitter with typed UTF-8 byte spans, pure XSS-safe HTML rendering, UI line-span splitting, and target-scoped dispatch via `tky.pkg`.

## Public API

- `Span { start : Int, end : Int, scope : String }` — UTF-8 byte offsets `[start, end)`.
- `Error` — `UnsupportedLanguage | HostUnavailable | InvalidInput | ParseFailed`.
- `StyledSegment { text : String, scope : Option String }`.
- `LineSpan { line : Int, startCol : Int, endCol : Int, scope : String }`.
- `capability SyntaxHighlighter` — `highlight : String -> String -> Result (Array Span) Error ! Never`, `languages : Unit -> Array String ! Never`.
- `LayerLive` — target backend (`tky-treesitter-bridge` on native, `web-tree-sitter` on `wasm-jspi`, `HostUnavailable` stub matching `highlight.wit` on `wasm-cm`).
- `LayerMemory` — pure `.tky` deterministic test highlighter (zero foreign imports).
- `LayerPlain` — pure `.tky` no-op fallback returning empty spans.
- Helpers: `normalizeLanguage`, `highlight`, `highlightSafe`, `languages`, `escapeHtml`, `sanitizeScopeClass`, `renderSpansHtml`, `renderHtml`, `renderCodeBlockHtml`, `toSegments`, `toLineSpans`.

## Target Dispatch

See [HIGHLIGHT_HOST.md](https://github.com/totto2727-org/tsukuyomi-lang/blob/main/toolchain/std/highlight/HIGHLIGHT_HOST.md) and [highlight.wit](https://github.com/totto2727-org/tsukuyomi-lang/blob/main/toolchain/std/highlight/highlight.wit).
