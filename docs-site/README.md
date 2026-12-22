# Tsukuyomi Documentation Site

Static documentation site built with pure Tsukuyomi (`docs-site/*.tky`) and `tky doc --html`.

## Usage

From the repository root (with prebuilt `_build/bin/tky` and native runtime artifacts available):

```sh
vp run docs:build
```

The build replaces `docs-site/_site`. It generates 13 guides and the standard library API reference under `api/`.
It also compiles the [search island](search/main.tky), checks its Node bindings and gzip size, and verifies the generated links.

Serve the output at the site root with clean HTML routes. For example, `/getting-started` resolves to `getting-started.html`.
Keep `_headers` with the site. Only the content-addressed files under `assets/` and `api/assets/` receive immutable cache headers.
The guide uses `{theme,docs}.<hash>.{css,js}`. The API uses `{theme,doc}.<hash>.{css,js}`.

The browser loads `/islands/boot.mjs` on each page. Focus the search input to load `search.mjs` and `search.wasm`.
Both search forms use the same ranking function. The JavaScript fallback also works while Wasm loads.
Serve Wasm with the `application/wasm` MIME type. The CSP permits Wasm compilation with `'wasm-unsafe-eval'`.

To regenerate only the API reference:

```sh
vp run docs:api
```

## API

See the [island bridge](../std/ui_web/islands.md) for the browser hooks and context format.

## Deploy

Configured for Cloudflare Workers Static Assets in `docs-site/wrangler.jsonc`:

- Worker name: `tsukuyomi-docs`
- Custom domain: `https://tsukuyomi.totto2727.dev`
- Fallback `workers.dev` URL: `https://tsukuyomi-docs.totto2727.workers.dev`
- Static assets directory: `./_site` (`not_found_handling: "404-page"`)

Deploy with Wrangler OAuth authentication:

```sh
vp run docs:deploy
```

Generated build and deploy directories (`_site/`, `_build/`, `dist/`, `.wrangler/`) are ignored by Git and must not be committed.
