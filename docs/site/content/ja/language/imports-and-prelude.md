---
title: "Import・prelude・pub export"
description: "既定エイリアス規則、TKY-LINT-016、std/prelude、カスタム prelude パッケージ、pub export の仕様を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "モジュールとパッケージ"
groupOrder: 3
order: 2
slug: "language/imports-and-prelude"
---

# Import・`prelude`・`pub export`

Tsukuyomi には暗黙のワイルドカード import がありません。外部シンボルは `@alias.sym` で明示修飾するか、`prelude` パッケージ経由で `pub export` されたものだけが無修飾で使えます。

## 既定エイリアスと `TKY-LINT-016`

`"std/http"` を import すると既定エイリアスは末尾セグメントの `@http` になります。`as @custom` は名前衝突を回避するときだけ指定します。

```tky.pkg
import {
  "std/math/spatial"
  "std/math/stats"
  "acme/app/json" as @app_json
  "std/json"
}
```

`"std/json" as @json` のような冗長エイリアスは `TKY-LINT-016`（`no-redundant-alias`）として警告されます。

## 既定の `std/prelude`

すべてのパッケージは暗黙に `std/prelude` を受け取ります。

- `Option`, `None`, `Some`（`std/option`）
- `Result`, `Ok`, `Err`（`std/result`）
- `Nullable`, `Null`, `Value`（`std/nullable`）
- `Nullish`, `Present`（`std/nullish`）

`prelude { ... }` に `"std/prelude"` を重複記述すると `TKY-LINT-021` 警告が出ます。

## `pub export` による再公開

`using` / `pub using` は採用していません。再公開は `pub export @alias { ... }` のみで行います。

```tky,ignore
pub export @option {
  Option,
  None,
  Some,
}
```

`tky doc` は `pub export` を `/api/` の **Re-exports** セクションに出力します。

## カスタム `prelude` パッケージ

独自 prelude を定義する際の制約は以下のとおりです。

1. パッケージパス末尾が `prelude` であること（例: `acme/core/prelude`）。
2. 中身は `pub export @pkg { ... }` のみ（直接 `pub` 定義を置かない）。
3. `prelude { ... }` 内で `import` / `test_import` や `as @alias` を書かない。

```tky.pkg
prelude {
  "acme/core/prelude"
}
```

## `internal/` パッケージ

`std/internal/*` などの `internal/` 配下パッケージは所属モジュール内部専用で、外部からは import できません。

## 次に読むページ

- [ターゲット別条件コンパイル](target-compilation.md) — Native と Wasm 実装を `tky.pkg` で安全に分岐する。
- [マニフェストリファレンス](../reference/manifest.md) — 全ディレクティブの仕様。
