# `std/ui_web`

Web DOM, 1-pass SSR HTML document rendering, strict-CSP headers, theme scripts, URL formatting, and lazy Wasm island bridge.

## Key API

- Documents & CSP: `document`, `renderDocument`, `documentCsp`, `documentCacheControl`, `documentPrerenderRules`, `documentThemeScript`, `documentThemeCss`, `documentThemeCssFor`, `documentThemeColor`
- Head elements: `HeadElement`, `ScriptMode`, `PreloadKind`, `DocumentDirection`
- URL helpers: `UrlFormat` (`CleanUrl`, `HtmlUrl`, `SlashUrl`), `parseUrlFormat`, `pagePath`, `pageUrl`, `pagePrefix`, `validMountPrefix`

See [documents.md](https://github.com/totto2727-org/tsukuyomi-lang/blob/main/toolchain/std/ui_web/documents.md) and [islands.md](https://github.com/totto2727-org/tsukuyomi-lang/blob/main/toolchain/std/ui_web/islands.md) for details.
