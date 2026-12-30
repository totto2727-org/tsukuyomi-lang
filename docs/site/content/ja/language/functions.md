---
title: "値・変数・関数"
description: "型付きトップレベル関数、不変の let 束縛、ラムダ、末尾再帰、3 段階の可視性修飾子を学びます。"
section: "言語ガイド"
sectionOrder: 2
group: "基本構文"
groupOrder: 1
order: 2
slug: "language/functions"
---

# 値・変数・関数

Tsukuyomi では関数はファーストクラス値です。トップレベル関数は明示的なシグネチャ行と定義行を並べて記述し、戻り値・エラー・ケーパビリティを 1 か所で確認できます。

## シグネチャと関数定義

```tky
pub fn add : Int -> Int -> Int
pub fn add a b = a + b

pub fn greet : String -> String
pub fn greet name = "Hello, " ++ name
```

引数なしの関数は `Unit` を受け取り `()` で定義します。

```tky
pub fn greeting : Unit -> String
pub fn greeting () = "Tsukuyomi"
```

## 可視性（3 段階）

| 修飾子 | パッケージ外からのアクセス | 主な用途 |
| --- | --- | --- |
| *(なし)* | パッケージ内非公開 | 内部ヘルパー |
| `pub` | 名前・関数は公開。コンストラクタ／フィールドは隠蔽 | 不変条件を守りたいドメイン型 |
| `pub(all)` | フィールドやバリアントを含め完全公開 | DTO、AST、設定レコード |

## 不変束縛とラムダ

`let` 束縛はすべて不変です。無名関数は `\x y -> expr` で書きます。

```tky
pub fn doubleAll : Array Int -> Array Int
pub fn doubleAll xs =
  let factor = 2
  @array.map (\x -> x * factor) xs
```

`@array.map` / `filter` / `fold` 内でレコードのフィールドへアクセスする場合は、型付きトップレベル関数へ切り出すと型推論が明確になります。

## 再帰と末尾再帰

繰り返しは再帰または `@array` の高階関数で表現します。

```tky
pub fn factorial : Int -> Int
pub fn factorial n =
  if n <= 1 then 1 else n * factorial (n - 1)
```

大きな入力を扱う場合はアキュムレータ付きの末尾再帰にすると安全です。

```tky
fn sumLoop : Int -> Int -> Int
fn sumLoop n acc =
  if n <= 0 then acc else sumLoop (n - 1) (acc + n)

pub fn sumTo : Int -> Int
pub fn sumTo n = sumLoop n 0
```

## `todo` による未実装マーカー

試作中は `todo` または `todo "理由"` を使えます。dev ビルドでは警告（到達時トラップ）、`--release` ビルドでは `TKY-TODO-001` ハードエラーになります。

```tky,ignore
pub fn notReady : Int -> Int
pub fn notReady _ = todo "端数処理ルールを確定"
```

## 次に読むページ

- [制御フローとパターンマッチ](control-flow.md) — 網羅的 `match` とガード式。
- [可変性と `Mut`](mutability.md) — 局所スクラッチ可変の安全な扱い方。
