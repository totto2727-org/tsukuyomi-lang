# `std/http_server` (`@http_server`)

Portable Sans-IO HTTP server, typed router, `HttpMiddleware.make` composition,
built-in security/performance/operations middlewares, cookies, JWT/JWKS,
content negotiation, streaming/SSE, WebSocket (RFC 6455), reverse proxy, static
files, `std/schema` request validation with OpenAPI 3.1.0 generation,
`ConnInfo`/`TestClient`, and HTTP/2 DoS hardening guards (Rapid Reset,
CONTINUATION flood, and HPACK dynamic table bounds).

## Static export

Use the same router for live requests and static files. Register a literal GET
with `routerGet`. Use `routerStaticGet` for each dynamic pattern and supply an
array of parameter maps. Each map specifies one request. A plain dynamic GET
remains available for live requests only.

```tky
let params = @array.fromList [@map.fromList [("slug", "install")]]
let router = @http_server.routerStaticGet (@http_server.routerEmpty ()) "/guide/:slug" params handler
let site = @http_server.routerUse router (@http_server.siteMiddleware true "/prerender.json")
let files = @http_server.exportStatic site @ui_web.CleanUrl "_site" false
```

Return `text/html` for pages. Use `@ui_web.pageUrl` to build public links
and register assets with `routerAsset`. The last argument of `exportStatic`
selects a dry run. The exporter rejects duplicate outputs and non-200 responses.
It preserves registration order when requests run in parallel.

## Concurrent dispatch

Call `@http_server.dispatchBatch requests` inside an in-memory `HttpServer` layer for
independent requests. The returned array follows input order. Handlers can
overlap and must synchronize shared side effects. An empty array or one
request does not start child Fibers. Each request obtains its own router
snapshot, so a concurrent mount can affect part of a batch.

Call `@http_server_tls.serveLoopback router` to mount a router and serve until
another Fiber closes the listener with `LoopbackHttpServer.close ()`. Each
connection or HTTP/2 stream is polled and dispatched immediately in its own
Fiber; a semaphore bounded by the current job limit `J` runs at most `J`
handlers at once, so a request that arrives while earlier handlers are still
running starts as soon as a permit is free instead of waiting for a batch
barrier. `LoopbackHttpServer.serve ()` runs the same loop for an already
mounted router, and `LoopbackHttpServer.requestCount ()` reports the number
of requests accepted by the loop.

## Quick Examples

### Security, Performance & Operations Middlewares

```tky
let router =
  @http_server.routerEmpty ()
    |> (\r -> @http_server.routerUse r (@http_server.errorMappingMiddleware ()))
    |> (\r -> @http_server.routerUse r (@http_server.requestIdMiddleware ()))
    |> (\r -> @http_server.routerUse r (@http_server.timingMiddleware (@array.empty ())))
    |> (\r -> @http_server.routerUse r (@http_server.secureHeadersMiddleware (@http_server.defaultSecureHeadersConfig ())))
    |> (\r -> @http_server.routerUse r (@http_server.corsConfigMiddleware (@http_server.defaultCorsConfig ())))
    |> (\r -> @http_server.routerUse r (@http_server.bodyLimitMiddleware 1048576))
    |> (\r -> @http_server.routerUse r (@http_server.etagMiddleware (@http_server.defaultEtagConfig ())))
    |> (\r -> @http_server.routerUse r (@http_server.compressMiddleware (@http_server.defaultCompressConfig ())))
    |> (\r -> @http_server.routerUse r (@http_server.cacheControlMiddleware (@http_server.defaultCacheControlConfig ())))
    |> (\r -> @http_server.routerGet r "/health" (@http_server.HttpHandler (\_ -> @http_server.responseText 200 "ok")))
```

### Cookies & Signed Cookies

```tky
let opts = @http_server.CookieOptions {
  sameSite = @option.Some @http_server.SameSiteLax,
  httpOnly = true,
  secure = true,
  maxAge = @option.Some 3600,
  expires = @option.None,
  path = @option.Some "/",
  domain = @option.None,
  partitioned = false
}
let resp =
  @http_server.setSignedCookie (@http_server.responseText 200 "ok") "sid" "abc123" "secret-key" opts nowEpochSecs expiresEpochSecs
let sidOpt = @http_server.getSignedCookie req "sid" (@array.fromList ["secret-key", "old-key"]) nowEpochSecs validFromEpochSecs
```

Store the earliest valid issue time on the server and advance it past revoked cookies when deleting them. Signed cookie timestamps are Unix seconds.

### JWT / JWKS (`HS256`, `RS256`, `EdDSA`)

```tky
let key = @http_server.JwtHmacKey (@binary.bytesFromString "super-secret")
let opts = @http_server.jwtDefaultVerifyOptions 0 @http_server.HS256 "https://issuer.example" "api"
let secured =
  @http_server.routerUse (@http_server.routerEmpty ()) (@http_server.jwtMiddleware key opts)
```

Set peer IP and TLS state with `withTransport` using the accepted connection. JWT middleware reads `TimeSource` on every request.

### WebSocket Upgrade & Sans-IO Framing (RFC 6455)

```tky
let wsRoute =
  @http_server.routerGet
    (@http_server.routerEmpty ())
    "/ws"
    (@http_server.wsUpgradeHandler (@array.fromList ["chat"]))
let encoded = @http_server.wsEncodeFrame (@http_server.wsTextFrame "hello")
```

### `std/schema` Validation & OpenAPI 3.1.0

```tky
let info = @http_server.OpenApiInfo {
  title = "Orders API",
  version = "1.0.0",
  description = @option.Some "Typed HTTP API"
}
let docHandler = @http_server.openApiRouteHandler info routes
let createHandler =
  @http_server.validatedRoute Order.schema (\_req order ->
    @http_server.responseSchemaJson 201 Order.schema order
  )
```

### Reverse Proxy & Static Files

```tky
let staticHandler =
  @http_server.staticFilesFromMapHandler
    (@http_server.defaultStaticFilesConfig "/public")
    (@map.fromList [("/public/index.html", "<h1>Ready</h1>")])
let proxy =
  @http_server_tls.proxyHandlerWithTls
    (@http_server.defaultProxyConfig "https://backend.internal")
    (@http_tls.defaultHttpClientConfig ())
```

### Deterministic `TestClient` & `ConnInfo`

```tky
let client = @http_server.testClientNew router
let resp = @http_server.testGet client "/health"
let traced = @http_server.testRequestWithTrace client @http_server.GET "/health" (@map.empty ()) ""
let (clientIp, isTrusted) =
  @http_server.extractClientIp "10.0.0.1" req.headers (@http_server.parseTrustedCidrs (@array.fromList ["10.0.0.0/8"]))
```

## Module Layout

- `types.tky`, `errors.tky`, `router.tky`, `server.tky`, `http2_guard.tky`: Core HTTP types, refinement bounds, HTTP/1.1 codec, typed router, `HttpServer` layers, and HTTP/2 DoS guards.
- `middleware.tky`, `middleware_security.tky`, `middleware_perf.tky`, `middleware_ops.tky`: Cross-cutting middlewares (error mapping, bearer/basic/JWT/JWKS auth, CSRF, secure headers, IP restriction, trusted hosts, HTTPS redirect, body limit, CORS, compression, ETag, Cache-Control, weighted response cache, structured access logs, request ID, Server-Timing, timeout, trailing slash, method override, pretty JSON, conditional combinators).
- `cookie.tky`, `jwt.tky`, `accepts.tky`, `streaming.tky`, `sse.tky`, `proxy.tky`, `static_files.tky`, `websocket.tky`, `openapi.tky`, `testing.tky`: HTTP helper modules.

## Co-located Proofs & Tests

- `http2_frame_dos_guard.fsl` / `.testplan.json` -> `http_h2_conformance_test.tky`
- `std_http_router_middleware.fsl` / `.testplan.json` -> `http_router_conformance_test.tky`, `http_router_replay_test.tky`
- `std_http_websocket.fsl` / `.testplan.json` -> `std_http_websocket_fsl_{oracle,adapter}_test.tky`
- `std_http_conditional_cache.fsl` / `.testplan.json` -> `std_http_conditional_cache_fsl_{oracle,adapter}_test.tky`
- `std_http_security_pipeline.fsl` / `.testplan.json` -> `std_http_security_pipeline_fsl_{oracle,adapter}_test.tky`
- `http_server_test.tky`, `http_security_test.tky`, `http_perf_ops_test.tky`, `http_helpers_test.tky`: Unit, helper, and middleware tests.

### Request deadlines

The timeout middleware propagates an advisory deadline and returns 504 for exhausted budgets. It cannot interrupt a running handler. Check the deadline before side effects and wrap dispatch in `@clock.timeout` at the transport boundary for cancellation.
