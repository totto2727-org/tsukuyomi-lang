# HTML documents

Use `document` to describe a page and `renderDocument` to serialize it into one output buffer. The same API works inside an HTTP handler and inside a static exporter. The caller supplies the body and same-origin asset URLs.

```tky
fn guidePage : @ui.TemplatePlan -> String
fn guidePage plan =
  let head = @array.fromList [
    @ui_web.DocumentCsp (@ui_web.documentCsp true),
    @ui_web.DocumentDescription "Getting started",
    @ui_web.DocumentPreload @ui_web.PreloadFont "/assets/guide.woff2",
    @ui_web.DocumentStylesheet "/assets/guide.css",
    @ui_web.DocumentScript @ui_web.ScriptModule "/islands/boot.mjs"
  ]
  @ui_web.renderDocument (@ui_web.document "en" "Guide" "/theme.js" "/theme.css" head (@ui_web.TemplateBody plan))
```

The serializer escapes attributes and metadata, emits policies before resources, and loads the theme script synchronously before CSS. Use `TemplateBody` with external styles, `StyledTemplateBody` when inline styles are permitted, or `NodeBody` for a UI node. Reserve `TrustedBody` and `TrustedHtml` for HTML that the caller has already escaped.

## SPA, SSR and SSG

All three modes use `std/ui_web` for the HTML document, theme assets, CSP and cache policy. The host chooses the body and the delivery method.

- **SPA**. `tky package --target web` uses [the app bundler](../../compiler/app_cli/web_bundler.tky) to write one HTML page and a web manifest. The external scripts load the Wasm application into `#tky-app`. The default policy permits Wasm compilation. The theme script runs before the theme and application stylesheets. The default application stylesheet uses `--bg` and `--fg`.
- **SSR and SSG**. [Cloudflare handlers](../cloudflare/http.tky) render a page for a request or return a static response. [Docgen](../../compiler/docgen/routes.md) exports one page per route and can activate islands on those pages. A future static exporter could use `std/http_server` route definitions with the same document API.

Deploy the SPA bundle with its `_headers` file. On other hosts, apply the same rules to the response headers. Revalidate the entry page and manifest on each request. Cache the fingerprinted scripts, stylesheets, Wasm files, icons and other assets for one year.

## Theme and delivery

Serve `documentThemeScript ()` and `documentThemeCssFor lightTokens darkTokens` at the two theme URLs. The convenience function `documentThemeCss ()` uses the default UI token sets. The script reads `tky-theme` before the body is parsed. A saved light or dark preference wins over the system setting. Missing, invalid or inaccessible storage leaves the choice to the system. The token stylesheet supplies the background and opts into same-origin view transitions.

The stylesheet assigns the `tky-document` transition type to same-origin navigation. Browsers that support transition types keep the outgoing snapshot until the incoming document is ready, then show the new snapshot without a crossfade or geometry animation. This prevents a gap where only the page background is visible. In-page `document.startViewTransition()` calls keep their own animations unless they opt into `tky-document`. The reduced-motion rule still applies to all transitions.

Use `documentCsp true` for Wasm clients and `documentCsp false` for script-only clients. Pass `true` to `documentCacheControl` only for fingerprinted assets. To opt into prerendering, serve `documentPrerenderRules ()` as `application/speculationrules+json` and reference its URL from the `Speculation-Rules` response header.

## Page addresses

Pass one `UrlFormat` to the link generator and the writer. For a logical slug such as `guide/install`, `pageUrl` returns a site-relative link, `pagePath` returns the output file, and `pagePrefix` returns the relative path back to the site root. Logical slugs omit the extension, query and fragment. Append fragments after generating the URL.

| Format | Link | Output file | Prefix |
| --- | --- | --- | --- |
| `CleanUrl` | `guide/install` | `guide/install.html` | `../` |
| `HtmlUrl` | `guide/install.html` | `guide/install.html` | `../` |
| `SlashUrl` | `guide/install/` | `guide/install/index.html` | `../../` |

The slug `index` always maps to `index.html`. A host can enumerate routes and use these functions without a filesystem dependency. See the [docgen route group](../../compiler/docgen/routes.md) for a mounted reference and [Web islands](islands.md) for client activation.
