# Tsukuyomi Documentation Site

The [site entry point](../../toolchain/cmd/docs_site/main.tky) exports one bilingual HTTP router (`en` at `/` and `ja` at `/ja/`) as a static multi-page site plus `/404.html`.
The [composition layer](../../toolchain/cmd/docs_site/ssg.tky) enforces 1:1 EN/JA slug parity, builds the multi-level sidebar, generates the dedicated landing page (`/` and `/ja/`), and emits a unified `/search-index.json` covering guides and `/api/` symbols.
The same router mounts the [highlighted API reference](../../toolchain/compiler/docgen/highlight_md.tky) and serves the Wasm search island and theme assets.

## Usage

Run the following command from the repository root. The flake supplies the compiler, runtime, Node.js, and Effect.

```sh
nix run .#docs-build
```

The build replaces `docs/site/_site` and runs:

1. `tky build --target web --emit-js docs/site/search` — builds the `< 100 KiB` gzipped Wasm search island.
2. `tky run cmd/docs_site -- ../docs/site` — exports 46 EN pages, 46 JA pages, `404.html`, unified `search-index.json`, Build Output v1, and `/api/`.
3. `tky run cmd/docs_site -- --check-snippets ../docs/site` — extracts and verifies all `tky`, `tky,compile_fail`, `tky.pkg`, and `tky.mod` code blocks across EN docs, JA docs, and root `README.md`.
4. `node docs/site/search/verify.mjs` — verifies Wasm search island bindings, gzip size (`< 100 KiB`), and zero Perceus leaks.
5. `node docs/site/verify_docs_site.mjs` — verifies EN/JA parity, `404.html`, internal links/anchors, CSP, `_headers`, unified search index, `/api/` traits/impls/exports/SVG, and retired-spec guards.

To verify code snippets independently inside `nix develop`:

```sh
cd toolchain && TKY_STD_DIR="$PWD/std" tky run cmd/docs_site -- --check-snippets ../docs/site
```

To regenerate only the API reference:

```sh
nix run .#docs-api
```

## Content Structure & Frontmatter

Pages live symmetrically under `content/en/` and `content/ja/` (exact 1:1 slug parity enforced at build time):

```yaml
---
title: "Page Title"
description: "Short summary for meta tags and search."
section: "Language Guide"
sectionOrder: 2
group: "Effects & Error Handling"
groupOrder: 4
order: 2
slug: "language/capabilities-and-layers"
---
```

Use nested `<details>` subgroups via `group` and `groupOrder` (leave `group: ""` for ungrouped sections such as Getting Started or Reference).

Code block verification annotations:

- ```` ```tky ```` — must pass `tky check --no-fmt`
- ```` ```tky,compile_fail ```` — must fail `tky check --no-fmt`
- ```` ```tky,ignore ```` — syntax-highlighted only (fragments/signatures)
- ```` ```tky.pkg ```` / ```` ```tky.mod ```` — validated via `compiler/pkg` parsers

## URL format and API mount

The site reads `TKY_DOC_URL_FORMAT` (`clean`, `html`, `slash`; default `clean`) and `TKY_DOC_PREFIX` (default `/api`) once for both subrouters.

| Format | Guide link | Output path |
| --- | --- | --- |
| `clean` | `/language/syntax` | `language/syntax.html` |
| `html` | `/language/syntax.html` | `language/syntax.html` |
| `slash` | `/language/syntax/` | `language/syntax/index.html` |

`404.html` always uses root-absolute `/assets/...` paths so Cloudflare Workers `notFoundHandling: "404-page"` renders cleanly at any missing URL depth.

## Deploy

Configured for Cloudflare Workers Static Assets via Build Output Specification v1 (`docs/site/.cloudflare/output/v1/`, emitted by `toolchain/cmd/docs_site`):

- Worker name: `tsukuyomi-docs`
- Custom domain: `https://tsukuyomi.totto2727.dev`
- Fallback `workers.dev` URL: `https://tsukuyomi-docs.totto2727.workers.dev`
- Static assets directory: `./_site` copied into `.cloudflare/output/v1/workers/default/assets/` (`notFoundHandling: "404-page"`)

Validate without publishing:

```sh
nix run .#docs-deploy -- --dry-run
```

Publish after authenticating with `cf auth login`:

```sh
nix run .#docs-deploy
```

Generated build and deploy directories (`_site/`, `_build/`, `dist/`, `.cloudflare/`) are ignored by Git and must not be committed.
