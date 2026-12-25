---
title: "メモリ管理・コレクション・並列配列"
description: "GC 一時停止なしの自動メモリ解放、不変既定の Array / Map / Set、O(1) freeze / thaw、std/array のデータ並列プリミティブ。"
section: "言語仕様"
order: 5
slug: "memory-and-collections"
---

# メモリ管理・コレクション・並列配列

Tsukuyomi は GC の一時停止がなく、すべてのヒープ値が最後の参照の終了時に決定的かつ安全に解放されます。通常は不変コレクションを使い、局所的な構築だけ `Mutable*` を使って O(1) で不変値へ変換します。

## 不変デフォルトの `Array` / `Map` / `Set` {#immutable}

`Array`・`Map`・`Set`・`List` は不変ですが、他に参照が残っていない（単独所有の）ときは余計なコピーをせずにその場で更新されます。

```tky
pub fn updateScores : Unit -> (Int, Int)
pub fn updateScores () =
  let scores = @array.fromList [10, 20, 30]
  let updated = @array.set scores 1 99
  let flags = @map.set (@map.empty ()) "ready" true
  let tags = @set.add (@set.empty ()) "v1"
  let hasReady = @map.getOr flags "ready" false
  let tagCount = @set.len tags
  (@array.get updated 1, if hasReady then tagCount else 0)
```

| 型 / 名前空間 | 主な操作 |
| --- | --- |
| `Array a`（`@array`） | `empty`, `fromList`, `toList`, `len`, `get`, `getOpt`, `push`, `set`, `slice`, `concat`, `map`, `fold`, `filter` |
| `Map k v`（`@map`） | `empty`, `len`, `has`, `getOr`, `getOpt`, `set`, `remove`, `keys`, `values`, `entries`, `toList`, `fromList` |
| `Set a`（`@set`） | `empty`, `len`, `has`, `add`, `remove`, `union`, `diff`, `fromList`, `toList`, `toArray` |
| `List a`（`@list`） | `len`, `get`, `map`, `fold` |
| `String`（`@str`） | `concat`, `len`, `byteAt`, `slice`, `fromByte`, `parseInt`, `contains`, `startsWith`, `endsWith`, `trim`, `split` |

## リークゼロの自動検査 {#leak-check}

`tky test` の終了時には未解放の割り当てが残っていないかが自動で検査されます。アプリ内からも `@rt.liveAllocations` や `@rt.cowReuses` で再利用状況を確認できます。

```tky
let before = @rt.cowReuses ()
let arr = @array.fromList [1, 2, 3]
let arr2 = @array.set arr 1 99
let _ = @test.assertEq (@array.get arr2 1) 99
let _ = @test.assertTrue (@rt.cowReuses () >= before)
```

## Fiber ローカル `Mutable*` と O(1) `freeze` / `thaw` {#mutable}

パーサやビルダーなど局所的に大量の追加が必要な箇所では、`MutableArray` / `MutableMap` / `MutableSet` / `MutableBuffer` を使います。これらは `@fiber_local` のため別 Fiber へ漏れる心配がなく、作業後は `toArray` / `toMap` / `toSet` / `toString` で O(1) 相当の不変変換（freeze）を行い、`fromArray` / `fromMap` / `fromSet` / `fromString` で再度可変化（thaw）できます。

```tky
pub fn joinLines : Array String -> String
pub fn joinLines lines =
  let buf = @mutableBuffer.withCapacity 64
  let _ = @array.fold (\idx line ->
    let _ = if idx > 0 then @mutableBuffer.pushByte buf 10 else ()
    let _ = @mutableBuffer.pushStr buf line
    idx + 1
  ) 0 lines
  let out = @mutableBuffer.toString buf
  let _ = @mutableBuffer.clear buf
  out

pub fn buildAndFreeze : Unit -> Array Int
pub fn buildAndFreeze () =
  let mutArr = @mutableArray.withCapacity 4
  let _ = @mutableArray.push mutArr 10
  let _ = @mutableArray.push mutArr 20
  let frozen = @mutableArray.toArray mutArr
  let _ = @mutableArray.clear mutArr
  frozen
```

| 型 / 名前空間 | freeze（不変へ） | thaw（可変へ） | 用途 |
| --- | --- | --- | --- |
| `MutableArray a`（`@mutableArray`） | `toArray` | `fromArray` | 要素の蓄積後に `Array` へ確定 |
| `MutableMap k v`（`@mutableMap`） | `toMap` | `fromMap` | 重複排除や集計テーブル |
| `MutableSet a`（`@mutableSet`） | `toSet` | `fromSet` | 訪問済み集合 |
| `MutableBuffer`（`@mutableBuffer`） | `toString` | `fromString` | 文字列・バイト列ビルダー |

> [!TIP]
> 確定後に `@mutable*.clear` を呼ぶと、不要なバッファを即座に返却できます。Fiber 間で安全に共有したい値は `toArray` 等で不変値にするか、`@ref` / `@queue` / `@deferred` / `@semaphore` を使ってください。

## データ並列配列（`std/array`） {#parallel-array}

`std/array` は大きな配列の生成・変換をマルチワーカーへ自動分割する `parallelFill`、`parallelMap`、`parallelMapWithIndex` を提供します。チャンク幅を指定する `*Chunked` 版もあります。

```tky
pub fn computeSquares : Int -> Array Int
pub fn computeSquares n =
  let base = @array.parallelFill n (\i -> i + 1)
  let squared = @array.parallelMap (\x -> x * x) base
  @array.parallelMapWithIndex (\i v -> v + i) squared
```

```sh
TKY_WORKERS=4 tky run examples/parallel_demo
```

| 関数 | 役割 |
| --- | --- |
| `@array.parallelFill n f` | `0..n-1` を並列に計算して配列を生成 |
| `@array.parallelMap f arr` | 配列の各要素を並列変換 |
| `@array.parallelMapWithIndex f arr` | インデックス付きで並列変換 |
| `@array.parallelFillChunked` / `parallelMapChunked` / `parallelMapWithIndexChunked` | チャンクサイズを明示して並列実行 |

> [!WARNING]
> 並列コールバック内では `@fiber_local` 値をキャプチャできません（コンパイル時に `TKY-TYPE-007` で拒否されます）。
