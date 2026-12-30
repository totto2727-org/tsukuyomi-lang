---
title: "スタックレス Fiber と Structured Concurrency"
description: "Native と Wasm で共通の CoroFrame ベース M:N Fiber、@fiber.zip / all / race / fork / join / blocking、並列配列操作、Async Capability を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "メモリと並行処理"
groupOrder: 5
order: 4
slug: "language/concurrency"
---

# スタックレス Fiber と Structured Concurrency

Tsukuyomi の M:N Fiber は、Native LLVM と WebAssembly のどちらでも **スタックレス継続フレーム（`CoroFrame`）** 上で動作します。アセンブリによるスタック切り替えやガードページに頼りません。

## `with { Async }` による並行実行

Structured Concurrency の各プリミティブは、いずれも `Async` Capability を要求します。

```tky
pub fn computePair : Int -> (Int, Int) with { Async }
pub fn computePair n =
  @fiber.zip
    (\() -> n * 2)
    (\() -> n * 3)
```

主な `@fiber` API:

- `@fiber.zip`: 2 つの処理を並行実行し、両方の完了を待つ。
- `@fiber.all`: 複数のタスクを並行実行し、すべての結果をまとめて返す。
- `@fiber.race`: 最初に完了したタスクの結果を返し、残りのタスクをキャンセルする。
- `@fiber.fork` / `@fiber.join`: 子 Fiber の起動と完了待機。

## ブロッキング処理の分離（`@fiber.blocking`）

同期的な OS 呼び出しや重いディスク処理は、`@fiber.blocking` で専用の OS スレッドプールへ逃がすことで、ワーカースレッドの占有を防げます。同期 FFI 呼び出しにも、2〜10 ms をしきい値としたストール監視が働きます。

## 並列配列操作

```tky,ignore
pub fn doubleParallel : Array Int -> Array Int with { Async }
pub fn doubleParallel xs =
  @array.parallelMap (\x -> x * 2) xs
```

`Mutable*` 型は `@fiber_local` のため、Fiber 境界や並列配列操作へ持ち込むと `TKY-TYPE-007` でコンパイルエラーになります。

## 高レベルな同期プリミティブ（`std/concurrent`）

チャネルやセマフォ、ミューテックスといった同期プリミティブは、`std/concurrent` パッケージから利用します。

## 次に読むページ

- [篩型（Refinement Types）と契約](refinements-and-contracts.md) — 値域と事前・事後条件を静的に証明する。
- [Oracle テスト・Mutation Testing・Sanitizer](../guides/oracles-and-sanitizers.md) — `std/oracle` と `--sanitize=thread` でデータ競合を検出する。
