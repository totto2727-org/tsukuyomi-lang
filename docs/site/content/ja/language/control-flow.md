---
title: "制御フローとパターンマッチ"
description: "値を返す if/then/else、網羅的な match、when ガード、Option/Result のパターンマッチを解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "基本構文"
groupOrder: 1
order: 3
slug: "language/control-flow"
---

# 制御フローとパターンマッチ

Tsukuyomi の制御構造は、いずれも値を返す式です。`if` では両分岐の型を一致させる必要があり、`match` ではすべてのバリアントを漏れなく扱う必要があります。

## 条件式（`if / then / else`）

```tky
pub fn classifyTemp : Int -> String
pub fn classifyTemp c =
  if c < 0 then "freezing"
  else if c < 20 then "cool"
  else if c < 30 then "warm"
  else "hot"
```

副作用だけが目的の分岐では、`else` 側で `()`（`Unit`）を返します。

## 網羅的なパターンマッチ

`match` を使うと、Enum のバリアント、タプル、リテラル、ネストしたレコードを分解しながら分岐できます。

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

バリアントの扱い漏れがあるとコンパイルエラーになるため、Enum にバリアントを追加した際の修正漏れを防げます。

## パターンガード（`when`）

`when` を使うと、各アームに `Bool` 型の条件を追加できます。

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
> `when` ガード付きのアームは、網羅性検査やエラーの消去を満たしたとみなされません。最後に必ずガードなしのフォールバックアームを置いてください。

## タプルと `Option` の同時マッチ

```tky
pub fn pairSum : Option Int -> Option Int -> Option Int
pub fn pairSum a b =
  match (a, b) with
    | (Some x, Some y) -> Some (x + y)
    | _ -> None
```

## よくある落とし穴

- `if` 式の `else` 分岐は省略できません。
- 将来バリアントが増えそうな Enum で安易に `_` を使うと、バリアントを追加したときにコンパイラが修正漏れを検出できなくなります。

## 次に読むページ

- [基本型と数値型](numerics.md) — 固定幅整数、厳密 10 進小数、3 層の浮動小数点安全性。
- [Enum（代数的データ型）](adts.md) — あり得ない状態を表現できないデータ設計。
