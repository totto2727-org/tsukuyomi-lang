---
title: "コレクション（Array・Map・Set・Bytes・Slab）"
description: "単一シーケンス Array、CHAMP トライの Map/Set、Bytes、ゼロコピー Slab と全域 API の使い方を学びます。"
section: "言語ガイド"
sectionOrder: 2
group: "メモリと並行処理"
groupOrder: 5
order: 2
slug: "language/collections"
---

# コレクション（`Array`・`Map`・`Set`・`Bytes`・`Slab`）

Tsukuyomi は既定シーケンスを `Array a` に一本化しています。不変データ構造を標準とし、システム／FFI 用途に `Bytes` とゼロコピー `Slab` を備えます。

## `Array a` と安全なインデックス参照

- `@array.get arr idx` — `Option a` を返す
- `@array.set arr idx value` — `Option (Array a)` を返す
- `@array.getOr arr idx fallback` — 範囲外なら `fallback` を返す
- `@array.at arr idx` — `0 <= idx && idx < @array.len arr` の証明が必須（未証明時は `TKY-PROVE-001`）

```tky
pub fn sumHeadTail : Array Int -> Int
pub fn sumHeadTail xs =
  let first = @array.getOr xs 0 0
  let last =
    if @array.len xs > 0 then @array.getOr xs (@array.len xs - 1) 0
    else 0
  first + last
```

## 不変 `Map` と `Set`

`std/map` と `std/set` は純粋 Tsukuyomi 実装の 32-way CHAMP トライです。

```tky
pub fn countTags : Array String -> Map String Int
pub fn countTags tags =
  @array.fold (\m tag ->
    let cur = @map.getOr m tag 0
    @map.set m tag (cur + 1)
  ) (@map.empty ()) tags
```

キー型は `Eq` と `Hash` を満たす必要があり、生の `F32` / `F64` はキーにできません。

## `Bytes` と `Slab`

- **`Bytes`（`std/bytes`）**: 通信プロトコル・ハッシュ・シリアライズ向けバイト列。
- **`Slab Int`（`std/slab`）**: 64 バイト整列のゼロコピーバッファ（`IBSL v1`）。C/Rust/Go/Swift/Kotlin/JS/Wasm 間でコピーせずに受け渡せます。
- **`SlotSlab a`**: 純粋 Tsukuyomi 実装のジェネリック Slab。

ほかにも `std/deque`、`std/heap`、`std/graph` を提供しています。

## 次に読むページ

- [制御された可変性（`Mut`）](mutability.md) — 可変ビルダーの安全な使い方と freeze/thaw。
- [FFI 概要と `Slab`](../guides/ffi-overview.md) — ゼロコピー境界設計。
