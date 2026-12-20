---
title: "Effect・Layer・ファイバ並行性"
description: "行多相なエラー・ケーパビリティ (A ! E with R)、Layer / Scoped Layer の LIFO 解放、M:N ファイバ並行性、限定 multi-shot 継続。"
section: "言語仕様"
order: 4
slug: "effects-and-layers"
---

# Effect・Layer・ファイバ並行性

Tsukuyomi の関数型は戻り値型・型付きエラー集合・必要ケーパビリティ集合を 1 本のシグネチャ **`A ! E with R`** で表現します。内部表現には Evidence Passing を用い、ホットパスでのディスパッチオーバーヘッドを抑えます。

## 型付きエラー（`A ! [E]`、`raise` / `catch`） {#errors}

`pub error` で独自エラー型を定義し、戻り値型の `! [...]` に列挙します。エラーを投げない純粋関数は `! Never`（または省略）で表します。

```tky
pub error InitError { reason : String }
pub error TransientError { attempt : Int }

fn validatePort : Int -> Int ! [InitError]
fn validatePort port =
  if port <= 0 or port > 65535 then
    raise (InitError { reason = "port out of range" })
  else
    port

pub fn resolvePort : Int -> Int
pub fn resolvePort raw =
  validatePort raw
    |> catch
      | InitError { reason = _ } -> 8080
```

`catch` で特定のエラーを捕捉すると、型システムがそのエラーを行（`E`）から引き算します。

### 組み込みエラータグ一覧

| エラー型 | 内部タグ | 主な発生元 |
| --- | --- | --- |
| `RefinementError` | `900001` | `where` 精化型の境界デコード（`Type.decode`）失敗 |
| `IoError` | `900002` | `@io` / `@fs` / `@proc` の入出力・プロセス失敗 |
| `TsEvalError` | `900003` | `foreign ts`（埋め込み `expo/ibex`）実行エラー・CapSec 拒否 |
| `TimeoutError` | `900004` | `@clock.timeout` / `Effect.timeout` のタイムアウト |
| `SwiftBridgeError` | `900005` | `foreign swift` ブリッジ呼び出しエラー |
| `KotlinBridgeError` | `900006` | `foreign kotlin` ブリッジ呼び出しエラー |
| `SimdBoundsError` | `900007` | `@simd` レーン・スライス境界違反 |

## Capability と Layer（`effect layer` / `scoped layer`） {#layers}

外部依存や抽象インターフェースは `capability` で宣言し、`layer`・`effect layer`・`scoped layer` で実装を供給します。

- **`layer`**: 純粋なサービス構築
- **`effect layer`**: 構築時に型付きエラーや他ケーパビリティを使えるサービス構築
- **`scoped layer`**: `acquire` / `release` / `make` を備え、成功・エラー・キャンセルのいずれでも **厳密な LIFO 順** で解放

```tky
pub capability Trace {
  push : Int -> Unit ! Never,
  read : Unit -> Int ! Never
}

pub capability BaseConn {
  tag : Unit -> String ! Never
}

pub capability ChildRepo {
  query : Int -> String ! Never
}

pub scoped layer TraceLayer : Trace = {
  acquire = @ref.new 0,
  release = \_ -> (),
  make = \r -> {
    push = \d -> @ref.set r (@ref.get r * 10 + d),
    read = \_ -> @ref.get r
  }
}

pub scoped layer BaseConnLayer : BaseConn ! [InitError] with { Trace } = {
  acquire = (
    let _ = Trace.push 1
    "conn-1"
  ),
  release = \_ -> Trace.push 4,
  make = \h -> { tag = \_ -> h }
}

pub scoped layer ChildRepoLayer : ChildRepo ! [InitError] with { Trace, BaseConn } = {
  acquire = (
    let conn = BaseConn.tag ()
    let _ = Trace.push 2
    conn ++ "/repo"
  ),
  release = \_ ->
    let _ = BaseConn.tag ()
    Trace.push 3,
  make = \r -> {
    query = \id -> r ++ "#" ++ @int.toString id
  }
}
```

### `Layer.provideMerge` と `Effect.provide`

Layer の合成には `Layer.provideMerge` のパイプラインチェーンを使います。上記 `BaseConnLayer` と `ChildRepoLayer` を合成すると、取得は `1 -> 2`、解放は厳密な LIFO で `3 -> 4` の順に実行されます。

```tky
let repoLayer = BaseConnLayer |> Layer.provideMerge ChildRepoLayer
let result =
  (
    let _ = ChildRepo.query 42
    Trace.read ()
  )
    |> Effect.provide repoLayer
    |> Effect.provide TraceLayer
```

> [!IMPORTANT]
> `Layer.provideMerge` は依存先と提供先を 1 本ずつ明示的に注入し、解放順序を決定的に保ちます。

## スコープ・タイムアウト・リトライ {#scope-and-resilience}

| プリミティブ | 用途 |
| --- | --- |
| `@scope.acquireRelease` | 任意の acquire / release ペアを現在のスコープに登録 |
| `Effect.ensuring` / `@scope.ensuring` | 成功・失敗・中断を問わず終了処理を実行 |
| `Effect.onInterrupt` / `@scope.onInterrupt` | ファイバ中断時のみの補償処理を実行 |
| `@clock.timeout` / `Effect.timeout` | 期限超過時に子を中断して `TimeoutError`（`900004`）を送出 |
| `Effect.retry` + `@schedule` | `recurs` / `spaced` / `exponential` / `maxRetries` による再試行 |

組み込みケーパビリティとして `Io`（`@io`）、`Clock`（`@clock`）、`Fs`（`@fs`）、`Env`（`@env`）、`Proc`（`@proc`）が提供されています。

## M:N スタックフルファイバと同期プリミティブ {#fibers}

ネイティブランタイム（`crates/tky-runtime`、`libtky_rt.a`）は `mmap` ガードページと非ブロッキングタイマ最小ヒープを備えた M:N マルチコアファイバスケジューラを実装しています。環境変数 `TKY_WORKERS` でワーカースレッド数を指定できます。

```sh
TKY_WORKERS=4 ./_build/bin/tky run examples/parallel_demo
```

| 名前空間 | 主な関数 | 説明 |
| --- | --- | --- |
| `@fiber` | `zip`, `all`, `race`, `fork`, `join`, `yieldNow`, `workerId` | 構造化並行性（`race` は敗者を中断・`join` してから復帰） |
| `@deferred` | `make`, `succeed`, `await` | ファイバをパークさせる 1 回限り完了値 |
| `@queue` | `bounded`, `unbounded`, `offer`, `take`, `size` | バックプレッシャ付き境界/非境界キュー |
| `@semaphore` | `make`, `withPermits` | 同時実行数制御セマフォ |

> [!NOTE]
> スケジューラのウェイクアップ整合性は `specs/mn_scheduler_wakeup.tla`（TLA+）で、ファイバライフサイクルは `specs/runtime_fiber_lifecycle.fsl`（FSL 5）で検証されています。

## オプトイン限定 Multi-Shot 継続 {#multishot}

バックトラックや探索など複数回再開が必要な場面に限り、`multishot capability` と `handle` による選択的 CPS 変換を利用できます（POPL 2024 制御フロー線形性検査と Perceus RC 対応）。通常の単発エフェクトには一切の CPS オーバーヘッドがかかりません。

```tky
pub multishot capability Nondet {
  choose : List Int -> Int
}

fn tryChoices : List Int -> Int -> (Int -> List Int) -> List Int
fn tryChoices xs idx k =
  if idx >= @list.len xs then []
  else
    let res = k (@list.get xs idx)
    if @list.len res > 0 then res
    else tryChoices xs (idx + 1) k

pub fn solve : Unit -> List Int
pub fn solve () =
  handle (
    let a = Nondet.choose [3, 5, 7]
    let b = Nondet.choose [3, 5, 7]
    if a + b == 10 then [a, b] else []
  ) with
    | Nondet.choose xs k -> tryChoices xs 0 k
```
