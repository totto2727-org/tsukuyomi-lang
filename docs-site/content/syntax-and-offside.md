---
title: "構文・オフサイドルール・型"
description: "インデント駆動のオフサイドルール、関数、record、ADT、網羅的パターンマッチ、パイプライン演算子、予約語。"
section: "言語仕様"
order: 3
slug: "syntax-and-offside"
---

# 構文・オフサイドルール・型

Tsukuyomi の構文は Haskell/ML のオフサイドルールと MoonBit のパッケージ可視性モデルを組み合わせています。

## コメントとオフサイドルール {#offside-rule}

行コメントは `--` で始めます。ブロック構造（`fn`、`let`、`if/then/else`、`match`、`capability`、`layer`）はインデントで表現し、不要な波括弧やセミコロンを減らしています。

```tky
-- 単一行コメント
fn clamp : Int -> Int -> Int -> Int
fn clamp lo hi x =
  if x < lo then lo
  else if x > hi then hi
  else x
```

`let` 式は直後に続く式を本体として評価し、副作用のみの式は `let _ = ...` で束縛します。

```tky
fn formatScore : Int -> String
fn formatScore raw =
  let clamped = clamp 0 100 raw
  let prefix = "score="
  prefix ++ @int.toString clamped
```

## 関数・ラムダ・パイプライン {#functions}

関数は型注釈と本体を並べて定義します。ラムダは `\x -> expr` 形式で記述します。

```tky
pub fn add : Int -> Int -> Int
pub fn add a b = a + b

pub fn twice : (Int -> Int) -> Int -> Int
pub fn twice f x = f (f x)

pub fn compute : Int -> Int
pub fn compute start =
  start
    |> (\n -> n + 1)
    |> add 10
    |> twice (\n -> n * 2)
```

パイプライン演算子 `|>` は左辺の値を右辺の最終引数として渡すほか、`catch` や `Effect.provide` の合成にも用います。

```tky
let safeValue =
  parsePort raw
    |> catch
      | ParseError { message = _ } -> 8080
```

## 可視性と名前空間（`pub` vs `pub(all)`） {#visibility}

パッケージ外部への公開範囲は MoonBit に倣い 2 段階で制御します。

| 指定 | レコード | ADT | 用途 |
| --- | --- | --- | --- |
| 指定なし（既定） | 非公開 | 非公開 | パッケージ内部実装 |
| `pub` | 抽象型（フィールド・コンストラクタ非公開） | 抽象型（バリアント非公開） | 不変条件や精化型を守るオペーク型 |
| `pub(all)` | フィールド・構築を公開 | 全バリアントの構築・マッチを公開 | DTO・公開モデル・AST |

他パッケージの公開シンボルは `@alias.symbol` 形式で参照します。

```tky
-- フィールド構築をパッケージ内に閉じるオペーク型
pub record AccountId {
  raw : Int
}

pub fn makeAccountId : Int -> AccountId
pub fn makeAccountId n = AccountId { raw = n }

-- 外部からも構築・パターンマッチできる公開型
pub(all) record Point {
  x : Int,
  y : Int
}
```

## レコード・ADT・パターンマッチ {#adts-and-records}

ジェネリックな `record` と代数的データ型（`type`）をネイティブにサポートします。

```tky
pub(all) record Pair a b {
  first : a,
  second : b
}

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

レコードはドットアクセス（`p.x`）と分配束縛（`let Point { x, y = _ } = p`）の両方が使えます。

```tky
fn distX : Point -> Point -> Int
fn distX a b =
  let Point { x = ax, y = _ } = a
  let Point { x = bx, y = _ } = b
  if ax >= bx then ax - bx else bx - ax
```

`match` 式は型検査器が網羅性を静的に検査するため、未処理のバリアントが残るとコンパイルエラーになります。

## 組み込みプリミティブ型とリテラル {#types}

- `Int`（64 ビット符号付き整数）、`Bool`、`String`、`Unit`（`()`）
- タプル: `(a, b)`
- 不変コレクション: `List a`、`Array a`、`Map k v`、`Set a`
- 明示的可変コレクション: `MutableArray a`、`MutableMap k v`、`MutableSet a`、`MutableBuffer`、`Ref`
- ゼロコピー共有バッファ: `Slab Int`（`IBSL v1` 64 バイト整列）
- 並行プリミティブ: `Deferred a`、`Queue a`、`Semaphore`、`Schedule`

コレクションの COW 最適化と使い分けは [Perceus RC・コレクション・SIMD](perceus-and-collections.md) を参照してください。

## 予約語一覧 {#keywords}

次の識別子はレキサー（`compiler/syntax/lexer.tky`）で予約されています。変数名・引数名・レコードフィールド名として使用できません。

```text
pub   all   type   record   deriving   error   capability   layer
fn    test  let    if       then       else    match        with
raise catch true   false    where      requires ensures     flow
multishot   handle foreign  and        or      not
```

> [!WARNING]
> **`error` は予約語です。** エラー値を束縛する変数名には `error` ではなく `err`、`diag`、`failure` などを使ってください。
