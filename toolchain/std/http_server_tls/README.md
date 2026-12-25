# Native HTTP transport

Import `std/http_server_tls` to serve an `@http_server.HttpRouter` on a loopback socket.
Use `LoopbackHttpServerLayer` with `DefaultLoopbackServerConfigLayer` for a local listener.
Supply your own `LoopbackServerConfigProvider` for a certificate and key.

Call `@http_server_tls.serveLoopback router` in one fiber.
A second fiber can read `@http_server_tls.LoopbackHttpServer.baseUrl ()` and send requests.
Call `@http_server_tls.LoopbackHttpServer.close ()` to stop the listener.
The layer also closes the socket when its scope ends.

Use `proxyForwardWithTls` or `proxyHandlerWithTls` with an `@http_tls.HttpClientConfig` for native upstream requests.
The transport depends on the TLS bridge. Static exports and in-memory handlers only need `std/http_server`.
