# `std/http_tls`, `crates/tky-tls-bridge`, & `std/http_server` Hardening Verification Report

## Summary

The standalone selective-link `rustls` + HTTP/2 C-ABI bridge (`crates/tky-tls-bridge/`), the Effect-native client and loopback bridge package (`std/http_tls/`), the `/usr/bin/curl`-free `std/platform_native/` HTTP cutover, the hardened `std/http_server/` HTTP/2 DoS guard and real loopback Keep-Alive transport `Layer`, both FSL 5 specifications (`specs/std_http_tls/*.fsl` + `*.testplan.json`), the `fsl-testgen` Protocol 1 conformance suites, and the native `tky prove` + end-to-end integration suite (`examples/std_http_tls_proof/`) pass every verification gate with **0 errors**, **0 warnings**, **0 counterexamples**, **0 failures**, and **0 Perceus RC leaks**.

| Layer | Artifact | Tool / Command | Result |
| --- | --- | --- | --- |
| **Rust Selective-Link Bridge** | `crates/tky-tls-bridge/` (`rustls 0.23.49` w/ `aws-lc-rs 1.20.0` + `prefer-post-quantum`, TLS 1.3 preferred / TLS 1.2 min; `tokio-rustls 0.26.6`; `hyper 1.13.1`; `hyper-util 0.1.22`; `h2 0.4.20`; `webpki-roots 1.0.12`; `rustls-native-certs 0.8.5` non-macOS; `rustls-pemfile 2.2.0`; `rcgen 0.13.2`) | `cargo fmt --all -- --check`, `cargo clippy --offline --all-targets -- -D warnings -D unused -D dead_code`, `cargo test --offline`, `cargo build --offline --release`, `nm -u libtky_tls_bridge.a` | Exit 0 across all commands; `cargo test`: **10/10 passed**; release archive `libtky_tls_bridge.a` (`47,913,160` bytes); macOS framework undefined symbols: **0** (Security/CoreFoundation loaded via `dlopen`/`dlsym` at runtime) |
| **FSL 5 HTTP Client Security Guard** | `specs/std_http_tls/http_client_security_guard.fsl` (`8,435` bytes) | `fslc 5.3.0`: `check`, `verify`, `verify --engine induction`, `verify --engine explicit --depth 12 --deadlock error --vacuity error` | `check`: `ok` (0 warnings); `verify`: `verified`; `induction`: **`proved` (unbounded)**; `explicit`: **`proved`** |
| **FSL 5 HTTP/2 Frame DoS Guard** | `specs/std_http_tls/http2_frame_dos_guard.fsl` (`7,357` bytes) | `fslc 5.3.0`: `check`, `verify`, `verify --engine induction`, `verify --engine explicit --depth 12 --deadlock error --vacuity error` | `check`: `ok` (0 warnings); `verify`: `verified`; `induction`: **`proved` (unbounded)**; `explicit`: **`verified`** |
| **FSL 5 Bounded Testplans** | `specs/std_http_tls/*.testplan.json` | `fslc testplan` | `http_client_security_guard.testplan.json`: **493,317 bytes** (`--depth 4`, **237** replay vectors); `http2_frame_dos_guard.testplan.json`: **329,764 bytes** (`--depth 2`, **215** replay vectors); both strictly `< 1 MiB` |
| **`fsl-testgen` Conformance Harness** | `_build/bin/fsl-testgen-target-tky`, `examples/std_http_tls_proof/{client_conformance,h2_conformance}/` | `fsl-testgen plugin-check`, `./_build/bin/tky run examples/std_http_tls_proof` | `plugin-check`: **24 checks, 0 failed**; `tky run`: **`client_conformance=237/237`**, **`h2_conformance=215/215`** |
| **Native `tky prove`** | `examples/std_http_tls_proof/proofs.tky` | `./_build/bin/tky prove examples/std_http_tls_proof` | Exit 0: **25 contract obligation(s) and 2 flow(s) PROVED** (`Http2DosGuardFlow`, `HttpClientSecurityFlow`) |
| **Selective-Link Proof** | Unrelated pure binary, `MockHttpClient`-only binary, and `std_http_tls_proof` | `nm <bin> \| grep -icE 'rustls\|tky_tls_http\|tky_tls_server\|tky_tls_proxy\|tky_tls_client\|tky_tls_generate\|tky_tls_bridge'`, `otool -L` | Pure and mock binaries: **0** bridge/`rustls` symbols; `std_http_tls_proof`: `2` matches for `tky_tls_http_send`; `otool -L` links only `/usr/lib/libSystem.B.dylib` (no `libcurl`, no `libssl`, no macOS frameworks). Note: `libtky_rt.a` always defines 3 unrelated C11 runtime pthread TLS symbols (`_tky_tls_destroy`, `_tky_tls_flush_and_unregister`, `_tky_tls_init_slow`). |
| **Check & Wasm Purity** | `.`, `examples/std_http_tls_proof`, `examples/std_p2a_obs_service_proof` | `./_build/bin/tky check .`, `./_build/bin/tky check examples/std_http_tls_proof`, `./_build/bin/tky check --target wasm-core examples/std_p2a_obs_service_proof` | All exited **0** (pre-existing warnings only in unrelated packages; `std/http_server` remains free of `foreign rust` and `native_libs`) |
| **Consumer & Integration Test Suite** | `examples/std_http_tls_proof` (+ `std/http_tls`, `std/http_server`, `std/platform_native`, bundled `std/*`) | `./_build/bin/tky test examples/std_http_tls_proof` | Exit **0**: **540 PASS**, **0 failures**, **0 Perceus RC leaks** |
| **Live HTTPS Env-Gated Test** | `examples/std_http_tls_proof` (`https://example.com/`) | `TKY_LIVE_HTTP_TEST=1 ./_build/bin/tky test examples/std_http_tls_proof` | Exit **0**: **540 PASS**, **0 failures**, **0 Perceus RC leaks** |
| **Full Root Test Suite** | `.` | `./_build/bin/tky test .` | Exit **0**: **514 PASS**, **0 failures**, **0 Perceus RC leaks** |

## Deliverables & Security Properties

1. **`crates/tky-tls-bridge/`**:
   - Standalone Cargo workspace producing `libtky_tls_bridge.a` and `include/tky_tls_bridge.h` with strict C-ABI copy and length checks.
   - TLS 1.3 preferred / TLS 1.2 minimum via `rustls` (`aws_lc_rs` + `prefer-post-quantum`); SSLv3 / TLS 1.0 / TLS 1.1 disabled; peer and hostname verification always enabled.
   - Root trust loading honors explicit `ca_cert_pem`, `SSL_CERT_FILE` / `SSL_CERT_DIR`, native platform roots (`rustls-native-certs` on non-macOS; `/etc/ssl/cert.pem` + runtime `dlopen`/`dlsym` keychain anchors on macOS), and `webpki-roots` fallback.
   - HTTP/2 ALPN negotiation (`h2`) with HTTP/1.1 fallback, negotiated version reporting, Keep-Alive connection pooling, and `HTTPS_PROXY` / `HTTP_PROXY` / `ALL_PROXY` / `NO_PROXY` support.
   - Client security checks: `http` / `https` scheme allowlist on initial URL and every redirect hop, cross-origin `Authorization` / `Proxy-Authorization` / `Cookie` stripping, pre-flight rejection of `\r` / `\n` / `\0` in header names and values, explicit `connectTimeoutMs` / `totalTimeoutMs` / `maxRedirects`, and streaming `maxResponseBodyBytes` cutoff.
   - Loopback server transport (`hyper` / `h2` / `tokio`) enforcing concurrent stream cap, Rapid Reset sliding window (`ENHANCE_YOUR_CALM`), `CONTINUATION` flood limits, header list/count bounds, and HPACK dynamic table / decoded byte caps.

2. **`std/http_tls/` (`@http_tls`)**:
   - Selective-link `tky.pkg` referencing `../../crates/tky-tls-bridge/target/release/libtky_tls_bridge.a` with package-private `foreign rust "tky_tls_*"` bindings.
   - Exposes pure security guards matching `http_client_security_guard.fsl`, `RustlsHttpClientLayer`, `ConfiguredRustlsHttpClientLayer`, `RustlsDetailedHttpClientLayer`, deterministic `MockTlsHttpClientLayer`, and loopback server/proxy/CA helpers.

3. **`std/platform_native/` HTTP Cutover**:
   - Replaced `/usr/bin/curl` execution in `nativeHttpSend` with `@http_tls.sendDefault` and removed `with { Proc }` from `NativeHttpClient` while preserving the Effect `HttpClient` signature.
   - Unrelated `/bin/rm -rf` and clipboard (`pbcopy` / `pbpaste`) code paths remain untouched.

4. **`std/http_server/` Hardening & Loopback Transport Layer**:
   - Added pure `http2_guard.tky` matching `http2_frame_dos_guard.fsl` (`Http2HardeningConfig`, `validateHttp2HardeningConfig`, `Http2GuardState`, Rapid Reset / `CONTINUATION` / HPACK dynamic table and decoded byte enforcement).
   - Added selective-link `loopback_layer.tky` (`LoopbackHttpServerLayer`, `NativeLoopbackHttpServerLayer`) delegating to `@http_tls` so `std/http_server` itself carries zero `foreign rust` declarations or `native_libs`.

## Hygiene, Test Environment Notes & Deferred Items

- **Integration coverage (`examples/std_http_tls_proof/http_tls_integration_test.tky`)**: verified loopback HTTPS HTTP/2 ALPN negotiation, HTTP/1.1 TLS fallback, untrusted CA rejection, Keep-Alive connection reuse (`10` requests on `<= 2` accepted connections), `HTTPS_PROXY` CONNECT tunneling, `NO_PROXY` bypass, ambient `SSL_CERT_FILE` + `HTTPS_PROXY` env-var probing via `_build/bin/std_http_tls_proof --probe-env` (unsetting inherited `NO_PROXY` / `no_proxy` / `HTTP_PROXY` / `http_proxy` / `ALL_PROXY` / `all_proxy` via `/usr/bin/env -u`), same-origin credential retention, cross-origin `Authorization` / `Cookie` stripping, redirect loop cutoff, direct and redirect `file://` / `gopher://` / `dict://` SSRF rejection, pre-flight CR/LF/NUL header injection rejection, streaming `maxResponseBodyBytes` cutoff, connect/total timeout enforcement, concurrent `@fiber.zip` `LoopbackHttpServerLayer` dispatch with `HttpRouter` + middleware, and curl-free `std/platform_native` `NativeHttpClient` requests.
- **Source hygiene**: `0` `allow(` / `#[allow(`, `0` shell heredocs (`<<`), `0` JS/TS/Python verification harnesses, `0` `curl` implementation matches in `std/platform_native/` (only test description and `"no-curl-get"` literal in `platform_native_test.tky`).
- **AEL & `vp check`**: `.ael/system.k` binds `crates/tky-tls-bridge/**`, `specs/std_http_tls/**`, `std_http_tls_security_and_h2_dos_guards`, and verifier files; `.ael/ael.lock`, `vp check`, and post-commit `vp run --no-cache check:ael` are finalized with the branch commit.
- **Deferred**: `docs/compatibility/data/` and `docs/COMPATIBILITY.md` updates are deferred to Phase 3 / Item 321 (left untouched so `check:compat` remains clean).
- **Note on `http2_frame_dos_guard.testplan.json`**: generated at `--depth 2` (`329,764` bytes, `215` vectors) to stay strictly under the `1 MiB` bound (`--depth 3` was `1,107,802` bytes; `--depth 4` was `2,830,148` bytes).
