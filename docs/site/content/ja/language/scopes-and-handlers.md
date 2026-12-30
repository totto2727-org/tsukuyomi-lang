---
title: "リソース管理（Scope）と Effect Handler"
description: "Scope による LIFO 順での確実な解放（acquireRelease / ensuring / onInterrupt）と、ワンショット Effect Handler（handle）を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "Effect とエラー処理"
groupOrder: 4
order: 3
slug: "language/scopes-and-handlers"
---

# リソース管理（`Scope`）と Effect Handler

長時間稼働するアプリケーションでは、エラーの発生や Fiber の中断が起きても、確保したリソースを確実に解放する必要があります。Tsukuyomi では、`Scope` によるリソース管理とワンショット Effect Handler（`handle`）でこれを安全に扱います。

## `Scope` による LIFO 順での確実な解放

`scoped layer` は内部で `Scope`（`@scope.acquireRelease`・`ensuring`・`onInterrupt`）を使っています。正常終了・`raise`・中断のいずれの経路でスコープを抜けても、ファイナライザが取得とは逆の順（LIFO）で必ず実行されます。

```tky,ignore
pub fn withTempWorkspace : (String -> a ! [IoError] with { Fs }) -> a ! [IoError] with { Fs }
pub fn withTempWorkspace action =
  let dir = @fs.mkdtemp "/tmp/tky-work-XXXXXX"
  @scope.ensuring
    (\() -> action dir)
    (\() -> (@fs.removeAll dir) |> catch | IoError { message = _ } -> ())
```

## ワンショット Effect Handler（`handle`）

Tsukuyomi の `handle` で扱えるのは、**1 回だけ再開できる継続（ワンショット／末尾再開継続）のみ**です。同じ継続を 2 回以上再開しようとすると、コンパイル時に `TKY-EFF-004` エラーになります。

```tky,ignore
pub effect Ask a {
  ask : Unit -> a
}

pub fn runWithEnv : a -> (Unit -> b with { Ask a }) -> b
pub fn runWithEnv value thunk =
  handle thunk () with
    | Ask.ask () resume -> resume value
```

## 継続の再開を 1 回に制限する理由

ワンショット継続はスタックレスな `CoroFrame` や Perceus 参照カウントと無理なく噛み合い、フレームの複製コストや `Scope` リソースの二重解放を避けられます。複数回再開するような非決定性計算が必要な場合は、`examples/quote_nondet_demo` のように `@quote.Expr` を活用してください。

## よくある落とし穴

- `resume` をコレクションに保存したり、複数回呼んだりすることはできません（`TKY-EFF-004`）。
- 普段の依存性注入には `capability` と `layer` を使い、`handle` は局所的なインタプリタや制御フローの差し替えに使ってください。

## 次に読むページ

- [Perceus RC と Copy-on-Write](memory-model.md) — GC を使わない決定論的なメモリ管理。
- [スタックレス Fiber と Structured Concurrency](concurrency.md) — `Scope` と連動する Structured Concurrency。
