---
title: "Perceus RC・コレクション・SIMD"
description: "Perceus アトミック参照カウント、rc == 1 COW、不変デフォルトコレクションと Mutable*、ポータブル 128-bit @simd。"
section: "言語仕様"
order: 5
slug: "perceus-and-collections"
---

# Perceus RC・コレクション・SIMD

Tsukuyomi は GC 一時停止を排し、**Perceus アトミック参照カウント（RC）** とコンパイラによる決定的解放、および参照カウント 1 時の **in-place Copy-on-Write（COW）** を採用しています。

## Perceus RC とリークゼロ検査 {#perceus-rc}

すべてのヒープオブジェクトはスレッドセーフなアトミック RC ヘッダを持ち、最後の参照がドロップされた時点で即座に解放されます。`tky test` およびランタイム終了時にはグローバル生存アロケーション数（`tky_live_allocations()`）が検査され、リークが残っている場合は `PERCEUS RC LEAK` として検出されます。

| 関数 | 役割 |
| --- | --- |
| `@rt.liveAllocations ()` | 現在の生存ヒープ割り当て数を返す |
| `@rt.cowReuses ()` | `rc == 1` でインプレース再利用された COW 回数を返す |

```tky
let before = @rt.liveAllocations ()
let reusesBefore = @rt.cowReuses ()
let arr = @array.fromList [1, 2, 3]
let arr2 = @array.set arr 1 99
let _ = @test.assertEq (@array.get arr2 1) 99
let reusesAfter = @rt.cowReuses ()
let _ = @test.assertTrue (reusesAfter >= reusesBefore)
let _ = before
```

> [!NOTE]
> ランタイム RC 遷移の安全性は `specs/runtime_perceus_rc.fsl`（FSL 5）で形式検証されています。

## 不変デフォルトコレクションと COW {#immutable-collections}

アプリケーションコードでは不変コレクション（`Array`・`Map`・`Set`・`List`）を既定として使います。`rc == 1` の場合はコピーを避けてインプレース更新されます。

| 型 / 名前空間 | 主な操作 |
| --- | --- |
| `Array a`（`@array`） | `empty`, `fromList`, `toList`, `len`, `get`, `getOpt`, `push`, `set`, `slice`, `concat`, `map`, `fold`, `filter` |
| `Map k v`（`@map`） | `empty`, `len`, `has`, `getOr`, `getOpt`, `set`, `remove`, `keys`, `values`, `entries`, `toList`, `fromList` |
| `Set a`（`@set`） | `empty`, `len`, `has`, `add`, `remove`, `union`, `diff`, `fromList`, `toList`, `toArray` |
| `List a`（`@list`） | `len`, `get`, `map`, `fold` |
| `String`（`@str`） | `concat`, `len`, `byteAt`, `slice`, `fromByte`, `parseInt`, `contains`, `startsWith`, `endsWith`, `trim`, `split` |

## 明示的な可変コレクション（`Mutable*`） {#mutable-collections}

パーサやビルダーなど局所的な高性能構築が必要な場面でのみ、明示的な `Mutable*` 型を利用します。

| 型 / 名前空間 | 主な操作 | 用途 |
| --- | --- | --- |
| `MutableArray a`（`@mutableArray`） | `new`, `withCapacity`, `len`, `get`, `set`, `push`, `pop`, `clear`, `toArray`, `fromArray`, `toList`, `fromList` | 蓄積後に不変 `Array` へ変換 |
| `MutableMap k v`（`@mutableMap`） | `new`, `len`, `has`, `getOr`, `getOpt`, `set`, `remove`, `clear`, `keys`, `values`, `toMap`, `fromMap` | 重複排除や集計テーブル |
| `MutableSet a`（`@mutableSet`） | `new`, `len`, `has`, `add`, `remove`, `clear`, `toSet`, `fromSet`, `toList` | 訪問済み集合 |
| `MutableBuffer`（`@mutableBuffer`） | `new`, `withCapacity`, `len`, `byteAt`, `pushByte`, `pushStr`, `slice`, `clear`, `toString`, `fromString` | 文字列・バイト列ビルダー |
| `Ref`（`@ref`） | `new`, `get`, `set`, `inc` | ファイバ間共有の原子整数カウンタ |

> [!TIP]
> 局所ビルダーで `Mutable*` を確保し、`toString` や `toArray` で不変値へ確定させた後に `@mutable*.clear` を呼ぶと、保持参照の循環や残留を避けてメモリを即座に返却できます。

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
```

## ポータブル 128-bit SIMD（`@simd` と `compiler/simd_opt`） {#simd}

数値計算やバッファ処理向けに、標準ライブラリ `std/simd`（`@simd`）とコンパイラ最適化パス `compiler/simd_opt` がポータブルな 128-bit SIMD 基盤を提供します。

| モジュール | 役割 |
| --- | --- |
| `std/simd/types.tky`・`bits.tky` | 128-bit ベクトル型とビット演算 |
| `std/simd/int_ops.tky`・`float_ops.tky`・`ieee754.tky` | 整数・浮動小数点（IEEE 754）レーン演算 |
| `std/simd/kernels.tky` | 代表的数値カーネル |
| `compiler/simd_opt/strip_mine.tky` | スカラーループのストリップマイニング |
| `compiler/simd_opt/autovec.tky` | 自動ベクトル化パス |
| `compiler/simd_opt/c11_emit.tky` | C11 / Cranelift 向けコード生成 |
| `compiler/simd_opt/wasm_simd.tky` | Wasm SIMD 命令（プレフィックス `0xFD`）直接出力 |

境界違反は組み込みエラー `SimdBoundsError`（内部タグ `900007`）として型安全に報告されます。

> [!WARNING]
> マルチスレッドで共有する可変状態には `Mutable*` を直接晒さず、`@ref`、`@deferred`、`@queue`、`@semaphore` の同期プリミティブを使用してください。
