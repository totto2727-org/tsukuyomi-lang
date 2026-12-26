# API documentation routes

Use `@docgen.docRoutes` to prepare a `DocSite` for a host. The host supplies the site data and URL options. The route group needs no filesystem access.

## Read a document in memory

Import `tsukuyomi/compiler/docgen` as `@docgen` and `std/ui_web` as `@ui_web`.

```tky
fn lookupReference : @docgen.DocSite -> String -> Option @docgen.HttpStaticResponse
fn lookupReference site url =
  let options = @docgen.DocWebOptions {
    mountPrefix = "/reference/v1",
    urlFormat = @ui_web.CleanUrl,
    searchIsland = false
  }
  let routes = @docgen.docRoutes options site
  @docgen.lookupDocRoute routes url
```

For repeated requests, keep the route group and reuse it. A missing route returns `None` so the host can try another handler.

Use `docRoutePaths` to list the module index, package documents, interfaces, JSON indexes, and static assets. Pass an entry to `docRouteResponse` to render that resource. Each response contains the body, MIME type, CSP, and cache policy.

## Write a static reference

```sh
tky doc build --html --include-std --package std/ --url-format clean --mount-prefix /reference/v1 --out ../docs/site/_site/reference/v1 .
```

The mount prefix sets the public URL. The output directory sets the destination on disk. For a host that serves the guide at the site root, the package `std/ui` has these paths.

| Format | Public URL | File under the output directory |
| --- | --- | --- |
| `clean` (default) | `/reference/v1/std_ui` | `std_ui.html` |
| `html` | `/reference/v1/std_ui.html` | `std_ui.html` |
| `slash` | `/reference/v1/std_ui/` | `std_ui/index.html` |

For `clean`, configure the host to serve extensionless requests from the corresponding HTML files.
For integrated guide builds, add `--search-island` to enable the guide link and Wasm search. The host must supply `/islands/boot.mjs`, `/islands/search.mjs`, and `/islands/search.wasm`.

## Preview a generated site

```sh
tky -j 4 doc dev --bind 127.0.0.1 --port 3000 --out _build/doc .
```

The native compiler prints the URL after it binds the listener. Press Ctrl+C to stop the server.
The default address is `127.0.0.1:3000`. A non-loopback address can expose the output directory to other hosts.
Use a dedicated output directory that contains only public files.

The server handles GET and HEAD requests on separate HTTP/1 connections.
Each worker accepts one connection at a time. The job limit controls the number of concurrent requests.
For a dry run, add `--dry-run` to validate the URL without opening a socket.
The Wasm compiler can generate sites and run this dry run. Live preview requires native sockets.
