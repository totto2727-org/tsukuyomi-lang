---
title: "値・変数・関数"
description: "型付きのトップレベル関数、不変の let 束縛、ラムダ、末尾再帰、3 段階の可視性修飾子を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "基本構文"
groupOrder: 1
order: 2
slug: "language/functions"
---

# 値・変数・関数

Tsukuyomi の関数は第一級の値です。トップレベル関数はシグネチャ行と定義行を並べて書くため、戻り値やエラー、必要な Capability をひと目で追えます。

## シグネチャと関数定義

```tky
pub fn add : Int -> Int -> Int
pub fn add a b = a + b

pub fn greet : String -> String
pub fn greet name = "Hello, " ++ name
```

引数を受け取らない関数は、型に `Unit` を指定し、定義では `()` を受け取ります。

```tky
pub fn greeting : Unit -> String
pub fn greeting () = "Tsukuyomi"
```

## 可視性（3 段階）

| 修飾子 | パッケージ外からのアクセス | 主な用途 |
| --- | --- | --- |
| *(なし)* | パッケージ内のみ | 内部ヘルパー |
| `pub` | 型名・関数のみ公開（コンストラクタやフィールドは非公開） | 不変条件を守りたいドメイン型 |
| `pub(all)` | フィールドやバリアントを含めてすべて公開 | DTO、AST、設定レコード |

## 不変束縛とラムダ

`let` で束縛した値はすべて不変です。無名関数（ラムダ）は `\x y -> expr` のように記述します。

```tky
pub fn doubleAll : Array Int -> Array Int
pub fn doubleAll xs =
  let factor = 2
  @array.map (\x -> x * factor) xs
```

`@array.map`・`filter`・`fold` の中でレコードのフィールドにアクセスするときは、型付きのトップレベル関数として切り出しておくと、型推論が安定しやすくなります。

## 再帰と末尾再帰

繰り返し処理は、再帰または `@array` の高階関数で表現します。

```tky
pub fn factorial : Int -> Int
pub fn factorial n =
  if n <= 1 then 1 else n * factorial (n - 1)
```

大きな入力を扱う場合は、アキュムレータを使う末尾再帰の形にしておくと安心です。

```tky
fn sumLoop : Int -> Int -> Int
fn sumLoop n acc =
  if n <= 0 then acc else sumLoop (n - 1) (acc + n)

pub fn sumTo : Int -> Int
pub fn sumTo n = sumLoop n 0
```

## `todo` による未実装マーカー

実装の途中では `todo` または `todo "理由"` を仮置きできます。開発ビルドでは警告となり、実行時に到達するとトラップします。一方、`--release` ビルドでは `TKY-TODO-001` エラーとしてビルドが止まります。

```tky,ignore
pub fn notReady : Int -> Int
pub fn notReady _ = todo "端数処理ルールを確定"
```

## 次に読むページ

- [制御フローとパターンマッチ](control-flow.md) — 網羅的な `match` とガード式。
- [Mut による可変性の制御](mutability.md) — 局所的な可変状態を安全に扱う方法。
