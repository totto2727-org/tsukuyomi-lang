---
title: "決定的オラクル・変異テスト・サニタイザ"
description: "std/oracle による決定的並行探索、tky test --mutate、純粋 LLVM ASan/TSan、カバレッジ計測を活用します。"
section: "実践ガイド"
sectionOrder: 3
group: "テスト・形式検証"
groupOrder: 5
order: 2
slug: "guides/oracles-and-sanitizers"
---

# 決定的オラクル・変異テスト・サニタイザ

通常の単体テストに加え、Tsukuyomi は並行競合・テスト網羅度・ネイティブ境界のメモリ異常を検出する 3 つの検証手段を標準で備えます。

## 決定的並行テスト（`std/oracle`）

`std/oracle` は Fiber のスケジュールを決定的に探索し、状態機械 MBT も支援します。失敗時には `tky-oracle-sched:v1:...` 再現トークンが出力されるため、同じインタリービングを確実に再現できます。

## 変異テスト（`tky test --mutate`）

演算子・分岐・定数を自動で変異させ、テストスイートが欠陥を検出できるか検査します。

```sh
tky test --mutate .
tky test --mutate --max-mutants 50 --fail-fast .
```

## LLVM サニタイザ（`--sanitize=address|thread`）

外部 C コンパイラを使わずに、純粋 LLVM 計装による ASan / TSan を実行できます。

```sh
tky test --sanitize=address .
tky test --sanitize=thread .
tky build --sanitize=address .
```

`TKY_RT_STATS=1` を併用すれば、メモリ安全性と同時に Perceus リークゼロ（`live_allocations == 0`）も確認できます。

## カバレッジ計測（`tky coverage`）

```sh
tky test --enable-coverage .
tky coverage analyze .
tky coverage report .
```

## 次に読むページ

- [FSL 5 による形式検証](formal-verification.md) — `*.fsl` で状態遷移をモデル検証する。
- [Effect TS からの移行](from-effect-ts.md) — Effect TS 経験者向けの対応ガイド。
