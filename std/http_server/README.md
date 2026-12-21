# `std/http_server` (`@http_server`)

Portable Sans-IO HTTP server, typed router, `HttpMiddleware.make` composition,
SSE streaming, and HTTP/2 DoS hardening guards (Rapid Reset, CONTINUATION flood,
and HPACK dynamic table bounds).

## Co-located Proofs & Tests

- `http2_frame_dos_guard.fsl` / `.testplan.json` and
  `std_http_router_middleware.fsl` / `.testplan.json`: Formal FSL 5 specs for
  HTTP/2 DoS guards and middleware pipeline lifecycle (synced via
  `tky prove`).
- `http_server_test.tky`, `http_h2_conformance_test.tky`,
  `http_router_conformance_test.tky`, `http_router_replay_test.tky`,
  `http_tls_integration_test.tky`: Unit, conformance, depth-4 replay, and
  loopback integration tests.
