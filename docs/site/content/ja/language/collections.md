---
title: "コレクション（Array・Map・Set・Bytes・Slab）"
description: "基本のシーケンス型 Array を中心に、CHAMP トライ実装の Map・Set、Bytes、コピーなしで受け渡せる Slab の使い方を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "メモリと並行処理"
groupOrder: 5
order: 2
slug: "language/collections"
---

# コレクション（`Array`・`Map`・`Set`・`Bytes`・`Slab`）

Tsukuyomi の標準シーケンス型は `Array a` に一本化されています。コレクションは不変データ構造が基本で、システムプログラミングや FFI の境界向けに `Bytes` とゼロコピーの `Slab` を用意しています。

## `Array a` と安全なインデックス参照

- `@array.get arr idx` — `Option a` を返します
- `@array.set arr idx value` — `Option (Array a)` を返します
- `@array.getOr arr idx fallback` — 範囲外なら `fallback` を返します
- `@array.at arr idx` — `0 <= idx && idx < @array.len arr` を静的に証明できる場合のみ呼び出せます（証明できない場合は `TKY-PROVE-001`）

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

`std/map` と `std/set` は、純粋な Tsukuyomi コードで実装された 32-way CHAMP トライです。

```tky
pub fn countTags : Array String -> Map String Int
pub fn countTags tags =
  @array.fold (\m tag ->
    let cur = @map.getOr m tag 0
    @map.set m tag (cur + 1)
  ) (@map.empty ()) tags
```

キーの型は `Eq` と `Hash` を実装している必要があります。生の `F32` / `F64` はキーにできません。

## `Bytes` と `Slab`

- **`Bytes`（`std/bytes`）**: 通信プロトコル・ハッシュ計算・シリアライズ向けのバイト列です。
- **`Slab Int`（`std/slab`）**: 64 バイト境界に整列したバッファ（`IBSL v1`）です。C・Rust・Go・Swift・Kotlin・JS・Wasm の各言語と、データをコピーせずに受け渡せます。
- **`SlotSlab a`**: 純粋な Tsukuyomi コードで実装されたジェネリック Slab です。

このほか、標準ライブラリには `std/deque`・`std/heap`・`std/graph` も含まれています。

## 次に読むページ

- [Mut による可変性の制御](mutability.md) — 可変ビルダーの安全な使い方と freeze / thaw。
- [FFI 概要とゼロコピー Slab](../guides/ffi-overview.md) — コピーを避ける FFI 境界の設計。
