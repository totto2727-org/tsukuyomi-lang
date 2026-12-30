---
title: "標準ライブラリ一覧（全 123 パッケージ）"
description: "toolchain/std/ の全 123 パッケージを 12 カテゴリ別に整理し、/api/ リファレンスへ案内します。"
section: "リファレンス"
sectionOrder: 4
group: ""
groupOrder: 0
order: 3
slug: "reference/stdlib"
---

# 標準ライブラリ一覧（全 123 パッケージ）

Tsukuyomi の `toolchain/std/` には、**123 個の標準ライブラリパッケージ**と、同じディレクトリに置かれた **67 個の `*.fsl` 形式モデル**が収録されています。各パッケージのシグネチャ・`trait`・`impl`・`pub export`・インライン FSL `<svg>` 図は [API リファレンス](/api/) で確認できます。

## 1. コア・型・数値・メタプログラミング (16)

`std/core`, `std/prelude`, `std/option`, `std/result`, `std/nullable`, `std/nullish`, `std/mut`, `std/float`, `std/num`, `std/internal/num_core`, `std/math`, `std/math/spatial`, `std/math/stats`, `std/simd`, `std/quote`, `std/semver`

## 2. コレクション・データ構造 (11)

`std/array`, `std/map`, `std/set`, `std/mutable_buffer`, `std/mutable_map`, `std/mutable_set`, `std/slab`, `std/deque`, `std/heap`, `std/graph`, `std/bytes`

## 3. テキスト・エンコーディング・シリアライズ・検証 (16)

`std/str`, `std/unicode`, `std/regex`, `std/i18n`, `std/markdown`, `std/binary`, `std/encoding`, `std/varint`, `std/json`, `std/toml`, `std/yaml`, `std/xml`, `std/csv`, `std/proto`, `std/schema`, `std/validation`

## 4. 並行性・ストリーム・レジリエンス・ホットリロード (9)

`std/concurrent`, `std/parallelism`, `std/event_loop`, `std/stream`, `std/pubsub`, `std/pool`, `std/cache`, `std/resilience`, `std/hot_reload`

## 5. 日時・乱数・ID (5)

`std/datetime`, `std/duration`, `std/random`, `std/uuid`, `std/id`

## 6. 暗号・認証・圧縮・アーカイブ (5)

`std/crypto`, `std/crypto_backend`, `std/cred`, `std/compress`, `std/archive`

## 7. ネットワーク・HTTP・RPC・クラウド・AI・MCP (12)

`std/ip`, `std/url`, `std/mime`, `std/http`, `std/http/h2_defaults`, `std/http_native` *(native)*, `std/rpc`, `std/jsonrpc`, `std/cloudflare`, `std/mcp`, `std/ai`, `std/ai_openai`

## 8. データ・SQL・コンテンツ・解析・ハイライト (6)

`std/sql`, `std/sql_sqlite` *(native)*, `std/content`, `std/content_nav`, `std/parser`, `std/highlight`

## 9. OS・FS・CLI・Git・プラットフォーム・FFI (14)

`std/platform`, `std/platform_native` *(native)*, `std/platform_wasm` *(wasm-jspi)*, `std/posix`, `std/fs_walk`, `std/glob`, `std/config`, `std/cli`, `std/term`, `std/clipboard` *(native)*, `std/git`, `std/go_bridge`, `std/wasm`, `std/webext`

## 10. UI フレームワーク・マルチターゲット描画 (14)

`std/ui`, `std/ui_base`, `std/ui_base_core`, `std/ui_canvas`, `std/ui_markup`, `std/ui_plot`, `std/ui_editor`, `std/ui_term`, `std/ui_web`, `std/ui_desktop`, `std/ui_mobile`, `std/ui_tui`, `std/ui_media`, `std/ui_test`

## 11. 可観測性・エディタ・LSP・プラグイン (6)

`std/log`, `std/metrics`, `std/otel`, `std/lsp`, `std/vscode`, `std/check_plugin`

## 12. テスト・形式検証・ベンチマーク・サンドボックス (9)

`std/expect`, `std/pbt`, `std/oracle`, `std/bench`, `std/integration`, `std/sandbox`, `std/sandbox_local`, `std/sandbox_vm` *(native)*, `std/sandbox_guest_driver` *(native)*

## 詳細 API の検索

統合検索モーダル（`Cmd+K` または `/`）を使うか、[API リファレンス](/api/) を開くと、ガイドと `std/` の各シンボル・`trait`・実装・再エクスポート・FSL 状態図をまとめて検索できます。

## 次に読むページ

- [診断コード・属性リファレンス](diagnostics.md) — `TKY-*` 診断コードと組み込み lint ルールの一覧。
