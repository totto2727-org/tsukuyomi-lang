# Tsukuyomi Documentation Site

The [site entry point](../../toolchain/cmd/docs_site/main.tky) exports one HTTP router as a static multi-page site.
The [guide collection](../../toolchain/cmd/docs_site/ssg.tky) supplies the Markdown pages, sidebar, adjacent links, and search metadata.
The same router mounts the [API reference](../../toolchain/compiler/docgen/routes.tky) and serves the search island and theme assets.

## Usage

Run the following command from the repository root. The flake supplies the compiler, runtime, Node.js and Effect.

```sh
nix run .#docs-build
```

The build replaces `docs/site/_site`. It generates 13 guides and places the standard library API reference under `api/`.
It also compiles the [search island](search/main.tky), checks its Node bindings and gzip size, and verifies the generated links.

Serve the output at the site root with clean HTML routes. For example, `/getting-started` resolves to `getting-started.html`.
Keep `_headers` with the site. Only the content-addressed files under `assets/` and `api/assets/` receive immutable cache headers.
The guide uses `{theme,docs}.<hash>.{css,js}`. The API uses `{theme,doc}.<hash>.{css,js}`.

Each guide needs a YAML header with `title`, `description`, `section`, `order`, and `slug`.
Set `order` to an integer. Match `slug` to the file path under `content/` without the `.md` extension.
Guide search uses titles, descriptions, sections, and headings.

The browser loads `/islands/boot.mjs` on each page. Focus the search input to load `search.mjs` and `search.wasm`.
Both search forms use the same ranking function. The JavaScript fallback also works while Wasm loads.
Serve Wasm with the `application/wasm` MIME type. The CSP permits Wasm compilation with `'wasm-unsafe-eval'`.

To regenerate only the API reference:

```sh
nix run .#docs-api
```

## URL format and API mount

The site reads `TKY_DOC_URL_FORMAT` and `TKY_DOC_PREFIX` once for both subrouters.
The defaults are `clean` and `/api`. The API mount must be a non-root path without a trailing slash.

| Format | Guide link | Output path |
| --- | --- | --- |
| `clean` | `/stdlib` | `stdlib.html` |
| `html` | `/stdlib.html` | `stdlib.html` |
| `slash` | `/stdlib/` | `stdlib/index.html` |

For example, build directory links and mount the API at `/reference/v1` with this command.

```sh
TKY_DOC_URL_FORMAT=slash TKY_DOC_PREFIX=/reference/v1 nix run .#docs-build
```

The verifier checks the generated files, navigation, Markdown links, search results and API backlinks.
Only the site composition layer imports the compiler package. The search island keeps a separate Wasm module.
The site accepts its directory as the first argument. Set `TKY_DOC_WORKSPACE` to the source workspace for API discovery and the island loader.
It defaults to the current directory.

The [docgen route group](../../toolchain/compiler/docgen/README.md) also serves individual documents and assets in memory.
Hosts can supply `@ui_web.UrlFormat` to `pageUrl`, `pagePath` and `pagePrefix` independently of the build command.

## Browser test

After `nix run .#docs-build`, enter `nix develop` and run these commands from the repository root.
The test uses a separate output directory so the fixture stays out of the deployment.

```sh
tky build --target web --emit-js docs/site/search/mirror
mkdir -p _build/browser/islands
cp docs/site/search/browser.html docs/site/search/browser.mjs _build/browser/
cp toolchain/std/ui_web/boot.mjs docs/site/search/_build/wasm/search.mjs docs/site/search/_build/wasm/search.wasm _build/browser/islands/
cp docs/site/search/mirror/_build/wasm/mirror.mjs docs/site/search/mirror/_build/wasm/mirror.wasm _build/browser/islands/
tky doc --serve --search-island --bind 127.0.0.1 --port 8080 --out _build/browser docs/site/search
```

Open <http://127.0.0.1:8080/browser.html>. The fixture shows `PASS` after the shared and separate Wasm instances release all allocations.

## API

See the [island bridge](../../toolchain/std/ui_web/islands.md) for the browser hooks and context format.

## Deploy

Configured for Cloudflare Workers Static Assets via Build Output Specification v1 (`docs/site/.cloudflare/output/v1/`, emitted by `toolchain/cmd/docs_site`):

- Worker name: `tsukuyomi-docs`
- Custom domain: `https://tsukuyomi.totto2727.dev`
- Fallback `workers.dev` URL: `https://tsukuyomi-docs.totto2727.workers.dev`
- Static assets directory: `./_site` copied into `.cloudflare/output/v1/workers/default/assets/` (`notFoundHandling: "404-page"`)

The deploy app builds `docs/site/.cloudflare/output/v1/` and runs the pinned `cf` CLI (`cf deploy --prebuilt`). Authenticate with `cf auth login` before publishing. To validate without publishing, run `nix run .#docs-deploy -- --dry-run`.

```sh
nix run .#docs-deploy
```

Generated build and deploy directories (`_site/`, `_build/`, `dist/`, `.cloudflare/`) are ignored by Git and must not be committed.
