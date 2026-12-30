---
title: "スタックレス Fiber と構造化並行処理"
description: "Native と Wasm で共通の CoroFrame M:N Fiber、@fiber.zip/all/race/fork/join/blocking、並列配列と Async を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "メモリと並行処理"
groupOrder: 5
order: 4
slug: "language/concurrency"
---

# スタックレス Fiber と構造化並行処理

Tsukuyomi の M:N Fiber は、Native LLVM と WebAssembly で完全に統一された **スタックレス継続フレーム（`CoroFrame`）** で動作します。アセンブリによるスタック切替や guard-page に依存しません。

## `with { Async }` による並行実行

構造化並行プリミティブはすべて `Async` ケーパビリティを要求します。

```tky
pub fn computePair : Int -> (Int, Int) with { Async }
pub fn computePair n =
  @fiber.zip
    (\() -> n * 2)
    (\() -> n * 3)
```

主な `@fiber` API:

- `@fiber.zip`: 2 つの処理を並行実行して両方の結果を待つ。
- `@fiber.all`: 複数タスクを並行実行し全結果を回収。
- `@fiber.race`: 最初に完了した結果を返し、残りをキャンセル。
- `@fiber.fork` / `@fiber.join`: 子 Fiber の生成と待機。

## ブロッキング処理の分離（`@fiber.blocking`）

同期 OS 呼び出しや重いディスク処理は `@fiber.blocking` で専用 OS プールへ逃がし、ワーカースレッドの占有を防ぎます。同期 FFI 呼び出しにも 2〜10 ms 閾値のストール監視があります。

## 並列配列操作

```tky,ignore
pub fn doubleParallel : Array Int -> Array Int with { Async }
pub fn doubleParallel xs =
  @array.parallelMap (\x -> x * 2) xs
```

`Mutable*` 型は `@fiber_local` のため、Fiber 境界や並列配列へ持ち込むと `TKY-TYPE-007` でコンパイルエラーになります。

## 高レベル同期プリミティブ（`std/concurrent`）

チャネル・セマフォ・ミューテックスなどは `std/concurrent` パッケージから利用します。

## 次に読むページ

- [精化型と契約](refinements-and-contracts.md) — 値域と事前／事後条件を静的に証明する。
- [決定的オラクルとサニタイザ](../guides/oracles-and-sanitizers.md) — `std/oracle` と `--sanitize=thread` で競合を検出する。
