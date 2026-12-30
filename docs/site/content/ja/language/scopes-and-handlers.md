---
title: "リソース安全（Scope）と代数的ハンドラ"
description: "Scope による厳密 LIFO 解放（acquireRelease / ensuring / onInterrupt）とワンショット handle を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "Effect とエラー処理"
groupOrder: 4
order: 3
slug: "language/scopes-and-handlers"
---

# リソース安全（`Scope`）と代数的ハンドラ

長時間稼働するアプリでは、エラー送出や Fiber 中断が起きても確実にリソースを解放する必要があります。Tsukuyomi は構造化 `Scope` とワンショット代数的エフェクトハンドラ（`handle`）でこれを保証します。

## `Scope` による厳密 LIFO 解放

`scoped layer` は内部で `Scope`（`@scope.acquireRelease`、`ensuring`、`onInterrupt`）を使用しています。正常終了・`raise`・中断のいずれの経路でも、取得と逆順（LIFO）にファイナライザが必ず実行されます。

```tky,ignore
pub fn withTempWorkspace : (String -> a ! [IoError] with { Fs }) -> a ! [IoError] with { Fs }
pub fn withTempWorkspace action =
  let dir = @fs.mkdtemp "/tmp/tky-work-XXXXXX"
  @scope.ensuring
    (\() -> action dir)
    (\() -> (@fs.removeAll dir) |> catch | IoError { message = _ } -> ())
```

## ワンショット代数的ハンドラ（`handle`）

Tsukuyomi の `handle` は **ワンショット／末尾再開継続のみ** を許可します。同じ継続を 2 回以上再開するコードは `TKY-EFF-004` で静的に拒否されます。

```tky,ignore
pub effect Ask a {
  ask : Unit -> a
}

pub fn runWithEnv : a -> (Unit -> b with { Ask a }) -> b
pub fn runWithEnv value thunk =
  handle thunk () with
    | Ask.ask () resume -> resume value
```

## なぜワンショット限定なのか

ワンショット継続はスタックレス `CoroFrame` および Perceus RC と完全に整合し、フレーム複製によるコストや `Scope` リソースの二重解放を防ぎます。非決定性継続が必要な場合は `examples/quote_nondet_demo` のように `@quote.Expr` を利用します。

## よくある落とし穴

- `resume` をコレクションに保存したり複数回呼んだりすることはできません（`TKY-EFF-004`）。
- 日常の依存性注入には `capability` + `layer` を使い、局所インタプリタや制御フロー介入に `handle` を使ってください。

## 次に読むページ

- [Perceus RC と Copy-on-Write](memory-model.md) — GC なしの決定論的メモリ管理。
- [スタックレス Fiber と並行性](concurrency.md) — `Scope` と連動する構造化並行処理。
