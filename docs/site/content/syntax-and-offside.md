---
title: "構文・オフサイドルール・型"
description: "オフサイドルール、関数・パイプライン、可視性、ADT、閉じた匿名レコード、@fiber_local、Expr t 自動クォートと comptime。"
section: "言語仕様"
order: 3
slug: "syntax-and-offside"
---

# 構文・オフサイドルール・型

Tsukuyomi はインデントでブロックを表す簡潔な構文に、網羅的な代数的データ型（ADT）、閉じた匿名レコード、Fiber 境界を静的に守る `@fiber_local`、コンパイル時クォート `Expr t` を備えています。

## オフサイドルールとコメント {#offside-rule}

行コメントは `--` で始め、`fn`・`let`・`if/then/else`・`match`・`capability`・`layer` の本文はインデントで区切ります。

```tky
-- 単一行コメント
fn clamp : Int -> Int -> Int -> Int
fn clamp lo hi x =
  if x < lo then lo
  else if x > hi then hi
  else x

fn formatScore : Int -> String
fn formatScore raw =
  let clamped = clamp 0 100 raw
  "score=" ++ @int.toString clamped
```

## 関数・ラムダ・パイプライン {#functions}

関数は型注釈と本体を並べて書き、`|>` で左辺の値を右辺の最終引数へ渡します。

```tky
pub fn add : Int -> Int -> Int
pub fn add a b = a + b

pub fn compute : Int -> Int
pub fn compute start =
  start
    |> (\n -> n + 1)
    |> add 10
```

## 可視性（非公開 / `pub` / `pub(all)`） {#visibility}

パッケージ外部への公開範囲は 3 段階で制御します。外部パッケージの公開シンボルは `@エイリアス.シンボル` で参照します。

```tky
-- オペーク型: 外部は型名だけ見え、構築や内部フィールドは非公開
pub record AccountId {
  raw : Int
}

pub fn makeAccountId : Int -> AccountId
pub fn makeAccountId n = AccountId { raw = n }

-- 完全公開: 外部からも構築・パターンマッチが可能
pub(all) record Point {
  x : Int,
  y : Int
}
```

| 修飾 | レコード | ADT | 用途 |
| --- | --- | --- | --- |
| 省略 | 非公開 | 非公開 | パッケージ内部実装 |
| `pub` | フィールド非公開 | バリアント非公開 | 不変条件を保つ抽象型 |
| `pub(all)` | 全フィールド公開 | 全バリアント公開 | DTO・公開データ型 |

## ADT と網羅的パターンマッチ {#adts-and-records}

バリアント型（`type`）とジェネリックな `record` を定義でき、`match` の取りこぼしはコンパイルエラーになります。

```tky
pub(all) type Status =
  | Pending
  | Paid Int
  | Cancelled String

pub fn statusLabel : Status -> String
pub fn statusLabel st =
  match st with
    | Pending -> "待機中"
    | Paid yen -> "支払済: " ++ @int.toString yen
    | Cancelled reason -> "キャンセル: " ++ reason
```

### パターンガード（`when`） {#match-when-guards}

`match` と `|> catch` では、パターンの後に `when` と `Bool` 型の条件式を書けます。この条件式をガードと呼びます。パターンが一致したときだけ、そのパターンが束縛した変数を使ってガードを評価します。`false` なら次のアームを試します。

`match` では、ガードのないアームだけですべての入力を網羅する必要があります。次の例では、1 万円未満の支払いを 2 つ目の `Paid yen` が受け持ちます。

```tky
pub fn statusTier : Status -> String
pub fn statusTier st =
  match st with
    | Pending -> "待機中"
    | Paid yen when yen >= 10000 -> "高額支払済: " ++ @int.toString yen
    | Paid yen -> "支払済: " ++ @int.toString yen
    | Cancelled reason -> "キャンセル: " ++ reason
```

`|> catch` では、処理するエラーをガードで絞り込めます。どのアームもエラーを処理しなければ、元のエラーをそのまま再送出します。次の例では、コードが 404 の場合だけエラーを `"not found"` に置き換えます。それ以外の `HttpError` は呼び出し元に伝わるため、関数の型に `! [HttpError]` が残ります。

```tky
pub error HttpError {
  code : Int
}

pub fn recoverNotFound : (Unit -> String ! [HttpError]) -> String ! [HttpError]
pub fn recoverNotFound action =
  action ()
    |> catch
      | HttpError { code } when code == 404 -> "not found"
```

## 閉じた匿名レコード {#anonymous-records}

1 回きりの集計結果や API 応答は、事前に `record` 名を宣言せず閉じた匿名レコード `{ field : Type, ... }` で表現できます。フィールド順の違いは同じ型として扱われ、余計なフィールドの混入は型エラーになります。

```tky
pub fn makeUserSummary : Int -> String -> { id : Int, name : String }
pub fn makeUserSummary uid uname =
  { name = uname, id = uid }

pub fn formatUserSummary : { id : Int, name : String } -> String
pub fn formatUserSummary rec =
  let { name, id } = rec
  match rec with
    | { id = a, name = b } ->
      if a == id && b == name then b ++ "#" ++ @int.toString a
      else "mismatch"
```

## `@fiber_local`（単一 Fiber 専用の型） {#fiber-local}

スレッドセーフでないローカルハンドルやバッファを `@fiber_local` で印付けすると、Fiber をまたぐキャプチャや返却がコンパイル時に拒否されます。組み込みの `MutableArray` / `MutableBuffer` / `MutableMap` / `MutableSet` にも自動で適用されます。

```tky
@fiber_local
pub record Scratch {
  handle : Int
}

-- OK: Fiber 内で作って消費し、不変値だけを返す
pub fn runLocal : Unit -> String
pub fn runLocal () =
  let f = @fiber.fork (\() ->
    let buf = @mutableBuffer.new ()
    let _ = @mutableBuffer.pushStr buf "ok"
    @mutableBuffer.toString buf
  )
  @fiber.join f
```

> [!WARNING]
> `@fiber_local` 値（およびそれを保持するレコード・ADT・匿名レコード・タプル・クロージャ）を `@fiber.fork` や `@array.parallelMap` の境界にまたがらせると、`TKY-TYPE-007` でコンパイルエラーになります。

## `Expr t` 自動クォートと `comptime` {#expr-and-comptime}

期待型が `@quote.Expr t` の場所では、純粋な式をそのまま渡すだけで自動的に構文木（スケルトン）へクォートされます。`comptime @quote.Expr t` 引数はコンパイル時に静的骨格を検証・折り畳むため、`std/sql` クエリや `std/ui` ビューで実行時の解析コストと不正な式をゼロにできます。

```tky
pub fn hashQuotedBool : @quote.Expr Bool -> String
pub fn hashQuotedBool expr =
  expr.skeleton.hashHex

pub fn compileLimitPlan : comptime @quote.Expr Bool -> Int -> (Int, Int)
pub fn compileLimitPlan pred limitN =
  (@array.len pred.skeleton.slotNames, limitN)

pub fn checkQuote : Int -> (String, Int, Int)
pub fn checkQuote target =
  let qAuto : @quote.Expr Bool = target > 5
  let qExplicit = @quote.quote (target > 5)
  let (slots, lim) = compileLimitPlan (target > 5) 25
  (hashQuotedBool qAuto, slots, if hashQuotedBool qAuto == hashQuotedBool qExplicit then lim else 0)
```

## 実装前の `todo` プレースホルダ {#todo-placeholder}

`todo` と `todo "reason"` は任意の期待型に単一化できる純粋式です。型・契約・`*.fsl` モデルを先に検証したい段階で、ダミー値を返さずに未実装箇所を明示できます。

```tky
pub fn computeDiscount : Int -> Int
pub fn computeDiscount price =
  if price > 1000 then
    todo "apply tier discount"
  else
    0
```

| モード | 挙動 |
| --- | --- |
| `tky check` / 開発ビルド | 警告 **`TKY-TODO-001`** を出して続行 |
| 開発ビルドでの実行時到達 | `unimplemented (todo) at <file>:<line>: <reason>` を表示し非ゼロ終了 |
| `tky build --release` | ネイティブ・Wasm とも **`TKY-TODO-001`** でハードエラー |

## 組み込み型と予約語 {#keywords}

主な組み込み型は `Int`、`Bool`、`String`、`Unit`、`(a, b)`、`List a`、`Array a`、`Map k v`、`Set a`、`Mutable*`、`Slab Int`、`Deferred a`、`Queue a`、`Semaphore`、`Schedule` です。次の識別子は予約語のため変数名やフィールド名には使えません。

```text
pub   all   type   record   deriving   error   capability   layer
fn    test  let    if       then       else    match        with
when  raise catch  true     false      where   requires     ensures
todo  handle       foreign  comptime   and     or           not
```

> [!TIP]
> `error` は予約語です。エラー値の変数名には `err` や `failure` を使ってください。
