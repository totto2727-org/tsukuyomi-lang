# `std/http_tls` (`@http_tls`)

Selective-link `rustls` + HTTP/2 client and loopback transport (`crates/tky-tls-bridge`).
Programs that do not import `std/http_tls` link zero TLS/HTTP/2 symbols.

## Key APIs

- `HttpClientConfig`, `defaultHttpClientConfig`, TLS client operations.
- Pure SSRF, scheme allowlist, header-injection (CR/LF/NUL), cross-origin
  redirect credential stripping, timeout, and streaming body-size guards.

## Co-located Proofs & Tests

- `http_client_security_guard.fsl` / `http_client_security_guard.testplan.json`:
  Formal security-guard state machine and testplan covering timeout, redirect,
  and body-limit invariants (synced via `tky prove`).
- `http_tls_test.tky`, `http_tls_conformance_test.tky`: Unit and FSL
  conformance suites.
