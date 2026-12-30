---
title: "FSL 5 による形式検証"
description: "同じディレクトリの *.fsl ファイルでの状態遷移モデル記述、tky prove、tky fsl test sync による適合テスト生成、SVG 図の自動出力を解説します。"
section: "実践ガイド"
sectionOrder: 3
group: "テスト・形式検証"
groupOrder: 5
order: 3
slug: "guides/formal-verification"
---

# FSL 5 による形式検証

`#tky` パッケージには **FSL 5**（`fslc` 5.5.0、`fsl-testgen` 0.2.1、`fsl-testgen-target-tky`）が同梱されています。実装コードと同じディレクトリに仕様モデルを置いて、そのままモデル検証を行えます。

## 最小モデル例（`door.fsl`）

```fsl
model Door {
  enum State { Closed, Open }
  state {
    var status : State = State.Closed
  }
  action open if status == State.Closed {
    status = State.Open
  }
  action close if status == State.Open {
    status = State.Closed
  }
  invariant validStatus = status == State.Closed || status == State.Open
}
```

## 5 ステップの検証ワークフロー

1. **モデル雛形の作成**: `tky fsl init .`（または `tky prove --init-fsl .`）
2. **不変条件と到達性の検証**: `tky prove .`（`TKY-SYNC` + `fslc 5.5.0`）
3. **適合テストの生成**: `tky fsl test sync .`（`*_fsl_oracle_test.tky` と `*_fsl_adapter_test.tky`）
4. **適合テストの実行**: `tky test .` で実装とモデルの整合性を検証
5. **状態遷移図の自動可視化**: `tky doc build` が `/api/` ページにインライン `<svg>` 図を生成

## AEL によるアーキテクチャ制約

`tsukuyomi-lang` リポジトリ自身も **AEL**（`.ael/system.k` + `ael check`）で設計制約とテストロックを自動検証しています。標準ライブラリの `std/` には **67 個の `*.fsl` モデル** が同梱されています。

## 次に読むページ

- [Effect TS からの移行](from-effect-ts.md) — `Effect<A, E, R>` と `Layer` の対応表
- [MoonBit からの移行](from-moonbit.md) — 構文・メモリ管理・ターゲットの比較
