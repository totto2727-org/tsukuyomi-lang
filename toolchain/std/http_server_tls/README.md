# Native HTTP transport

Import `std/http_server_tls` to serve an `@http_server.HttpRouter` on a configurable `ntex(tokio)` `SO_REUSEPORT` socket.
Use `LoopbackHttpServerLayer` with `DefaultLoopbackServerConfigLayer` for a local `127.0.0.1` listener (`workers = 0` scales to logical core count).
Supply your own `LoopbackServerConfigProvider` to customize `bindAddr`, `port`, `workers`, or TLS certificate and key.

Call `@http_server_tls.serveLoopback router` in one fiber; it runs one non-blocking poller fiber per `ntex` worker and forks parallel handler fibers per request.
A second fiber can read `@http_server_tls.LoopbackHttpServer.baseUrl ()` and send requests.
Call `@http_server_tls.LoopbackHttpServer.close ()` to stop the listener.
The layer also closes the socket when its scope ends.

Use `proxyForwardWithTls` or `proxyHandlerWithTls` with an `@http_tls.HttpClientConfig` for native upstream requests.
The transport depends on the TLS bridge. Static exports and in-memory handlers only need `std/http_server`.
