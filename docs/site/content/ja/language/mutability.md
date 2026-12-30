---
title: "制御された可変性（Mut と Mutable*）"
description: "Mut ケーパビリティによる可変操作の追跡、@mut.withLocalMut での純粋化、Mutable* の O(1) freeze/thaw を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "メモリと並行処理"
groupOrder: 5
order: 3
slug: "language/mutability"
---

# 制御された可変性（`Mut` と `Mutable*`）

不変データは推論しやすい一方、文字列や配列を組み立てるループでは可変ビルダーが効率的です。Tsukuyomi は外部観測可能な可変性を `Mut` ケーパビリティで追跡し、局所スコープに閉じた可変操作は `@mut.withLocalMut` で純粋関数へ戻せます。

## `with { Mut }` を伴うヘルパー

`MutableArray`、`MutableBuffer`、`MutableMap`、`MutableSet`、`Ref` を操作する関数は `with { Mut }` を宣言します。

```tky
pub fn pushRangeLoop : Int -> Int -> MutableArray Int -> Unit with { Mut }
pub fn pushRangeLoop i n out =
  if i >= n then ()
  else
    let _ = @mutableArray.push out i
    pushRangeLoop (i + 1) n out
```

## `@mut.withLocalMut` で純粋関数に戻す

可変状態が外へ漏れない場合、`@mut.withLocalMut` で囲むことで公開シグネチャを純粋にできます。

```tky
pub fn joinDash : Array String -> String
pub fn joinDash parts =
  @mut.withLocalMut (\() ->
    let buf = @mutableBuffer.withCapacity 64
    let _ = @array.fold (\idx s ->
      let _ = if idx > 0 then @mutableBuffer.pushByte buf 45 else ()
      let _ = @mutableBuffer.pushStr buf s
      idx + 1
    ) 0 parts
    @mutableBuffer.toString buf)
```

可変ハンドルをスコープ外へ返したり、別 Fiber へ渡そうとするとコンパイル時に拒否されます。

## O(1) freeze / thaw

構築済みの `MutableArray` / `MutableMap` / `MutableSet` は、非共有状態であればコピーなしで O(1) に不変版へ変換できます。

## ベストプラクティス

- 可変ビルダーはヘルパー関数内に閉じ込め、公開 API では不変型を返してください。
- 並列処理と組み合わせる際は、`@fiber_local` の制約に従ってイミュータブルな値だけを受け渡してください。

## 次に読むページ

- [スタックレス Fiber と並行性](concurrency.md) — `Async` と構造化並行処理。
- [Perceus RC と Copy-on-Write](memory-model.md) — `@fiber_local` によるデータ競合防止。
