---
title: "Import・prelude・pub export"
description: "既定のエイリアス規則、TKY-LINT-016、std/prelude、カスタム prelude パッケージ、pub export の仕様を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "モジュールとパッケージ"
groupOrder: 3
order: 2
slug: "language/imports-and-prelude"
---

# Import・prelude・pub export

Tsukuyomi には暗黙のワイルドカード import がありません。外部のシンボルは `@alias.sym` と明示的に修飾するか、`prelude` パッケージ経由で `pub export` されたものだけが無修飾で使えます。

## 既定エイリアスと `TKY-LINT-016`

`"std/http"` を import すると、末尾のセグメントがそのまま既定エイリアス `@http` になります。`as @custom` は、名前が衝突するときだけ指定してください。

```tky.pkg
import {
  "std/math/spatial"
  "std/math/stats"
  "acme/app/json" as @app_json
  "std/json"
}
```

`"std/json" as @json` のように既定と同じ名前を書き直すと、冗長なエイリアスとして `TKY-LINT-016`（`no-redundant-alias`）警告が出ます。

## 既定の `std/prelude`

すべてのパッケージでは、`std/prelude` が暗黙に有効になります。

- `Option`, `None`, `Some`（`std/option`）
- `Result`, `Ok`, `Err`（`std/result`）
- `Nullable`, `Null`, `Value`（`std/nullable`）
- `Nullish`, `Present`（`std/nullish`）

`prelude { ... }` に `"std/prelude"` を重ねて書くと、`TKY-LINT-021` 警告が出ます。

## `pub export` による再公開

`using` や `pub using` は用意されていません。シンボルの再公開は `pub export @alias { ... }` でのみ行えます。

```tky,ignore
pub export @option {
  Option,
  None,
  Some,
}
```

`tky doc` は `pub export` の内容を `/api/` の **Re-exports** セクションに出力します。

## カスタム `prelude` パッケージ

独自の prelude を定義するときは、次のルールを守ってください。

1. パッケージパスの末尾を `prelude` にする（例: `acme/core/prelude`）。
2. パッケージ内に置くのは `pub export @pkg { ... }` だけにする（`pub` 定義を直接書かない）。
3. `prelude { ... }` の中に `import` / `test_import` や `as @alias` を書かない。

```tky.pkg
prelude {
  "acme/core/prelude"
}
```

## `internal/` パッケージ

`std/internal/*` など `internal/` 配下のパッケージは、そのモジュール内部専用です。外部のモジュールからは import できません。

## 次に読むページ

- [ターゲット別の条件コンパイル](target-compilation.md) — Native と Wasm の実装を `tky.pkg` で安全に切り替える。
- [マニフェストリファレンス（tky.mod & tky.pkg）](../reference/manifest.md) — 全ディレクティブの仕様。
