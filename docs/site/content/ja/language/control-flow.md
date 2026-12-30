---
title: "制御フローとパターンマッチ"
description: "式志向の if/then/else、網羅的 match、when ガード、Option/Result のパターンマッチを解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "基本構文"
groupOrder: 1
order: 3
slug: "language/control-flow"
---

# 制御フローとパターンマッチ

Tsukuyomi の制御構造はすべて値を返す式です。`if` の両分岐は同じ型を持つ必要があり、`match` はすべてのバリアントを網羅しなければなりません。

## 条件式（`if / then / else`）

```tky
pub fn classifyTemp : Int -> String
pub fn classifyTemp c =
  if c < 0 then "freezing"
  else if c < 20 then "cool"
  else if c < 30 then "warm"
  else "hot"
```

副作用のみの分岐では `else` 側に `()`（`Unit`）を返します。

## 網羅的パターンマッチ

`match` は Enum バリアント、タプル、リテラル、ネストしたレコードを分解できます。

```tky
pub(all) type Status =
  | Pending
  | Running Int
  | Done String

pub fn statusLabel : Status -> String
pub fn statusLabel st =
  match st with
    | Pending -> "pending"
    | Running pct -> "running " ++ @int.toString pct ++ "%"
    | Done msg -> "done: " ++ msg
```

バリアントを書き漏らすとコンパイルエラーになるため、Enum 拡張時の修正漏れを防げます。

## パターンガード（`when`）

`when` で `Bool` 条件をアームに追加できます。

```tky
pub fn grade : Int -> String
pub fn grade score =
  match score with
    | n when n >= 90 -> "A"
    | n when n >= 80 -> "B"
    | n when n >= 70 -> "C"
    | _ -> "D"
```

> [!IMPORTANT]
> `when` ガード付きのアームは網羅性およびエラー消去を満たしません。必ずガードなしのフォールバックアームを置いてください。

## タプルと `Option` の同時マッチ

```tky
pub fn pairSum : Option Int -> Option Int -> Option Int
pub fn pairSum a b =
  match (a, b) with
    | (Some x, Some y) -> Some (x + y)
    | _ -> None
```

## よくある落とし穴

- `if` の `else` 分岐は省略できません。
- 将来バリアントを増やす予定の Enum で安易に `_` を使うと、追加時のコンパイル検査が効かなくなります。

## 次に読むページ

- [プリミティブ型と数値階層](numerics.md) — 固定幅整数・厳密 10 進小数・3 層浮動小数点安全性。
- [代数的データ型（Enum）](adts.md) — 不正状態を表現できないデータ設計。
