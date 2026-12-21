---
title: "エコシステム互換性"
description: "Effect TS、moonbitlang/core、moonbitlang/x、moonbitstack 全リポジトリ、NSH、Admiral、LSP/VS Code、Cloudflare との 2 階層互換性マトリクス。"
section: "検証 & エコシステム"
order: 13
slug: "compatibility"
---

# エコシステム互換性

Tsukuyomi は既存の優れたエコシステムの設計原則を取り入れつつ、セルフホストコンパイラと Perceus RC ランタイムで一貫した Effect ネイティブ体験を実現しています。各参照リポジトリの正確な 40 桁コミット SHA は `docs/REFERENCES.md` と `docs/compatibility/data/namespaces.csv` に記録されています。

## 2 階層互換性カバレッジ概要 {#coverage-summary}

本ページは `scripts/gen_compatibility_docs.tkyx` により `docs/compatibility/data/` から自動生成されます（スナップショット `2026-12-21`）。重複する能力は単一の Effect ネイティブ `std/<pkg>` に統合しています。

| エコシステム | SHA | 総数 | 実装済み | 進行中 | 計画済み | 対象外 |
| --- | --- | --- | --- | --- | --- | --- |
| MoonBit Core (moonbitlang/core) | `a11aff7557b4` | 119 | 102 | 0 | 17 | 0 |
| MoonBit Extended (moonbitlang/x) | `b690ab151440` | 19 | 16 | 0 | 3 | 0 |
| moonbitstack Organization | `73d537355d65` | 138 | 72 | 0 | 32 | 34 |
| Effect TS (Effect-TS/effect) | `e3aca1f1484e` | 228 | 143 | 0 | 78 | 7 |
| Platform, Editors, and Cloud Specs | `8c3cad4a1460` | 10 | 9 | 0 | 1 | 0 |
| **合計** | - | 514 | 342 | 0 | 131 | 41 |

### ドメイン別カバレッジ {#domain-summary}

| ドメイン | 総数 | 実装済み | 進行中 | 計画済み | 対象外 |
| --- | --- | --- | --- | --- | --- |
| Core Primitives and Types | 67 | 63 | 0 | 4 | 0 |
| Collections and Data Structures | 37 | 27 | 0 | 10 | 0 |
| Effect, Concurrency, and Resilience | 68 | 39 | 0 | 29 | 0 |
| Config, CLI, and Platform | 40 | 38 | 0 | 2 | 0 |
| Time, Random, and Identifiers | 17 | 16 | 0 | 1 | 0 |
| Serialization, Schema, and Formats | 44 | 35 | 0 | 9 | 0 |
| Text, Unicode, Regex, and i18n | 21 | 17 | 0 | 4 | 0 |
| Crypto, Auth, and Security | 30 | 22 | 0 | 8 | 0 |
| Networking, HTTP, and RPC | 32 | 14 | 0 | 18 | 0 |
| Data, SQL, and Persistence | 19 | 9 | 0 | 10 | 0 |
| Observability, Logging, Metrics, and Tracing | 17 | 13 | 0 | 4 | 0 |
| Workflows, Distributed, and Consensus | 9 | 1 | 0 | 8 | 0 |
| AI, Agents, and Evaluation | 24 | 8 | 0 | 16 | 0 |
| UI, Graphics, and Media | 20 | 14 | 0 | 6 | 0 |
| Editor, LSP, Testing, and Compiler Tooling | 28 | 26 | 0 | 2 | 0 |
| Out-of-Scope Niche Domains | 41 | 0 | 0 | 0 | 41 |

## Effect TS（`effect@4.1.5`）との対応 {#effect-ts}

参照: `Effect-TS/effect` tag `effect@4.1.5`（`e3aca1f1484e623cee09b7f3fa18d6ff5d66c0e8`）、`main`（`53597b351b6677a2a6e8f7b84cfebd960aaafe11`）

| 概念 | Effect TS (`effect@4.1.5`) | Tsukuyomi (`tky`) |
| --- | --- | --- |
| 型シグネチャ | `Effect<A, E, R>` | `A ! E with R`（Evidence Passing） |
| 依存性注入 | `Context.Tag` / `Layer.Layer` | `capability` / `layer` / `effect layer` / `scoped layer` |
| Layer 合成 | `Layer.provideMerge` | `Layer.provideMerge` パイプラインチェーン |
| 実行時注入 | `Effect.provide` | `Effect.provide` |
| リソース管理 | `Effect.acquireRelease` / `Scope` | `@scope.acquireRelease` / `Effect.ensuring` / `onInterrupt`（厳密 LIFO） |
| 再試行・期限 | `Effect.retry` / `Schedule` / `Effect.timeout` | `Effect.retry` / `@schedule` / `std/resilience` / `Effect.timeout` |
| 並行同期 | `Fiber` / `Deferred` / `Queue` / `Semaphore` | `@fiber` / `@deferred` / `@queue` / `@semaphore` / `std/pubsub` |
| Schema | `effect/Schema` | `std/schema` + `deriving (Schema)`（4 値フィールド表現） |
| JSPI 相互運用 | `Effect.tryPromise` 等 | `--target wasm-jspi --emit-js` が実 `effect@4.1.5` `.mjs` / `.d.ts` を出力 |

## MoonBit（`moonbitlang/core`）との対応 {#moonbit}

参照: `moonbitlang/core`（`a11aff7557b483ef3d084f4905018313c22e6739`）

| 概念 | MoonBit | Tsukuyomi (`tky`) |
| --- | --- | --- |
| モジュール／パッケージ | `moon.mod.json` / `moon.pkg` | `tky.mod` / `tky.pkg`（`link { ... }` 統合） |
| 可視性 | `pub`（抽象） / `pub(all)`（完全公開） | `pub`（抽象） / `pub(all)`（完全公開） |
| インポート参照 | `@alias.symbol` | `@alias.symbol`（重複エイリアスは静的エラー） |
| テストファイル規約 | `*_test.mbt`（黒箱） / `*_wbtest.mbt`（白箱） | `*_test.tky`（黒箱） / `*_wbtest.tky`（白箱） |
| コレクション | `Array` / `Map` / `Set` | 不変デフォルト（`rc == 1` COW）+ 明示的 `Mutable*` |

## MoonBit Extended（`moonbitlang/x`）との対応 {#moonbit-x}

参照: `moonbitlang/x`（`b690ab151440cf17e282b418e64185af191e6cdb`）の公開 19 パッケージを全件マッピングしています。UUID（`std/uuid`）・日時（`std/datetime`）・JSON 系・FS/Path（`std/platform`）は既存 `std/` へ統合し、暗号・エンコーディング・JWT・高精度数値は `std/crypto` / `std/base` / `std/cred` / `std/decimal` 等の計画ターゲットへ整理しています。

## moonbitstack 全リポジトリ統合 {#moonbitstack}

`moonbitstack` 組織の全リポジトリを個別の 40 桁コミット SHA 付きで追跡し、重複する機能（`moonward` / `moonpool`、`moonkart`、`moonconf`、`moonschema`、`mooncli`、`moonlog`、`moontel`、`moonp8s`、`moonjrpc` 等）は Effect ネイティブの単一 `std/<pkg>` に統合しています。ゲームエンジン、物理学、モーション制御、BitTorrent、強化学習、GNN 等の特化領域のみ理由付きで `out_of_scope` と分類しています。

## エディタ・LSP・クラウド拡張計画 {#editor-and-cloud}

| ターゲット | 状態 | 概要・設計参照 |
| --- | --- | --- |
| `std/jsonrpc` | `implemented` | `moonbitstack/moonjrpc` 統合の JSON-RPC 2.0 基盤（`specs/std_lsp_vscode/std_jsonrpc_framing.fsl`） |
| `std/lsp` | `implemented` | `microsoft/vscode-languageserver-node` 参照の純粋 Sans-IO LSP 3.17（`specs/std_lsp_vscode/std_lsp_lifecycle.fsl`） |
| `std/vscode` | `implemented` | `VscodeWindow` / `Workspace` / `Commands` / `LanguageClient` / `Env` + `Scope <-> Disposable`（`specs/std_lsp_vscode/std_vscode_scope_disposal.fsl`） |
| `std/webext` | `planned` | Chrome MV3 / WebExtensions 向け低優先度ロードマップ |
| `std/cloudflare` | `implemented` | `voidzero-dev/void` 参照。`CfD1`〜`CfSecret` のリクエスト単位 `env` 注入と静的リソースグラフ抽出・`tky cf` CLI（`specs/std_cloudflare/per_request_env_isolation.fsl`） |

## NSH（`longbridge/nsh` v0.6.0）との対応 {#nsh}

参照: `longbridge/nsh` tag `v0.6.0`（`554163758e30d2f62f814096a6327937dcb4fe49`）、`totto2727-org/effect-ui-plugins`

| 領域 | NSH v0.6.0 | Tsukuyomi UI (`std/ui*` / `compiler/app_cli`) |
| --- | --- | --- |
| リアクティブモデル | 細粒度 Signal | `std/ui` Signal / Computed / Effect / Scope |
| ビュー更新 | 静的骨格＋スロット更新 | `TemplatePlan` + `compiler/ui_plan`（ゼロ VDOM） |
| スタイリング | ユーティリティクラス | `compiler/tailwind`（Strict-CSP CSS + 30-int Taffy Slab） |
| ベースコンポーネント | NSH 基本プリミティブ | `std/ui_base` |
| マルチターゲット | Web / Desktop / Mobile / TUI | `std/ui_web` / `ui_desktop` / `ui_mobile` / `ui_tui` / `ui_media`（ゼロ WebView） |
| 配布・開発ループ | 署名・OTA・Dev 監視 | `tky package` / `tky dev`（`compiler/app_cli` + Lanczos3 アイコン） |

## Admiral（`totto2727-org/admiral`）との対応 {#admiral}

参照: `totto2727-org/admiral`（`ffbecd2e41b01b7779c05cfa1d9851f3e99b0092`）

| 機能 | Admiral | Tsukuyomi (`@cli`) |
| --- | --- | --- |
| オプション定義 | 宣言的スキーマ | 宣言的オプション定義 |
| 設定値の優先順位 | `argv > env > config > default` | `argv > env > config > default` の 4 段解決 |
| 対話入力 | フィールド単位エディタ | フィールド単位の対話 `Editor` |
| ヘルプ／スキーマ出力 | 構造化スキーマレンダリング | `renderSchema` |
| ファイル探索 | `.gitignore` 認識 | `.gitignore` 認識の対象ファイル探索 |

## 詳細データソースと再生成手順 {#data-sources}

- トップレベル入口: `docs/COMPATIBILITY.md`
- Tier 1 一覧: `docs/compatibility/README.md`
- Tier 2 詳細: `docs/compatibility/details/*.md`
- 元データ: `docs/compatibility/data/ecosystems.json`、`docs/compatibility/data/namespaces.csv`、`docs/compatibility/data/details/*.json`
- 生成・鮮度検証（[単一ファイルスクリプト (.tkyx)](tkyx-scripts.md)）: `./scripts/gen_compatibility_docs.tkyx --check`

> [!TIP]
> 既存の TypeScript / Effect 資産と連携しながら段階的に移行する場合は、`foreign ts`（[多言語 FFI と IBSL v1](foreign-ffi.md#ts-ibex)）または `--target wasm-jspi --emit-js`（[WebAssembly ターゲット](wasm-targets.md)）の併用が効果的です。標準ライブラリ全体は [標準ライブラリ](stdlib.md)、形式検証は [形式検証とテスト](formal-and-testing.md)、UI 設計は [UI フレームワーク (std/ui) & NSH](ui-and-nsh.md) を参照してください。
