---
title: "標準ライブラリ (std/) カタログ"
description: "バンドル済み std/ パッケージ一覧（@option, @result, @json, @cache, @pool, @pubsub, @stream, @resilience, @sql, @ai, @caseyard, @expect, @cli, @platform 等）。"
section: "標準ライブラリ"
order: 6
slug: "stdlib"
---

# 標準ライブラリ (`std/`) カタログ

Tsukuyomi の標準ライブラリ `std/` は純粋 `.tky`（必要な場合のみ選択リンクのブリッジ付き）で構成され、コンパイラの `compiler/pkg` によって自動検出されます。未使用の関数やパッケージは MIR の到達可能性 DCE により最終バイナリから自動除去されます。

## コア型とデータ表現 {#core-types}

| パッケージ | エイリアス | 役割 |
| --- | --- | --- |
| `std/core` | `@core` | `clampInt` / `minInt` / `maxInt` などの基本純粋ユーティリティ |
| `std/option` | `@option` | `Option a`（`Some` / `None`、未定義・欠損表現） |
| `std/result` | `@result` | `Result a e`（`Ok` / `Err`） |
| `std/nullable` | `@nullable` | `Nullable a`（JSON の `null` を `Option` と分離表現） |
| `std/nullish` | `@nullish` | `Nullish a`（欠損と `null` の双方を統一表現） |
| `std/duration` | `@duration` | ナノ秒・ミリ秒・秒・分の時間長計算 |
| `std/datetime` | `@datetime` | ISO 8601 パース・フォーマット・エポック計算（`DateTimeError`） |
| `std/uuid` | `@uuid` | `@random` Layer を利用する UUID v4 / v7 生成・パース |
| `std/random` | `@random` | `Random` ケーパビリティ（再現可能な `SeededLayer` / `layerLive`） |
| `std/log` | `@log` | 構造化ログ・ネストした `withSpan`・テスト用 `layerMemory` |
| `std/config` | `@config` | 環境変数・設定値の型付き読み込み |
| `std/simd` | `@simd` | ポータブル 128-bit SIMD 演算と数値カーネル |

## JSON と Schema {#data-schema}

| パッケージ | エイリアス | 主な公開 API |
| --- | --- | --- |
| `std/json` | `@json` | `JsonValue`（`JNull`/`JBool`/`JInt`/`JString`/`JArray`/`JObject`）、`parse`、`stringify`、`escapeString`、`getField`、`hasField` |
| `std/schema` | `@schema` | `Schema a`、`decodeString`、`encodeString`、`int`/`bool`/`string`/`array`/`list`/`map`/`option`/`nullable`/`nullish`/`refine`/`transform`/`stringEnum`/`withTagField`/`nullishAsNull` |

4 値フィールド表現や `deriving (Schema)` の詳細は [Schema と deriving (Schema)](schema-deriving.md) を参照してください。

## 並行・ストリーム・耐障害性 {#concurrency}

| パッケージ | エイリアス | 主な公開 API・役割 |
| --- | --- | --- |
| `std/cache` | `@cache` | 有界 TTL コアレッシングキャッシュ（同一キーの同時フェッチを合流） |
| `std/pool` | `@pool` | `make maxSize create destroy`、`shutdown` を持つリソースプール |
| `std/pubsub` | `@pubsub` | `make`、`publish` を備えたファンアウト型 Pub/Sub |
| `std/stream` | `@stream` | `StreamStep a e`、`Stream a e r`、`empty`、`fail`、`fromArray` による遅延・合成可能ストリーム |
| `std/resilience` | `@resilience` | `CircuitBreaker`、`CircuitBreakerConfig`、`CircuitState`、`CircuitOpenError`、`RateLimitError` |

```tky
let pool = @pool.make 4 (\() -> openConn ()) (\c -> closeConn c)
let _ = @pool.shutdown pool
```

## SQL と AI {#sql-ai}

| パッケージ | エイリアス | 主な公開 API・役割 |
| --- | --- | --- |
| `std/sql` | `@sql` | `SqlError`、`SqlParam`、`SqlValue`、`SqlRow`、`ExecResult`、`emptyRow`、`rowFromMap`、`rowGet` |
| `std/sql_sqlite` | `@sql_sqlite` | `crates/tky-sqlite-bridge` を選択リンクする SQLite 実装 Layer |
| `std/ai` | `@ai` | `AiError`、`ChatRole`、`ChatMessage`（`systemMsg`/`userMsg`/`assistantMsg`/`toolMsg`）、`decodeStructuredJson` |
| `std/ai_openai` | `@ai_openai` | OpenAI 互換 API プロバイダ Layer（`std/stream` 対応） |

> [!TIP]
> `std/sql_sqlite` などのネイティブブリッジ付きパッケージは、実際にインポート・参照したバイナリにのみ静的ライブラリがリンクされます。

## Caseyard E2E と Expect {#caseyard-expect}

| パッケージ | エイリアス | 主な公開 API・役割 |
| --- | --- | --- |
| `std/caseyard` | `@caseyard` | `CaseyardError`、`Command`（`command`/`withWorkingDir`/`withEnv`）、`GuestEnv` ケーパビリティ、プロトコル補助 |
| `std/caseyard_local` | `@caseyard_local` | ホストサンドボックスおよび純粋インメモリ `GuestEnv` Layer |
| `std/caseyard_unkernel` | `@caseyard_unkernel` | `crates/tky-unkernel-bridge`（`unkernel-rs` + `nixos-kw-init-slim`）向け `GuestEnv` アダプタ |
| `std/caseyard_guest_driver` | `@caseyard_guest_driver` | ゲスト VM 内で動作するドライバ（`guest_sys.c` 同梱） |
| `std/expect` | `@expect` | `AssertionError`、`MatchOutcome`、`Matcher a`、`expect`、`assertThat`、`toEqual` |

```tky
let cmd =
  @caseyard.command ["echo", "ok"]
    |> @caseyard.withWorkingDir "/tmp"
    |> @caseyard.withEnv ["LANG=C"]
let _ = cmd
```

## CLI・Platform・UI パッケージ {#cli-platform}

| パッケージ | エイリアス | 役割 |
| --- | --- | --- |
| `std/cli`（設計準拠: `@cli`） | `@cli` | Admiral（`totto2727-org/admiral`）互換の宣言的オプション、`argv > env > config > default` の 4 段解決、フィールド単位対話 `Editor`、`renderSchema`、`.gitignore` 対応ファイル探索 |
| `std/platform` | `@platform` | クロスプラットフォーム共通インターフェース（`HttpClient`、`HttpRequest`、`HttpResponse`、`HttpError`、パス操作） |
| `std/platform_native` | `@platform_native` | ネイティブ実行向け Layer 実装およびファイルベース KV 補助 |
| `std/platform_wasm` | `@platform_wasm` | Wasm 実行向け仮想プラットフォーム Layer 実装 |
| `std/posix` | `@posix` | POSIX システム連携 |
| `std/wasm` | `@wasm` | Wasm 環境固有ヘルパ |
| `std/ui`〜`std/ui_web` | `@ui*` | クロスプラットフォーム UI 基盤（詳細は [UI フレームワーク (std/ui) & NSH](ui-and-nsh.md)） |

> [!NOTE]
> `std/cli` の設計ベースとなる `totto2727-org/admiral` 参照コミットや各外部リポジトリの SHA は `docs/REFERENCES.md` に記録されています。
