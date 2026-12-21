---
title: "Effect・Layer・ファイバ並行性"
description: "型付きエラー (A ! E with R)、capability と effect / scoped layer、Layer.provideMerge、Scope、ワンショット handle、Fiber、@fiber_local 境界検査。"
section: "言語仕様"
order: 4
slug: "effects-and-layers"
---

# Effect・Layer・ファイバ並行性

Tsukuyomi では「戻り値型・発生しうるエラー・必要な依存」を 1 つの型 **`A ! E with R`** に書きます。例外の見落としやリソースの解放漏れ、テスト時のモック差し替え漏れをコンパイル時に防げます。

## 型付きエラー（`raise` / `catch`） {#errors}

`pub error` でエラーを宣言し、`catch` で処理すると戻り値のエラー集合からその型が取り除かれます。

```tky
pub error InitError { reason : String }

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

組み込みエラーには `RefinementError`（`where` 境界検証）、`IoError`（入出力）、`TimeoutError`（期限超過）、`TsEvalError`（`foreign ts`）、`SwiftBridgeError`、`KotlinBridgeError`、`GoError`、`SimdBoundsError` があります。

## `capability` と `layer`（`effect` / `scoped`） {#layers}

外部依存は `capability` で定義し、実装を `layer`（純粋）・`effect layer`（失敗や他依存あり）・`scoped layer`（確保と厳密 LIFO 解放付き）で提供します。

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

### `Layer.provideMerge` で 1 本ずつ合成

依存先から提供先へ `.pipe(Layer.provideMerge(...))`（または `|>` パイプ）のチェーンでつなぎ、`Effect.provide` で注入します。確保は `1 -> 2`、解放は厳密な LIFO 順で `3 -> 4` になります。

```tky
let repoLayer =
  BaseConnLayer
    |> Layer.provideMerge ChildRepoLayer

let traceCode =
  (
    let _ = ChildRepo.query 42
    Trace.read ()
  )
    |> Effect.provide repoLayer
    |> Effect.provide TraceLayer
```

テストでは本番 Layer をモック Layer に差し替えるだけで、本体コードにテスト用分岐を持ち込まずに検証できます。

## `Scope`・タイムアウト・リトライ {#scope}

任意の確保・解放ペアは `@scope.acquireRelease` に登録でき、成功・エラー・中断のいずれでも逆順に解放されます。

```tky
pub fn withDeadline : Int -> (Unit -> Int ! [TimeoutError] with { Clock }) -> Int ! [TimeoutError] with { Clock }
pub fn withDeadline ms work =
  @clock.timeout ms work
```

| プリミティブ | 役割 |
| --- | --- |
| `@scope.acquireRelease` | 現在の `Scope` へ確保・解放処理を登録 |
| `Effect.ensuring` / `@scope.ensuring` | 成功・失敗・中断を問わず終了処理を実行 |
| `Effect.onInterrupt` / `@scope.onInterrupt` | 中断時のみの補償処理を実行 |
| `@clock.timeout` / `Effect.timeout` | 期限超過時に子を中断して `TimeoutError` |
| `Effect.retry` + `@schedule` | `recurs` / `spaced` / `exponential` による再試行 |

標準の組み込みケーパビリティとして `Io`（`@io`）、`Clock`（`@clock`）、`Fs`（`@fs`）、`Env`（`@env`）、`Proc`（`@proc`）が使えます。

## ワンショット限定継続（`handle`） {#one-shot-handle}

`handle` の継続 `k` は最大 1 回まで再開でき、状態注入や軽量な DSL 解釈に使えます。複数回の再開は静的に拒否されます。

```tky
pub capability Ask {
  get : Unit -> Int
}

pub fn withAnswer : Unit -> Int
pub fn withAnswer () =
  handle (
    let x = Ask.get ()
    x + 10
  ) with
    | Ask.get _ k -> k 32
```

## `Fiber` 並行性と `@fiber_local` 境界検査 {#fibers}

軽量なスタックフル `Fiber` を使って並行処理を書けます。環境変数 `TKY_WORKERS` でワーカー数を調整できます。

```sh
TKY_WORKERS=4 tky run examples/parallel_demo
```

```tky
pub fn fetchPair : Unit -> (Int, Int)
pub fn fetchPair () =
  @fiber.zip (\() -> 20 + 1) (\() -> 20 + 1)
```

| 名前空間 | 主な関数 | 説明 |
| --- | --- | --- |
| `@fiber` | `zip`, `all`, `race`, `fork`, `join`, `yieldNow`, `workerId` | 構造化並行性（`race` は敗者を停止・待機して復帰） |
| `@deferred` | `make`, `succeed`, `await` | 1 回限り完了値 |
| `@queue` | `bounded`, `unbounded`, `offer`, `take`, `size` | バックプレッシャ付きキュー |
| `@semaphore` | `make`, `withPermits` | 同時実行数の制限 |

`MutableArray` / `MutableBuffer` / `MutableMap` / `MutableSet` とユーザー定義の `@fiber_local` 型は、Fiber をまたぐキャプチャや返却が `TKY-TYPE-007` でコンパイルエラーになります。

```tky
-- 推奨: Fiber 境界では不変値へ変換してから渡す
let buf = @mutableBuffer.new ()
let _ = @mutableBuffer.pushStr buf "ready"
let msg = @mutableBuffer.toString buf
let f = @fiber.fork (\() -> @str.len msg)
let _ = @fiber.join f
```

> [!TIP]
> 複数 Fiber 間で可変状態を共有したい場合は `@ref`、`@queue`、`@deferred`、`@semaphore`、または `std/pubsub` を使ってください。
