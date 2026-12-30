---
title: "Quoting（Expr t）と comptime"
description: "ホスト実行 proc_macro を使わず、型指向の @quote.Expr と段階的 comptime 評価で安全なメタプログラミングを行います。"
section: "言語ガイド"
sectionOrder: 2
group: "精化型とメタプログラミング"
groupOrder: 6
order: 3
slug: "language/quoting-and-comptime"
---

# Quoting（`Expr t`）と `comptime`

コンパイル時に FS やネットワークへ触れるホスト proc_macro の代わりに、Tsukuyomi は型付き **Quoting（`@quote.Expr t`）** と **段階的 `comptime` 評価** を採用しています。

## 型指向の自動クォート

引数型が `comptime @quote.Expr t` の場合、呼び出し元の式をコンパイル時に型検証済み AST として捕捉します。

```tky,ignore
pub fn view :
  comptime @quote.Expr (model -> @ui.UiNode) ->
  @ui.ReactiveScope ->
  @ui.ReadSignal model ->
  @ui.TemplatePlan
```

`std/ui` の `@ui.view` はこの仕組みでビューの静的骨格をコンパイル時に抽出し、非静的な構造をランタイムフォールバックなしでコンパイルエラーにします。

## proc_macro を採らない理由

- **再現性**: コンパイルが純粋・決定的・キャッシュ可能のまま保たれる。
- **型安全**: クォート対象が展開前に期待型 `t` で検査される。
- **マルチターゲット共通**: Native LLVM / `wasm-jspi` / `wasm-cm` で同一動作する。

## 関連デモ

- `examples/lang_core_quote_demo`: 閉じた匿名レコード・`@quote.Expr`・`comptime`・`@simd`
- `examples/quote_nondet_demo`: `Expr t` による純粋な非決定性探索

## 次に読むページ

- [UI アーキテクチャ（`std/ui`）](../guides/ui-architecture.md) — `comptime @ui.view` によるゼロ VDOM 描画。
- [CLI アプリ開発](../guides/cli-apps.md) — 実践ガイドへ進む。
