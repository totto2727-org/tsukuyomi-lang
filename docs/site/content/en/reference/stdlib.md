---
title: "Standard Library Directory"
description: "Complete directory of all 123 Tsukuyomi std/ packages organized into 12 functional categories with links to /api/."
section: "Reference"
sectionOrder: 4
group: ""
groupOrder: 0
order: 3
slug: "reference/stdlib"
---

# Standard Library Directory

Tsukuyomi ships **123 standard library packages** under `toolchain/std/` alongside **67 co-located `*.fsl` formal models**. Browse full signatures, traits, implementations, re-exports, and inline FSL `<svg>` diagrams in the [API Reference](/api/).

## 1. Core, Types, Numerics & Metaprogramming (16)

`std/core`, `std/prelude`, `std/option`, `std/result`, `std/nullable`, `std/nullish`, `std/mut`, `std/float`, `std/num`, `std/internal/num_core`, `std/math`, `std/math/spatial`, `std/math/stats`, `std/simd`, `std/quote`, `std/semver`

## 2. Collections & Data Structures (11)

`std/array`, `std/map`, `std/set`, `std/mutable_buffer`, `std/mutable_map`, `std/mutable_set`, `std/slab`, `std/deque`, `std/heap`, `std/graph`, `std/bytes`

## 3. Text, Encoding, Serialization & Validation (16)

`std/str`, `std/unicode`, `std/regex`, `std/i18n`, `std/markdown`, `std/binary`, `std/encoding`, `std/varint`, `std/json`, `std/toml`, `std/yaml`, `std/xml`, `std/csv`, `std/proto`, `std/schema`, `std/validation`

## 4. Concurrency, Streams, Resilience & Hot Reload (9)

`std/concurrent`, `std/parallelism`, `std/event_loop`, `std/stream`, `std/pubsub`, `std/pool`, `std/cache`, `std/resilience`, `std/hot_reload`

## 5. Date, Time, Random & IDs (5)

`std/datetime`, `std/duration`, `std/random`, `std/uuid`, `std/id`

## 6. Crypto, Auth, Compression & Archives (5)

`std/crypto`, `std/crypto_backend`, `std/cred`, `std/compress`, `std/archive`

## 7. Networking, HTTP, RPC, Cloud, AI & MCP (12)

`std/ip`, `std/url`, `std/mime`, `std/http`, `std/http/h2_defaults`, `std/http_native` *(native)*, `std/rpc`, `std/jsonrpc`, `std/cloudflare`, `std/mcp`, `std/ai`, `std/ai_openai`

## 8. Data, SQL, Content, Parsing & Highlighting (6)

`std/sql`, `std/sql_sqlite` *(native)*, `std/content`, `std/content_nav`, `std/parser`, `std/highlight`

## 9. OS, FS, CLI, Git, Platform & FFI (14)

`std/platform`, `std/platform_native` *(native)*, `std/platform_wasm` *(wasm-jspi)*, `std/posix`, `std/fs_walk`, `std/glob`, `std/config`, `std/cli`, `std/term`, `std/clipboard` *(native)*, `std/git`, `std/go_bridge`, `std/wasm`, `std/webext`

## 10. UI Framework & Multi-Target Rendering (14)

`std/ui`, `std/ui_base`, `std/ui_base_core`, `std/ui_canvas`, `std/ui_markup`, `std/ui_plot`, `std/ui_editor`, `std/ui_term`, `std/ui_web`, `std/ui_desktop`, `std/ui_mobile`, `std/ui_tui`, `std/ui_media`, `std/ui_test`

## 11. Observability, Editor, LSP & Plugins (6)

`std/log`, `std/metrics`, `std/otel`, `std/lsp`, `std/vscode`, `std/check_plugin`

## 12. Testing, Verification, Benchmarks & Sandboxing (9)

`std/expect`, `std/pbt`, `std/oracle`, `std/bench`, `std/integration`, `std/sandbox`, `std/sandbox_local`, `std/sandbox_vm` *(native)*, `std/sandbox_guest_driver` *(native)*

## Exploring Full Signatures

Use the unified search modal (`Cmd+K` or `/`) or open the [API Reference](/api/) to jump directly to any package, trait, implementation, re-export, or FSL state diagram.

## Next Steps

- [Diagnostics & Attributes Reference](diagnostics.md) — understand `TKY-*` codes and built-in lints.
