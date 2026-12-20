---
title: "形式検証 (tky prove)・テスト"
description: "where 精化型、requires/ensures 契約と LIA ソルバー、FSL 5 flow、fsl-testgen、@pbt、@oracle/tear、変異テスト、AEL。"
section: "検証 & エコシステム"
order: 12
slug: "formal-and-testing"
---

# 形式検証 (`tky prove`)・テスト

Tsukuyomi は型検査の延長として **精化型・契約・状態機械検証** をコンパイラに内蔵し、さらに FSL 5・`fsl-testgen`・AEL・テスト実行系と密接に連携します。

## 精化型（`where`） {#refinements}

`where` 述語で値域を型に埋め込み、外部入力の境界では `<Type>.decode` を通して `RefinementError`（`900001`）で検証します。

```tky
pub type Amount = Int where self > 0 and self <= 1000000

pub fn safeDecode : Int -> Int ! [RefinementError]
pub fn safeDecode raw =
  Amount.decode raw
```

## 契約（`requires` / `ensures`）と LIA ソルバー {#contracts}

`compiler/prove` に実装された純粋 `.tky` の **Fourier-Motzkin 線形整数算術（LIA）ソルバー** が、`requires`（事前条件）と `ensures`（事後条件）を静的に証明し、反例が存在する場合は具体的なウィットネスを返します。

```tky
pub fn debitBalance : Int -> Amount -> Int
  requires balance >= amount
  ensures \next -> next >= 0 and next < balance
pub fn debitBalance balance amount =
  balance - amount
```

```sh
./_build/bin/tky prove examples/advanced_demo
```

## 状態機械 `flow` と FSL 5 {#flow-fsl}

`flow` 宣言は状態遷移グラフと不変条件を記述し、`tky prove` が FSL 5 形式仕様へトランスパイルして `fslc 5.3.0` で検証します。

```tky
pub(all) type OrderStatus = Pending | Paid | Cancelled

pub flow OrderLifecycle over OrderStatus =
  init Pending
  step pay : Pending -> Paid
  step cancel : Pending -> Cancelled
  terminal Paid, Cancelled
  invariant "paid_never_cancels" = not (canTransition Paid Cancelled)
```

ランタイム自身も `specs/` 配下に FSL 5 と TLA+ の形式仕様を持っています。

| 仕様ファイル | 検証対象 |
| --- | --- |
| `specs/runtime_fiber_lifecycle.fsl` | M:N ファイバの状態遷移とキャンセル安全性（FSL 5） |
| `specs/runtime_perceus_rc.fsl` | Perceus アトミック参照カウントと COW 遷移（FSL 5） |
| `specs/mn_scheduler_wakeup.tla` | マルチワーカー起床プロトコルのロストウェイクアップ防止（TLA+） |

### `fsl-testgen` による適合テスト生成

`ymm-oss/fsl-testgen`（`f800c5547d21e4a2d534e2ea3013bb56978b9fdf`）の Protocol 1 と連携し、FSL 5 モデルから実装への適合テスト（Model-Based Testing）を自動生成する構成を採用しています。

## テスト体系（ブラックボックス・`@pbt`・`@oracle`・変異テスト） {#testing}

| 層 | 仕組み | 役割 |
| --- | --- | --- |
| 単体 / 統合 | `*_test.tky`（公開 API）・`*_wbtest.tky`（内部） | `tky test` で実行し、終了時に Perceus RC リークゼロを検査 |
| マッチャ | `@test.assertEq` / `assertTrue`、`std/expect` | 読みやすいアサーションと構造化 `AssertionError` |
| プロパティベース | `@pbt` | ランダム入力生成と反例シュリンキングによる不変条件テスト |
| 決定的並行検証 | `@oracle`（`anomalyco/tear` 由来） | 仮想クロック・ファイバインターリーブ探索・スケジュールシュリンキング |
| 変異テスト | `tky test --mutate` | ソースへ人工的な変異を注入し、テストスイートの検出力を測定 |

```tky
test "debitBalance reduces balance monotonically" =
  let remaining =
    (
      let amt = Amount.decode 250
      debitBalance 1000 amt
    )
      |> catch
        | RefinementError { message = _ } -> -1
  @test.assertEq remaining 750
```

## AEL によるアーキテクチャ追跡 {#ael}

`.ael/` ディレクトリでは `totto2727-org/ael`（`10cfab29b5205755a65902305bdf5f796fd5d5ac`）を用いて、仕様・実装・検証・選択リンクブリッジ間の依存関係とカバー率を検査します。

```sh
AEL_NO_DAEMON=1 ael lock --no-daemon
AEL_NO_DAEMON=1 ael check --no-daemon --yes
```

> [!NOTE]
> `scripts/test.sh` では、lint 抑制属性ゼロ検査・Clippy・`cargo test`・`tky test .`・各 E2E ビルド（C11/Cranelift/Wasm/Ibex/Schema）・`nm` による不要ブリッジ非リンク検査・LSP・セルフホスト Wasm 検証・`ael check` を一括ゲートとして実行しています。
