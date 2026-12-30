---
title: "ジェネリクスとトレイト"
description: "多相関数、ユーザー定義の trait / impl、演算子トレイト制約の書き方を学びます。"
section: "言語ガイド"
sectionOrder: 2
group: "型システム"
groupOrder: 2
order: 4
slug: "language/generics-and-traits"
---

# ジェネリクスとトレイト

小文字の型変数（`a`, `b`, `e`）でジェネリック関数やデータ型を定義し、`trait` と `impl` でゼロオーバーヘッドの制約付き多相を記述できます。

## ジェネリック関数

```tky
pub fn identity : a -> a
pub fn identity x = x

pub fn swapPair : (a, b) -> (b, a)
pub fn swapPair pair =
  let (x, y) = pair
  (y, x)
```

## `trait` と `impl` の定義

```tky
pub(all) trait Describable a {
  describe : a -> String
}

pub(all) record Tag {
  name : String
}

impl Describable for Tag {
  describe = \t -> "#" ++ t.name
}
```

組み込み演算子トレイトは演算子（`+`, `-`, `*`, `==`, `<`）経由、`@schema.Schema` は `<Type>.schema` 経由で解決されます。

## 組み込み演算子トレイト

演算子は以下の細粒度トレイトに対応します。

- 算術: `Add`, `Sub`, `Mul`, `Div`, `Rem`, `Neg`
- 等価・順序・ハッシュ: `PartialEq`, `Eq`, `PartialOrd`, `Ord`, `Hash`

```tky,ignore
pub fn average : a -> a -> a where a : Add, a : Div
pub fn average x y = (x + y) / (x / x + y / y)
```

`BigInt` / `BigDecimal` / `Complex` には暗黙 `Div` がなく、生の `F32` / `F64` には `Eq` / `Ord` / `Hash` がありません。

## API ドキュメント連携

`tky doc` は `trait`、`impl`、関数のトレイト境界を抽出し、`/api/` の **Traits** および **Implementations** セクションへ出力します。

## よくある落とし穴

- `trait` / `impl` / `for` は宣言位置の文脈キーワードです。
- 制約は必要最小限にとどめると、幅広い数値型やラッパー型から利用しやすくなります。

## 次に読むページ

- [プロジェクト構成（`tky.mod` & `tky.pkg`）](packages.md) — マルチパッケージの整理。
- [Schema と `deriving (Schema)`](schema.md) — 手書き `impl @schema.Schema` の実装。
