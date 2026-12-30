---
title: "Oracle テスト・Mutation Testing・Sanitizer"
description: "std/oracle による決定論的並行テスト、tky test --mutate、純粋 LLVM 計装の ASan / TSan、カバレッジ計測の使い方を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "テスト・形式検証"
groupOrder: 5
order: 2
slug: "guides/oracles-and-sanitizers"
---

# Oracle テスト・Mutation Testing・Sanitizer

通常の単体テストに加えて、並行処理の競合・テストの検出力・ネイティブ境界のメモリ異常を見つけるための 3 つの検証手段が標準で備わっています。

## 決定論的並行テスト（`std/oracle`）

`std/oracle` は Fiber のスケジュールを再現可能な順序で探索し、状態機械のモデルベーステスト（MBT）にも対応しています。失敗すると `tky-oracle-sched:v1:...` 形式の再現トークンが出力されるため、同じインタリービングを確実に再現できます。

## Mutation Testing（`tky test --mutate`）

演算子や分岐、定数を自動で書き換え、テストスイートが不具合をきちんと検出できるか調べます。

```sh
tky test --mutate .
tky test --mutate --max-mutants 50 --fail-fast .
```

## LLVM Sanitizer（`--sanitize=address|thread`）

外部の C コンパイラを使わずに、LLVM の計装だけで ASan / TSan を実行できます。

```sh
tky test --sanitize=address .
tky test --sanitize=thread .
tky build --sanitize=address .
```

`TKY_RT_STATS=1` を併用すれば、メモリ安全性と同時に Perceus でメモリリークがないこと（`live_allocations == 0`）も確認できます。

## カバレッジ計測（`tky coverage`）

```sh
tky test --enable-coverage .
tky coverage analyze .
tky coverage report .
```

## 次に読むページ

- [FSL 5 による形式検証](formal-verification.md) — `*.fsl` で状態遷移をモデル検証する
- [Effect TS からの移行](from-effect-ts.md) — Effect TS 経験者向けの対応ガイド
