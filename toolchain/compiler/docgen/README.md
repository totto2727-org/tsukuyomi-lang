# API reference routes

Use `loadDocSite` to extract public declarations from a workspace. Set the second argument to `true` to include the standard library. The last argument filters package paths by prefix.

```tky
let site = @docgen.loadDocSite "." true "std/"
let options = @docgen.DocWebOptions {
  mountPrefix = "/api", urlFormat = @ui_web.CleanUrl, searchIsland = false
}
let parent = @http.routerUse (@http.routerEmpty ()) (@http.siteMiddleware false "")
let router = @http.routerMount parent options.mountPrefix (@docgen.docRouter options site)
@http.exportStatic router options.urlFormat "_build/site" false
```

Use the same mount prefix for the router and the guide links. Place the site middleware on the parent so that all pages share its response headers. Enable `searchIsland` only when the parent serves the island scripts and permits WebAssembly.

The subrouter registers the module page, package pages, interfaces, indexes, and versioned assets as GET routes. Each handler renders its response on demand. Use `docRoutePaths` on the result of `docRoutes` to inspect the local URLs without rendering the pages.

`tky doc build --html` exports the subrouter to the directory specified by `--out`. Include the mount directory in that path when you publish a standalone reference under a prefix.
