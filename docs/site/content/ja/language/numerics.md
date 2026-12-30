---
title: "基本型と数値型"
description: "Unit・Bool・String・Never、整数族（Int a）と小数族（Frac a）の多相数値階層、BigDecimal、3 層の浮動小数点安全性を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "型システム"
groupOrder: 2
order: 1
slug: "language/numerics"
---

# 基本型と数値型

Tsukuyomi では整数型と小数型を明確に別の階層として分離しています。暗黙の型変換を行わないため、意図しない精度劣化や `NaN` による不具合をコンパイル時に防げます。

## 基本型

| 型 | 説明 |
| --- | --- |
| `Unit` | 値が `()` だけの型。副作用のみを行う関数で使う |
| `Bool` | `true` / `false` |
| `String` | 不変の UTF-8 文字列（結合には `++` を使用） |
| `Never` | ボトム型（正常に復帰しない関数や、`! Never` で「エラーなし」を表す表記で使用） |

## 2 系統の多相数値階層

暗黙の数値変換は行われません。リテラルは元の文字列表記を保ったまま、期待される型に対して検査されます。

- **整数族（`Int a`）**: 既定の `Int`（`I64`）、`I8`、`I16`、`I32`、`I64`、`U8`、`U16`、`U32`、`U64`、任意精度の `BigInt`。
- **小数族（`Frac a`、別名 `Float a`）**: 既定の `Float`（`F64`）、`F32`、`F64`、厳密な 10 進数の `BigDecimal`（`0.1 + 0.2 == 0.3`）。
- **複素数**: 汎用の `Complex a`（`std/num`）。

```tky
pub fn totalCents : Int -> Int -> Int
pub fn totalCents price qty = price * qty

pub fn circleArea : Float -> Float
pub fn circleArea r = 3.141592653589793 * r * r
```

## 細粒度の演算子 Trait

各演算子は `Add`・`Sub`・`Mul`・`Div`・`Rem`・`Neg`・`PartialEq`・`Eq`・`PartialOrd`・`Ord`・`Hash` に細かく分かれています。

- 符号なし整数（`U8`〜`U64`）は `Neg` を実装していません。
- `BigInt`・`BigDecimal`・`Complex` には暗黙の `/`（`Div`）が定義されていないため、丸め方式や除算メソッドを明示的に選びます。
- 多相な除算を書くときは `where a : Div` の制約を付けてください。

## 3 層の浮動小数点安全性

1. **型レベル**: 生の `F32`・`F64` は `PartialEq`・`PartialOrd` のみを実装し、`Eq`・`Ord`・`Hash` は実装していません。そのため `Map` や `Set` のキーとしてそのまま使えません。
2. **ラッパー型と数値ライブラリ**: ソートやハッシュ化には `TotalOrderFloat` や `FiniteFloat` を使います。また `std/math` は、結果が有限値にならない場合に `MathError` を送出します。
3. **Lint**: `TKY-LINT-007`（`no-nan-comparison`）と `TKY-LINT-008`（`no-inexact-float-eq`）が、危険な比較を静的に検出します。

## 密にパックされた数値配列

`Array` に固定幅の数値（`I8`〜`I64`、`U8`〜`U64`、`F32`、`F64`）を入れると、ボックス化せず 1・2・4・8 バイト単位で密に格納されます。

## 次に読むページ

- [レコードと匿名レコード](records.md) — 構造化データの定義と更新。
- [ジェネリクスと Trait](generics-and-traits.md) — `trait` / `impl` と演算子制約。
