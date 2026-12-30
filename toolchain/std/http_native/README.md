# Native HTTP/TLS Client, Loopback Server & Proxy (`std/http_native`)

`std/http_native` consolidates the selective-link native `rustls` / `reqwest`
HTTP/1.1 & HTTP/2 client, the `ntex` (`tokio`) `SO_REUSEPORT` loopback server
layer, and TLS-backed reverse-proxy helpers backed by `crates/tky-tls-bridge`.
Programs that do not import `std/http_native` link zero TLS/HTTP/2 symbols.
Pure Sans-IO routing, middleware, typed endpoints (`Endpoint` / `Api`),
OpenAPI 3.1.0 projection, and in-memory testing live in `std/http`.

## Key Client APIs

- `ClientConfig`, `defaultClientConfig`, `sendDetailedWithConfig`, `sendWithConfig`, `sendDefault`, `clearClientPool`.
- `RedirectPolicy`, `CancelToken`, `noCancelToken`, `cancelTokenNew`, `cancelTokenTrigger`, `cancelTokenFree`.
- `StreamConfig`, `StreamResponse`, `StreamChunk`, `maxStreamChunkBytes`, `defaultStreamConfig`, `validateStreamConfig`, `openStream`, `openStreamWithCancel`, `readStreamChunk`, `closeStream`, `abortStream` (bounded chunks up to `1 MiB`, zero full-body RAM buffering).
- `DownloadOutcome`, `DownloadConfig`, `DownloadResult`, `defaultDownloadConfig`, `validateDownloadConfig`, `downloadToFile`, `downloadToFileWithCancel`, `downloadResume`, `downloadResumeWithCancel` (streams to disk, `httpsOnly` enforced across redirects, `Accept-Encoding: identity`, `Range` resume with `206`/`200`/`416` outcomes, mode `0o600` for new files).
- `RustlsHttpClientLayer`, `ConfiguredRustlsHttpClientLayer`, `RustlsDetailedHttpClientLayer`, `MockTlsHttpClientLayer`.
- Pure SSRF, scheme allowlist, header-injection (CR/LF/NUL), cross-origin redirect credential stripping, timeout, and streaming body-size guards.

## Key Server & Proxy APIs

- `LoopbackServerConfig` (`bindAddr`, `port`, `workers`, TLS certs, HTTP/2 hardening limits), `startLoopbackServer`, `pollLoopbackRequest`, `respondLoopbackRequest`, `loopbackServerStats`, `closeLoopbackServer`.
- `LoopbackHttpServerLayer`, `DefaultLoopbackServerConfigLayer`, `LoopbackServerConfigProvider`, `serveLoopback` (`workers = 0` scales to logical core count; one non-blocking poller fiber per `ntex` worker forks parallel handler fibers per request).
- `proxyForwardWithTls`, `proxyHandlerWithTls`.

## Certificate Revocation Posture

By default, `defaultClientConfig ()` validates the server certificate chain, hostname, and validity window against configured trust roots without fetching OCSP responses or remote CRLs over the network. Applications that require CRL enforcement can supply PEM-encoded CRLs via `ClientConfig.crlPems` and optionally restrict checking to leaf certificates via `ClientConfig.crlOnlyEndEntity`.

## Co-located Proofs & Tests

- `http_client_security_guard.fsl` / `http_client_security_guard.testplan.json`: Formal security-guard state machine and testplan covering timeout, redirect, and body-limit invariants (synced via `tky prove`).
- `http_tls_test.tky`, `http_tls_e2e_test.tky`, `http_tls_integration_e2e_test.tky`, `http_tls_conformance_test.tky`, `wire_policy_wbtest.tky`: Client unit, E2E, and FSL conformance suites.
- `transport_test.tky`, `transport_e2e_test.tky`, `loopback_router_integration_e2e_test.tky`, `fullstack_e2e_test.tky`: Loopback `Router`, HTTP/2 multiplexing, `SO_REUSEPORT`, TLS proxy, and shared typed-endpoint/RPC E2E suites.
