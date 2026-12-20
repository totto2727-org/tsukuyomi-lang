---
title: "エコシステム互換性"
description: "Effect TS (effect@4.1.5)、MoonBit、NSH (v0.6.0)、Admiral との設計対応表と移行指針。"
section: "検証 & エコシステム"
order: 13
slug: "compatibility"
---

# エコシステム互換性

Tsukuyomi は既存の優れたエコシステムの設計原則を取り入れつつ、セルフホストコンパイラと Perceus RC ランタイムで一貫した体験を実現しています。各参照リポジトリの正確な 40 桁コミット SHA は `docs/REFERENCES.md` に記録されています。

## Effect TS（`effect@4.1.5`）との対応 {#effect-ts}

参照: `Effect-TS/effect` tag `effect@4.1.5`（`e3aca1f1484e623cee09b7f3fa18d6ff5d66c0e8`）

| 概念 | Effect TS (`effect@4.1.5`) | Tsukuyomi (`tky`) |
| --- | --- | --- |
| 型シグネチャ | `Effect<A, E, R>` | `A ! E with R`（Evidence Passing） |
| 依存性注入 | `Context.Tag` / `Layer.Layer` | `capability` / `layer` / `effect layer` / `scoped layer` |
| Layer 合成 | `Layer.provideMerge` | `Layer.provideMerge` パイプラインチェーン |
| 実行時注入 | `Effect.provide` | `Effect.provide` |
| リソース管理 | `Effect.acquireRelease` / `Scope` | `@scope.acquireRelease` / `Effect.ensuring` / `onInterrupt`（厳密 LIFO） |
| 再試行・期限 | `Effect.retry` / `Schedule` / `Effect.timeout` | `Effect.retry` / `@schedule` / `Effect.timeout` |
| 並行同期 | `Fiber` / `Deferred` / `Queue` / `Semaphore` | `@fiber` / `@deferred` / `@queue` / `@semaphore` |
| Schema | `effect/Schema` | `std/schema` + `deriving (Schema)`（4 値フィールド表現） |
| JSPI 相互運用 | `Effect.tryPromise` 等 | `--target wasm-jspi --emit-js` が実 `effect@4.1.5` `.mjs` / `.d.ts` を出力 |

## MoonBit（`moonbitlang/core`）との対応 {#moonbit}

参照: `moonbitlang/core`（`8b563c62242c4355d387a5471dd5adb74ddabc2e`）

| 概念 | MoonBit | Tsukuyomi (`tky`) |
| --- | --- | --- |
| モジュール／パッケージ | `moon.mod.json` / `moon.pkg.json` | `tky.mod` / `tky.pkg`（`link { ... }` 統合） |
| 可視性 | `pub`（抽象） / `pub(all)`（完全公開） | `pub`（抽象） / `pub(all)`（完全公開） |
| インポート参照 | `@alias.symbol` | `@alias.symbol`（重複エイリアスは静的エラー） |
| テストファイル規約 | `*_test.mbt`（黒箱） / `*_wbtest.mbt`（白箱） | `*_test.tky`（黒箱） / `*_wbtest.tky`（白箱） |
| コレクション | `Array` / `Map` / `Set` | 不変デフォルト（`rc == 1` COW）+ 明示的 `Mutable*` |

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

> [!TIP]
> 既存の TypeScript / Effect 資産と連携しながら段階的に移行する場合は、`foreign ts`（[多言語 FFI と IBSL v1](foreign-ffi.md#ts-ibex)）または `--target wasm-jspi --emit-js`（[WebAssembly ターゲット](wasm-targets.md)）の併用が効果的です。
