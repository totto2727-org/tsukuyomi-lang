---
title: "プリミティブ型と数値階層"
description: "Unit / Bool / String / Never、2 系統の多相数値階層（Int a と Frac a）、BigDecimal、3 層浮動小数点安全性を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "型システム"
groupOrder: 2
order: 1
slug: "language/numerics"
---

# プリミティブ型と数値階層

Tsukuyomi は整数族と小数族を明示的な型階層として分離しており、暗黙の型変換による精度劣化や `NaN` バグをコンパイル時に防ぎます。

## 基本プリミティブ

| 型 | 説明 |
| --- | --- |
| `Unit` | 単一値 `()`。副作用のみの関数で使用 |
| `Bool` | `true` / `false` |
| `String` | 不変 UTF-8 文字列（結合は `++`） |
| `Never` | ボトム型（正常復帰しない関数、または `! Never` のエラーなし表記） |

## 2 系統の多相数値階層

暗黙変換はありません。リテラルは生文字列を保持したまま期待型で検査されます。

- **整数族（`Int a`）**: 既定 `Int`（`I64`）、`I8`, `I16`, `I32`, `I64`, `U8`, `U16`, `U32`, `U64`, 任意精度 `BigInt`。
- **小数族（`Frac a`、別名 `Float a`）**: 既定 `Float`（`F64`）、`F32`, `F64`, 厳密 10 進 `BigDecimal`（`0.1 + 0.2 == 0.3`）。
- **複素数**: 汎用 `Complex a`（`std/num`）。

```tky
pub fn totalCents : Int -> Int -> Int
pub fn totalCents price qty = price * qty

pub fn circleArea : Float -> Float
pub fn circleArea r = 3.141592653589793 * r * r
```

## 細粒度演算子トレイト

演算子は `Add`, `Sub`, `Mul`, `Div`, `Rem`, `Neg`, `PartialEq`, `Eq`, `PartialOrd`, `Ord`, `Hash` に分解されています。

- 符号なし整数（`U8`〜`U64`）には `Neg` がありません。
- `BigInt` / `BigDecimal` / `Complex` には暗黙 `/`（`Div`）がないため、丸め方式や除算メソッドを明示します。
- 多相除算には `where a : Div` 制約が必要です。

## 3 層浮動小数点安全性

1. **型層**: 生の `F32` / `F64` は `PartialEq` / `PartialOrd` のみを実装し、`Eq` / `Ord` / `Hash` を持たないため `Map` や `Set` のキーにできません。
2. **ラッパー・数値層**: ソートやハッシュ化には `TotalOrderFloat` / `FiniteFloat` を使い、`std/math` は非有限結果で `MathError` を送出します。
3. **Lint 層**: `TKY-LINT-007`（`no-nan-comparison`）と `TKY-LINT-008`（`no-inexact-float-eq`）が危険な比較を検出します。

## 密パックプリミティブ配列

`Array` に格納される固定幅数値（`I8`〜`I64`, `U8`〜`U64`, `F32`, `F64`）は 1/2/4/8 バイト単位でボックス化なしに密格納されます。

## 次に読むページ

- [レコードと匿名レコード](records.md) — 構造化データ型の定義と更新。
- [ジェネリクスとトレイト](generics-and-traits.md) — `trait` / `impl` と演算子制約。
