---
title: "Perceus RC と Copy-on-Write"
description: "GC 一時停止ゼロ・ボロー注釈ゼロ・unsafe ゼロを実現する Perceus 参照カウントと COW 再利用、@fiber_local 隔離を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "メモリと並行処理"
groupOrder: 5
order: 1
slug: "language/memory-model"
---

# Perceus RC と Copy-on-Write

Tsukuyomi は GC 一時停止なし・ボロー注釈なし・ユーザーコードの `unsafe` ゼロでメモリを決定論的に管理します。

## Perceus 参照カウントの 3 状態

ヒープ割り当ては以下の 3 状態で管理されます。

- **`TKY_SHARED_LOCAL`**: 単一 Fiber 内に閉じている間の非原子参照カウント。
- **`TKY_SHARED_ATOMIC`**: Fiber 境界を越えた際に自動昇格される原子参照カウント。
- **`TKY_SHARED_IMMORTAL`**: 参照カウント操作を行わない静的定数・リテラル。

最後の参照が外れた瞬間に即座に解放されます。

## Copy-on-Write（`rc == 1` インプレース再利用）

`@array.set` や `@array.push` は、`rc == 1`（単独所有）であればメモリをインプレース更新し、他から共有されているときのみコピーします。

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

4 段階単相化とレイアウト最適化により、不要なヒープ確保を避けます。

- 48 バイト以下のレコードおよび 24 バイト以下の非再帰 Enum は値としてインライン保持されます。
- 固定幅数値の `Array` は 1/2/4/8 バイト単位で密パックされます。
- 参照を含まない POD 値は RC 走査をスキップします。

## リークゼロ検証（`TKY_RT_STATS=1`）

```sh
TKY_RT_STATS=1 tky run .
```

`live_allocations == 0` を確認でき、テストコード内からも `RtStats` ケーパビリティで参照できます。

## `@fiber_local` による静的隔離

`MutableArray` / `MutableBuffer` / `MutableMap` / `MutableSet` などの可変型は `@fiber_local` です。Fiber 境界を越えて渡そうとすると `TKY-TYPE-007` で拒否され、インライン抑制はできません（`TKY-CHECK-006`）。

## 次に読むページ

- [コレクション（`Array`, `Map`, `Set`, `Bytes`, `Slab`）](collections.md) — 不変コンテナとゼロコピーバッファの使い分け。
- [制御された可変性（`Mut`）](mutability.md) — `@mut.withLocalMut` で純粋インタフェースを保つ。
