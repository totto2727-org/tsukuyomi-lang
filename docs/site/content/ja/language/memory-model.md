---
title: "Perceus RC と Copy-on-Write"
description: "GC の一時停止や借用注釈、unsafe ブロックを使わずにメモリを管理する Perceus 参照カウント、Copy-on-Write 再利用、@fiber_local による隔離を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "メモリと並行処理"
groupOrder: 5
order: 1
slug: "language/memory-model"
---

# Perceus RC と Copy-on-Write

Tsukuyomi は決定論的にメモリを管理するため、GC による一時停止も借用注釈も不要です。ユーザーコードに `unsafe` ブロックを書く必要もありません。

## Perceus 参照カウントの 3 状態

ヒープ割り当ては、次の 3 状態で管理されます。

- **`TKY_SHARED_LOCAL`**: 単一 Fiber 内に閉じている間の非原子参照カウント。
- **`TKY_SHARED_ATOMIC`**: Fiber 境界を越えたタイミングで自動昇格される原子参照カウント。
- **`TKY_SHARED_IMMORTAL`**: 参照カウント操作を行わない静的定数・リテラル。

最後の参照が外れた瞬間にメモリが即座に解放されます。

## Copy-on-Write（`rc == 1` のインプレース再利用）

`@array.set` や `@array.push` は、`rc == 1`（単独所有）であればメモリをその場で書き換えます。他の参照と共有されている場合だけコピーが発生します。

```tky
pub fn bumpFirst : Array Int -> Array Int
pub fn bumpFirst xs =
  match @array.get xs 0 with
    | Some v ->
      match @array.set xs 0 (v + 1) with
        | Some next -> next
        | None -> xs
    | None -> xs
```

## フラットな値レイアウト

4 段階の単相化とレイアウト最適化により、不要なヒープ確保を抑えます。

- 48 バイト以下のレコードと 24 バイト以下の非再帰 Enum は、値としてインライン保持されます。
- 固定幅数値の `Array` は 1・2・4・8 バイト単位で隙間なく格納されます。
- 参照を含まない POD（Plain Old Data）値は、参照カウントの走査対象から外れます。

## メモリリークがないかの検証（`TKY_RT_STATS=1`）

```sh
TKY_RT_STATS=1 tky run .
```

実行終了時に `live_allocations == 0` であることを確認できます。同じ統計情報は、テストコード内から `RtStats` Capability を通じても取得できます。

## `@fiber_local` によるデータ競合の防止

`MutableArray` / `MutableBuffer` / `MutableMap` / `MutableSet` などの可変型は `@fiber_local` です。Fiber 境界を越えて渡そうとすると `TKY-TYPE-007` でコンパイルエラーになり、インラインでの抑制はできません（`TKY-CHECK-006`）。

## 次に読むページ

- [コレクション（Array・Map・Set・Bytes・Slab）](collections.md) — 不変コンテナとコピーなしで受け渡せるバッファの使い分け。
- [Mut による可変性の制御](mutability.md) — `@mut.withLocalMut` で純粋なインターフェースを保つ。
