---
title: "Tsukuyomi 概要"
description: "型安全なエラーと依存性注入、マルチコア並行性、直接 WebAssembly 出力、組み込み UI / SQL / 形式検証を備えた関数型言語 Tsukuyomi (tky)。"
section: "はじめに"
order: 1
slug: "index"
---

# Tsukuyomi (`tky`) 概要

**Tsukuyomi（`tky`）** は、アプリ・CLI・WebAssembly・UI・SQL・Cloudflare Workers を単一言語で書くための静的型付き関数型言語です。簡潔なインデント構文に、型付きエラー・依存性注入・自動メモリ解放・検証付き境界デコード・直接 Wasm 出力を統合しています。

- [クイックスタート（Nix 導入 → `tky new` → 実行）](getting-started.md)
- [`std/` API & `*.fsl` リファレンス](./api/index.html)

## すぐ読める最小の例 {#quick-tour}

精化型（`where`）、事前・事後条件（`requires` / `ensures`）、`todo` プレースホルダ、型付きエラー（`catch`）、`Layer` による依存性注入を 1 ファイルで組み合わせられます。

```tky
pub type Amount = Int where self > 0 and self <= 1000000

pub capability AuditLog {
  record : Int -> Unit ! Never
}

pub layer LiveAuditLog : AuditLog with { Io } = {
  record = \remaining ->
    @io.println ("remaining=" ++ @int.toString remaining)
}

fn debitBalance : Int -> Amount -> Int
  requires amount > 0 and amount <= 1000000
  requires balance >= amount
  ensures \next -> next >= 0 and next < balance
fn debitBalance balance amount =
  balance - amount

-- 実装前は多相・純粋な todo プレースホルダで型検査を通せる
-- （dev では TKY-TODO-001 警告・実行時トラップ、--release ではビルドエラー）
pub fn formatReceipt : Int -> String
pub fn formatReceipt remaining =
  todo "format receipt message"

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

## 推奨 5 ステップ開発ワークフロー {#five-step-workflow}

状態機械を持たない純粋関数は **`1 -> 4 -> 5`** の短縮ルートで進められます。

1. `.tky` に型・シグネチャ・`where` / `requires` / `ensures` と `todo`（または `todo "reason"`）を書く
2. 状態機械が必要なら `tky fsl init` で新規作成し、`tky prove`（または `tky fsl sync`）で既存 `*.fsl` の `TKY-SYNC` を同期する（CI は `--no-sync`、乖離時は `TKY-FSL-001`）
3. `action` / `invariant` / `reachable` を追記し、`fslc check` / `fslc verify` で検証する
4. `tky fsl test sync` で 2 ファイル分離の `@oracle` スイートを生成する（`where`/`requires`/`ensures` テストは `tky test` 時に `_build/cache/` へ自動合成、`--pbt-runs 32`）
5. 本体とアダプタを実装して `todo` をすべて消し、`tky check --fix`・`tky prove`・`tky test`（ハッシュキャッシュ同期、`--no-sync` は CI 検査）でカバレッジ 100% を確認する

```sh
tky run .
```

```text
remaining=750
```

## 主な機能マップ {#highlights}

| 目的 | 主な機能 | ガイド |
| --- | --- | --- |
| すぐ始める | Nix 導入、`tky new`、`tky run` / `check` / `test` / `build` | [クイックスタート & CLI](getting-started.md) |
| 言語の基本 | オフサイドルール、ADT、閉じた匿名レコード、`@fiber_local`、`Expr t` | [構文・オフサイドルール・型](syntax-and-offside.md) |
| 副作用と並行性 | 型付きエラー、`capability` / `Layer.provideMerge`、`Scope`、`Fiber` | [Effect・Layer・ファイバ並行性](effects-and-layers.md) |
| 速度とメモリ | 不変既定コレクション、`Mutable*` の O(1) 変換、データ並列 `@array` | [メモリ管理・コレクション・並列配列](memory-and-collections.md) |
| 標準ライブラリ | HTTP/TLS、JSON/NDJSON、SQL、Workers、サンドボックス、Markdown、CLI | [標準ライブラリ (`std/`)](stdlib.md) |
| API 検索 | 全 `std/` 公開シンボルと `*.fsl` 状態遷移図 SVG | [`std/` API & `*.fsl` リファレンス](./api/index.html) |
| データ境界 | `deriving (Schema)`、4 値フィールド表現、`where`、`decode` | [Schema と `deriving (Schema)`](schema-deriving.md) |
| Wasm / Workers | `wasm-core`、`wasm-jspi`、`wasm-cm`、`--emit-js`、`tky cf` | [WebAssembly ターゲット](wasm-targets.md) |
| 多言語連携 | `foreign c` / `rust` / `ts` / `swift` / `kotlin` / `go`、`Slab` | [多言語 FFI とゼロコピー `Slab`](foreign-ffi.md) |
| UI / アプリ配布 | `@ui.view`、`@ui.markdown`、Tailwind トークン、`tky dev` / `package` | [UI フレームワーク (`std/ui`) & アプリ](ui-and-apps.md) |
| スクリプト & CLI | `.tkyx` 単一ファイル実行と全サブコマンド | [`.tkyx` スクリプトと CLI リファレンス](tkyx-scripts.md) |
| テストと検証 | `test`、`tky test --gen`、PBT、`std/oracle`、`*.fsl` 同期、`tky prove` | [形式検証 (`tky prove`)・テスト](formal-and-testing.md) |

> [!TIP]
> 本ドキュメントサイト自身も、`std/ui` と `std/ui_web` の 1 パス SSR でビルドされています。
