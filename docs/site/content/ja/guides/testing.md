---
title: "単体・スナップショット・PBT テスト"
description: "同一ディレクトリテスト（*_test.tky / *_wbtest.tky）、スナップショット更新、std/pbt、tky test --bench と tky compare を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "テスト・形式検証"
groupOrder: 5
order: 1
slug: "guides/testing"
---

# 単体・スナップショット・PBT テスト

`tky test` は単体テスト・スナップショット・PBT・自動制約テスト合成・ベンチマークを単一ランナーに統合しています。

## 単体テストの記述

- `*_wbtest.tky`: 非公開関数にもアクセス可能（ホワイトボックス）。
- `*_test.tky`: 公開 API のみを検証（ブラックボックス）。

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

## PBT と契約テスト自動合成

`test_import` に `"std/pbt"` を追加して性質テストを記述できます。さらに `tky test` は `where` / `requires` / `ensures` に対する制約テストを `_build/cache/synth_constraints/` に自動合成します（既定 `--pbt-runs 32`）。

## ベンチマーク（`tky test --bench` & `tky compare`）

```sh
tky test --bench --save-baseline .
tky compare --baseline .
```

> [!NOTE]
> 旧ベンチマーク専用トップレベルコマンドは廃止され、`tky test --bench` と RunStore 統計比較 `tky compare` に統合されました。

## 次に読むページ

- [決定的オラクルとサニタイザ](oracles-and-sanitizers.md) — 変異テスト・並行探索・ASan/TSan。
- [FSL 5 による形式検証](formal-verification.md) — `*.fsl` モデル検証と適合テスト生成。
