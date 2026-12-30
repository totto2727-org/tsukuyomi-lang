# `std/ui_web`

Web DOM, 1-pass SSR HTML document rendering, strict-CSP headers, theme scripts, URL formatting, and lazy Wasm island bridge.

## Key API

- Documents & CSP: `document`, `renderDocument`, `documentCsp`, `documentCacheControl`, `documentPrerenderRules`, `documentThemeScript`, `documentThemeCss`, `documentThemeCssFor`, `documentThemeColor`
- Head elements: `HeadElement`, `ScriptMode`, `PreloadKind`, `DocumentDirection`
- URL helpers: `UrlFormat` (`CleanUrl`, `HtmlUrl`, `SlashUrl`), `parseUrlFormat`, `pagePath`, `pageUrl`, `pagePrefix`, `validMountPrefix`

See [documents.md](documents.md) and [islands.md](islands.md) for details.
