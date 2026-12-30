---
title: "Quoting（Expr t）と comptime"
description: "ホスト側でコードを実行する proc_macro を使わず、型情報に基づく @quote.Expr と comptime 評価で安全なメタプログラミングを行います。"
section: "言語ガイド"
sectionOrder: 2
group: "篩型とメタプログラミング"
groupOrder: 6
order: 3
slug: "language/quoting-and-comptime"
---

# Quoting（`Expr t`）と `comptime`

コンパイル時にファイルシステムやネットワークへアクセスできるホスト実行の `proc_macro` とは異なり、Tsukuyomi では型付きの **Quoting（`@quote.Expr t`）** と **`comptime` 評価** でメタプログラミングを行います。

## 型情報に基づく自動クォート

引数の型が `comptime @quote.Expr t` の場合、呼び出し側の式をコンパイル時に型検査済みの AST として受け取れます。

```tky,ignore
pub fn view :
  comptime @quote.Expr (model -> @ui.UiNode) ->
  @ui.ReactiveScope ->
  @ui.ReadSignal model ->
  @ui.TemplatePlan
```

`std/ui` の `@ui.view` はこの仕組みを使って、ビューの静的な骨格をコンパイル時に抽出します。実行時フォールバックは持たず、静的に解決できない構造はコンパイルエラーとして検出されます。

## `proc_macro` を採用しない理由

- **再現性**: コンパイル処理が純粋かつ決定論的に保たれ、結果のキャッシュも安全に効きます。
- **型安全**: クォートした式は、展開される前に期待型 `t` で検査されます。
- **マルチターゲット対応**: Native LLVM・`wasm-jspi`・`wasm-cm` のいずれのターゲットでも同じ挙動になります。

## 関連デモ

- `examples/lang_core_quote_demo`: 閉じた匿名レコード・`@quote.Expr`・`comptime`・`@simd`
- `examples/quote_nondet_demo`: `Expr t` による純粋な非決定性探索

## 次に読むページ

- [UI アーキテクチャ（std/ui）](../guides/ui-architecture.md) — `comptime @ui.view` による VDOM レスな描画。
- [CLI アプリ開発](../guides/cli-apps.md) — 実践ガイドへ進む。
