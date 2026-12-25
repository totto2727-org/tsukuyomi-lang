# `std/http_tls` (`@http_tls`)

Selective-link `reqwest` (`rustls` + `aws-lc-rs` + HTTP/2, 8-shard pool) client and `ntex(tokio)` `SO_REUSEPORT` per-worker loopback transport (`crates/tky-tls-bridge`).
Programs that do not import `std/http_tls` link zero TLS/HTTP/2 symbols.

## Key APIs

- `HttpClientConfig`, `defaultHttpClientConfig`, `sendDetailedWithConfig`, `sendWithConfig`, `sendDefault`, `clearClientPool`.
- `LoopbackServerConfig` (`bindAddr`, `port`, `workers`, TLS certs, HTTP/2 hardening limits), `startLoopbackServer`, `pollLoopbackRequest`, `respondLoopbackRequest`, `loopbackServerStats`, `closeLoopbackServer`.
- Pure SSRF, scheme allowlist, header-injection (CR/LF/NUL), cross-origin
  redirect credential stripping, timeout, and streaming body-size guards.

## Co-located Proofs & Tests

- `http_client_security_guard.fsl` / `http_client_security_guard.testplan.json`:
  Formal security-guard state machine and testplan covering timeout, redirect,
  and body-limit invariants (synced via `tky prove`).
- `http_tls_test.tky`, `http_tls_e2e_test.tky`, `http_tls_integration_e2e_test.tky`, `http_tls_conformance_test.tky`: Unit, E2E, and FSL conformance suites.
