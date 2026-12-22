# Tsukuyomi Documentation Site

Static documentation site built with pure Tsukuyomi (`docs-site/*.tky`) and `tky doc --html`.

## Build & Verify

From the repository root (with prebuilt `_build/bin/tky` and native runtime artifacts available):

```sh
vp run docs:build
```

This command cleans `docs-site/_site`, renders the guide pages (`13` pages + `assets/docs.css`, `assets/docs.js`, `search-index.json`), generates the 3-column `std/` API reference (`docs-site/_site/api/`, using relative `TKY_STD_DIR=std` so no local filesystem paths leak into output), and runs `node docs-site/verify_docs_site.mjs`.

To regenerate only the API reference:

```sh
vp run docs:api
```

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
