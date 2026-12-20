---
title: "Tsukuyomi 概要"
description: "100% セルフホストされた静的型付き関数型言語 Tsukuyomi (tky) の全体像とアーキテクチャ。"
section: "はじめに"
order: 1
slug: "index"
---

# Tsukuyomi (`tky`) 概要

**Tsukuyomi（`tky`）** は、MoonBit 由来のパッケージ・可視性モデル（`pub` / `pub(all)`）、Haskell/ML 風のオフサイドルール構文、行多相な型付きエラー・ケーパビリティ（`A ! E with R`）、厳密な LIFO 解放を備えた `Layer` / `Scope`、Perceus アトミック参照カウント（RC）、ネイティブ形式検証（`tky prove`）、ゼロコピー FFI（`IBSL v1`）、M:N マルチコアファイバランタイム、ゼロ LLVM 直接 WebAssembly バックエンドを備えた **100% セルフホスト** の関数型言語です。

> [!NOTE]
> コンパイラ全体（`compiler/*` と `cmd/tky/`）は `.tky` で記述されており、`stage2.c == stage3.c` のバイト単位不動点セルフホストを達成しています。ネイティブバイナリ（`_build/bin/tky`）と単一ファイル WebAssembly コンパイラ（`_build/wasm/tky.wasm`）の双方を自身から生成します。

## 主な特徴 {#highlights}

| 領域 | 概要 | 参照ページ |
| --- | --- | --- |
| 型システム・構文 | オフサイドルール、`pub` / `pub(all)`、ジェネリック `record`、ADT、網羅的 `match`、`|>` パイプライン | [構文・オフサイドルール・型](syntax-and-offside.md) |
| Effect & Layer | `A ! E with R`、`capability`、`layer` / `effect layer` / `scoped layer`、`Layer.provideMerge`、M:N ファイバ | [Effect・Layer・ファイバ並行性](effects-and-layers.md) |
| メモリ & SIMD | Perceus RC、`rc == 1` COW、不変デフォルトコレクション、ポータブル 128-bit `@simd` | [Perceus RC・コレクション・SIMD](perceus-and-collections.md) |
| Schema | `deriving (Schema)`、4 値フィールド表現（`Option`/`Nullable`/`Nullish`/`Option (Nullable a)`）、`.d.ts` 出力 | [Schema と deriving (Schema)](schema-deriving.md) |
| Wasm 3 ターゲット | `wasm-core`（同期 + 一時 `--asyncify`）、`wasm-jspi`（V8 JSPI + `effect@4.1.5`）、`wasm-cm`（Component Model） | [WebAssembly ターゲット](wasm-targets.md) |
| 多言語 FFI | `foreign c` / `rust` / `ts`（埋め込み `expo/ibex` CapSec）/ `swift` / `kotlin`、ゼロコピー `IBSL v1` `Slab` | [多言語 FFI と IBSL v1](foreign-ffi.md) |
| UI & NSH | `std/ui` 細粒度 Signal + `TemplatePlan`、`compiler/tailwind`、`std/ui_web` SSR/SSG、Desktop/Mobile/TUI | [UI フレームワーク (std/ui) & NSH](ui-and-nsh.md) |
| 形式検証 & テスト | `where` / `requires` / `ensures`、`flow` + FSL 5（`tky prove`）、`fsl-testgen`、`@pbt`、`@oracle`、変異テスト | [形式検証 (tky prove)・テスト](formal-and-testing.md) |

## クイックツアー {#quick-tour}

以下は、精化型（`where`）、事前・事後条件（`requires` / `ensures`）、型付きエラー処理（`catch`）、`Layer.provideMerge` による依存性注入を組み合わせた `.tky` の例です。

```tky
pub type Amount = Int where self > 0 and self <= 1000000

pub capability AuditLog {
  record : Int -> Unit ! Never
}

pub layer LiveAuditLog : AuditLog with { Io } = {
  record = \remaining ->
    @io.println ("remaining=" ++ @int.toString remaining)
}

pub fn debitBalance : Int -> Amount -> Int
  requires balance >= amount
  ensures \next -> next >= 0 and next < balance
pub fn debitBalance balance amount =
  balance - amount

pub fn runDebit : Int -> Int -> Int ! [RefinementError] with { AuditLog }
pub fn runDebit balance rawAmount =
  let amt = Amount.decode rawAmount
  let next = if balance >= amt then debitBalance balance amt else balance
  let _ = AuditLog.record next
  next

pub fn main () =
  let remaining =
    (
      runDebit 1000 250
        |> catch
          | RefinementError { message = _ } -> -1
    )
      |> Effect.provide LiveAuditLog
  @test.assertEq remaining 750
```

> [!TIP]
> 最初に環境構築と CLI 操作を試す場合は [クイックスタート & CLI](getting-started.md) から読み進めてください。

## リポジトリ構成 {#layout}

- `compiler/` — `.tky` 製セルフホストコンパイラ群（`pkg`、`syntax`、`types`、`mir`、`prove`、`json`、`codegen_c`、`codegen_cranelift`、`codegen_wasm`、`wasm_cm`、`wasm_release`、`simd_opt`、`tailwind`、`ui_plan`、`app_cli`、`foreign_emit`、`cache`、`lsp`）
- `cmd/tky/` — `tky` CLI エントリポイント
- `crates/` — 最小ネイティブランタイム・ブリッジ群（`tky-runtime`、`tky-cranelift-bridge`、`tky-ibex-bridge`、`tky-sqlite-bridge`、`tky-ui-layout-bridge`、`tky-unkernel-bridge`）
- `std/` — バンドル済み標準ライブラリ（未使用パッケージは MIR DCE で自動除去）
- `examples/` — `parallel_demo`、`advanced_demo`、`effect_stdlib_demo`、`schema_demo`、`wasm_jspi_demo`、`wasm_cm_demo`、`ibex_sideload_demo`、`ui_showcase_demo`、`pokedex_app` など
- `specs/`・`.ael/` — FSL 5 仕様、TLA+ スケジューラ検証モデル、AEL アーキテクチャリンク
- `docs-site/` — Markdown 単一情報源を `std/ui` + `std/ui_web` の 1 パス SSR でビルドする本ドキュメントサイト

## このサイトの仕組み {#dogfooding}

本サイト自体が Tsukuyomi のドッグフーディングです。

1. `docs-site/content/*.md` を純粋 `.tky` の Markdown パーサ（`markdown.tky`）で解析
2. `std/ui` の `UiNode` / `TemplatePlan` と `std/ui_web` の `renderTemplateToHtml` で 1 パス・ゼロ Signal の SSR HTML を生成
3. `std/ui` の `defaultTokens ()` / `darkTokens ()` を基に `tailwind_tokens.tky` がライト／ダーク対応 CSS を生成
4. `std/json` でクライアント検索用インデックス（`search-index.json`）を出力

> [!IMPORTANT]
> Stage 0 Rust コンパイラの 10 クレートは `HEAD` から削除済みで、タグ `stage0-rust-bootstrap`（コミット `7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3`）にアーカイブされています。
