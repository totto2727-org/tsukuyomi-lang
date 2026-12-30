---
title: "Mut による可変性の制御"
description: "Mut Capability による可変操作の追跡、@mut.withLocalMut での局所化、Mutable* の O(1) freeze / thaw を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "メモリと並行処理"
groupOrder: 5
order: 3
slug: "language/mutability"
---

# `Mut` による可変性の制御

不変データは挙動を追いやすい一方で、文字列や配列を繰り返し組み立てる処理では可変ビルダーを使う方が効率的です。Tsukuyomi では、外部から観測できる可変操作を `Mut` Capability で追跡しつつ、関数内部に閉じた可変操作は `@mut.withLocalMut` で純粋なシグネチャに収められます。

## `with { Mut }` を伴うヘルパー

`MutableArray`・`MutableBuffer`・`MutableMap`・`MutableSet`・`Ref` を操作する関数は、`with { Mut }` を宣言します。

```tky
pub fn pushRangeLoop : Int -> Int -> MutableArray Int -> Unit with { Mut }
pub fn pushRangeLoop i n out =
  if i >= n then ()
  else
    let _ = @mutableArray.push out i
    pushRangeLoop (i + 1) n out
```

## `@mut.withLocalMut` で純粋なシグネチャに戻す

可変状態が外へ漏れない場合、`@mut.withLocalMut` で囲めば公開シグネチャを純粋なまま保てます。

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

可変ハンドルをスコープ外へ返したり、別の Fiber へ渡したりしようとするとコンパイルエラーになります。

## O(1) の freeze / thaw

組み立て終えた `MutableArray`・`MutableMap`・`MutableSet` は、他から共有されていなければコピーせずに O(1) で不変版へ変換できます。

## ベストプラクティス

- 可変ビルダーはヘルパー関数内に閉じ込め、公開 API では不変型を返してください。
- 並列処理と組み合わせる際は、`@fiber_local` の制約に沿って不変な値だけを受け渡してください。

## 次に読むページ

- [スタックレス Fiber と Structured Concurrency](concurrency.md) — `Async` と Structured Concurrency。
- [Perceus RC と Copy-on-Write](memory-model.md) — `@fiber_local` によるデータ競合の防止。
