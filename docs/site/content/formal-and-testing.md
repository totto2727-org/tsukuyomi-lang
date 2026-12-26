---
title: "形式検証 (tky prove)・テスト"
description: "5 ステップ開発ワークフロー、todo プレースホルダ、.tky→*.fsl 同期 (TKY-FSL-001)、fslc 検証、tky test --gen、最小スコープ co-location、tky doc build --html のインライン SVG 状態図。"
section: "検証 & エコシステム"
order: 12
slug: "formal-and-testing"
---

# 形式検証 (`tky prove`)・テスト

Tsukuyomi では通常の単体テスト、プロパティベーステスト（PBT）、決定的並行テスト（`std/oracle`）、契約検証（`where` / `requires` / `ensures`）、隣接 `*.fsl` モデル同期（既定の `tky prove` が自動同期、CI は `--no-sync`）を同じソースツリーに並べて運用できます。

## 5 ステップ開発ワークフロー {#five-step-workflow}

状態機械を持つモジュールは次の 5 ステップで設計・検証します。状態機械を持たない純粋関数は **`1 -> 4 -> 5`** の短縮ルートを使えます。

1. **`.tky` に型・契約・`todo` を宣言**: `where` / `requires` / `ensures` と `todo`（または `todo "reason"`）を書き、型検査を通します。
2. **`tky prove` / `tky fsl sync`**: すでに `*.fsl` を持つパッケージのみ `TKY-SYNC` 管理ブロックを自動同期し、`fslc check`・`fslc verify` を実行します（純粋・無状態モジュールには一切作成しません。新規作成は明示的な **`tky fsl init`** / `--init-fsl`）。CI では読み取り専用の `--no-sync`（別名 `--check-sync`）を使い、乖離すると `TKY-FSL-001` で停止します。`tky check`・`tky build` は `*.fsl` やテストファイルを書き換えません。
3. **`fslc check` / `verify`**: 管理ブロック外に `action` / `invariant` / `reachable` を記述し、`fslc` で網羅検証します。
4. **`tky fsl test sync` & キャッシュ内制約合成**: 状態機械には `*_fsl_oracle_test.tky`（変更時に上書き・SHA-256 ヘッダ付き）と `*_fsl_adapter_test.tky`（`todo` 付きで初回のみ生成・以後は絶対上書きしない）の 2 ファイルに分離して同期します。実際の SQLite などを使う場合は、アダプターを `*_fsl_adapter_e2e_test.tky`、生成先を `*_fsl_oracle_e2e_test.tky` とし、`tky test --e2e` で実行します。同じ仕様に通常版と E2E 版を混在させると、同期は `TKY-FSL-003` で停止します。`where`/`requires`/`ensures` 制約テストはソースツリーを汚さず `_build/cache/synth_constraints/` に自動合成され、`tky test` / `tky coverage` 時に境界値優先＋関数名シード PRNG（既定 `--pbt-runs 32`）で実行されます（カバレッジ分母からは除外し、本体 `.tky` の実行行・分岐のみ計上）。
5. **実装・検証・100% カバレッジ**: すべての `todo` を実装に置き換え、`tky check --fix`、`tky prove`、`tky test`（既定でハッシュ一致時に `fslc` 起動と書き込みをスキップ、CI は `--no-sync` で `TKY-FSL-003`）、`tky test --enable-coverage` を通します。

```sh
tky prove examples/advanced_demo
fslc verify --engine explicit --deadlock error --vacuity error examples/advanced_demo/order_lifecycle.fsl
tky fsl test sync examples/advanced_demo
tky check --fix examples/advanced_demo
tky prove --no-sync examples/advanced_demo
tky test --no-sync examples/advanced_demo
```

## `todo` プレースホルダとリリースゲート {#todo}

実装前の関数や分岐には純粋で多相な `todo` / `todo "reason"` を置けます。

```tky
pub fn settleOrder : Int -> Int ! [RefinementError]
pub fn settleOrder orderId =
  todo "implement settlement transition"
```

- `tky check`・開発ビルド: 警告 **`TKY-TODO-001`** を出力します。
- 開発実行時: `unimplemented (todo) at <file>:<line>: <reason>` を表示し非ゼロ終了します。
- `tky build --release`: ネイティブ・Wasm とも **`TKY-TODO-001`** でビルドを失敗させます。

## 単体テスト（`*_test.tky` / `*_wbtest.tky`） {#unit-tests}

公開 API の検証は `*_test.tky`（黒箱）、内部ヘルパーの検証は `*_wbtest.tky`（白箱）に置きます。`tky test` は終了時に未解放メモリがないかも自動で検査します。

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

```sh
tky test .
tky test --gen .
tky test --mutate .
tky test --enable-coverage .
```

## プロパティベーステスト（`std/pbt`） {#pbt}

ランダム生成した入力で不変条件を繰り返し検証し、失敗時は最小の反例へ縮小して報告します。

```tky
let _ = @pbt.runLoop 100 (\i ->
  let ok = (i + 0) == i
  (ok, i + 1)
) 0
```

## 決定的並行テスト（`std/oracle`） {#oracle}

仮想クロックとタスクのインターリーブ探索で、通常テストでは再現しにくい競合バグを検出します。失敗時に発行される **`tky-oracle-sched:v1:`** トークンを使うと、まったく同じ実行順序をそのまま再現できます。

```tky
let token = @oracle.encodeScheduleToken 777 (@array.fromList [0, 1, 0])
-- "tky-oracle-sched:v1:777:0,1,0"

let res = @oracle.replaySchedule token initState tasks invariantFn
let _ = res
```

```tky
let cfg = @oracle.defaultSimConfig ()
let outcome = @oracle.exploreInterleavings cfg initState tasks invariantFn
let _ =
  match outcome with
    | @oracle.SimPassed count -> @test.assertTrue (count > 0)
    | @oracle.SimFailed failure -> @io.eprintln failure.replayToken
```

## 精化型・契約・`*.fsl` 同期（`tky prove`） {#prove}

`where`・`requires`・`ensures` で数値制約を書き、状態機械は隣接 `*.fsl` ファイルに `tky prove` で自動同期します（新規作成は `--init-fsl`、CI 読み取り専用チェックは `--no-sync` / `--check-sync`）。手書きの `action` / `invariant` / `reachable` は `TKY-SYNC` 管理ブロックの外側に保持されます。

```tky
pub type Amount = Int where self > 0 and self <= 1000000

fn debitBalance : Int -> Amount -> Int
  requires amount > 0 and amount <= 1000000
  requires balance >= amount
  ensures \next -> next >= 0 and next < balance
fn debitBalance balance amount =
  balance - amount

pub(all) type OrderStatus = Pending | Paid | Cancelled
```

```text
// TKY-SYNC:BEGIN OrderStatus
enum OrderStatus { Pending, Paid, Cancelled }
// TKY-SYNC:END OrderStatus

// 管理ブロック外に action / invariant / reachable を記述
```

```sh
tky prove examples/advanced_demo
tky prove --no-sync examples/advanced_demo
```

> [!WARNING]
> `.tky` の型定義と `*.fsl` の `TKY-SYNC` ブロックが食い違うと、`tky prove` は **`TKY-FSL-001`** で失敗します。

- **`requires` の実行時ガードと `--release` 検証**: 開発ビルド（`tky build` / `tky run` / `tky test` / `tky coverage` / `tkyx`）はすべての `requires` 関数入口へ軽量な実行時チェック（違反時に `<file>:<line>` と条件を表示して終了）を自動挿入します。`tky build --release` は静的証明を必須化し、未証明の内部呼び出しを **`TKY-PROVE-001`** で拒否します。全呼び出し元で証明済みかつ外部公開されない内部関数は入口チェックも除去され、外部境界（`main`・`--emit-header`・ライブラリ・Wasm エクスポート）には安全のため入口チェックを残します。`requires` / `ensures` / `where` 内から通常の純粋 `Bool` ヘルパー関数を呼ぶと、専用のキーワードなしで自動インライン展開（最大深さ 4、再帰・循環・副作用は安全側で未証明扱い）され、静的証明と最適化の両方に効きます。

## 最小スコープ co-location の配置指針 {#co-location}

仕様やテストは別ディレクトリに散らさず、対象コードに最も近い最小スコープへ隣り合わせて配置します（`feature` は一例であり固定粒度ではありません）。

| 規模・対象 | 推奨配置 |
| --- | --- |
| 1 つの型や関数の制約 | 本体 `.tky` にインラインの `where` / `requires` / `ensures` |
| 1 ファイル〜小モジュールの状態機械・テスト | 同じディレクトリに兄弟の `*.fsl` と `*_test.tky` / `*_wbtest.tky` |
| 小さなサブモジュール／パッケージ | パッケージ内に `*.fsl` と短い `README.md` を同梱 |
| 機能グループ／リポジトリ全体 | 循環依存を避けた最小包含パッケージ（リポジトリルートは全体整合モデルのみ） |

```text
my_pkg/
├── README.md                        # 公開 API と制約の要点
├── order.tky                        # 実装＋インライン requires / ensures / where
├── order_lifecycle.fsl              # TKY-SYNC 同期済み FSL 5 仕様
├── order_lifecycle_fsl_oracle_test.tky   # 自動生成 @oracle（ハッシュ変化時に上書き）
├── order_lifecycle_fsl_adapter_test.tky  # SUT 接続ブリッジ（初回のみ生成・上書きなし）
└── order_test.tky                   # 単体・tky test --gen・PBT・oracle テスト
```

## `tky doc build` / `tky doc dev` とインライン SVG 状態図 {#doc-diagrams}

`*.fsl` を含むパッケージに対して `tky doc build --html` を実行すると、3 カラム HTML API リファレンス内に状態遷移図がインライン `<svg>` として埋め込まれ、Mermaid および元 FSL ソースを `<details>` で展開できます。

```sh
tky doc build --html -o _build/doc .
tky doc dev -o _build/doc .
```

生成済み `std/` の API と `*.fsl` 図面は [`std/` API & `*.fsl` リファレンス](./api/index.html) から閲覧できます。
