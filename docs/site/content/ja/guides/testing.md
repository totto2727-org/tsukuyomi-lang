---
title: "単体・スナップショット・PBT テスト"
description: "同じディレクトリのテスト（*_test.tky / *_wbtest.tky）、スナップショット更新、std/pbt、tky test --bench と tky compare の使い方を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "テスト・形式検証"
groupOrder: 5
order: 1
slug: "guides/testing"
---

# 単体・スナップショット・PBT テスト

`tky test` は、単体テスト・スナップショットテスト・PBT・制約テストの自動合成・ベンチマークを 1 つのランナーに統合しています。

## 単体テストの記述

- `*_wbtest.tky`: 非公開関数にもアクセスできるホワイトボックステスト
- `*_test.tky`: 公開 API のみを検証するブラックボックステスト

```tky
pub fn clampZero : Int -> Int
pub fn clampZero n = if n < 0 then 0 else n

test "clampZero never returns negative values" =
  let _ = @test.assertEq (clampZero (-5)) 0
  let _ = @test.assertEq (clampZero 0) 0
  @test.assertEq (clampZero 12) 12
```

```sh
tky test .
tky test -k clampZero .
tky test --all .
```

## スナップショットテスト

```sh
tky test -u .
tky test --snapshot-upload .
```

保存先は `tky.pkg` の `snapshots { ... }` で設定します。

## PBT と契約テストの自動合成

`test_import` に `"std/pbt"` を追加すると、プロパティベーステスト（PBT）を記述できます。さらに `tky test` は、`where` / `requires` / `ensures` の制約を検証するテストを自動生成します（既定値は `--pbt-runs 32`）。

## ベンチマーク（`tky test --bench` & `tky compare`）

```sh
tky test --bench --save-baseline .
tky compare --baseline .
```

Go・MoonBit・Blood・Rust・Node.js (V8) を対象とした他言語比較ベンチマークは [tsukuyomi-benchmarks](https://github.com/totto2727-org/tsukuyomi-benchmarks) で公開しています。

## 次に読むページ

- [Oracle テスト・Mutation Testing・Sanitizer](oracles-and-sanitizers.md) — Mutation Testing・並行探索・ASan / TSan
- [FSL 5 による形式検証](formal-verification.md) — `*.fsl` モデル検証と適合テストの自動生成
