---
title: "ジェネリクスと Trait"
description: "多相関数、ユーザー定義の trait / impl、演算子 Trait 制約の書き方を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "型システム"
groupOrder: 2
order: 4
slug: "language/generics-and-traits"
---

# ジェネリクスと Trait

小文字の型変数（`a`・`b`・`e`）でジェネリックな関数やデータ型を定義し、`trait` と `impl` を使って実行時オーバーヘッドのない制約付き多相を記述できます。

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

組み込みの演算子 Trait は演算子（`+`・`-`・`*`・`==`・`<`）経由で、`@schema.Schema` は `<Type>.schema` 経由で解決されます。

## 組み込みの演算子 Trait

各演算子は、以下の細粒度 Trait に対応しています。

- 算術: `Add`、`Sub`、`Mul`、`Div`、`Rem`、`Neg`
- 等価・順序・ハッシュ: `PartialEq`、`Eq`、`PartialOrd`、`Ord`、`Hash`

```tky,ignore
pub fn average : a -> a -> a where a : Add, a : Div
pub fn average x y = (x + y) / (x / x + y / y)
```

`BigInt`・`BigDecimal`・`Complex` には暗黙の `Div` がなく、生の `F32`・`F64` には `Eq`・`Ord`・`Hash` がありません。

## API ドキュメント連携

`tky doc` は `trait`・`impl`・関数の Trait 境界を抽出し、`/api/` の **Traits** セクションと **Implementations** セクションに出力します。

## よくある落とし穴

- `trait`・`impl`・`for` は宣言位置でのみ解釈される文脈キーワードです。
- Trait 境界は必要最小限にとどめておくと、より多くの数値型やラッパー型から再利用できます。

## 次に読むページ

- [プロジェクト構成（tky.mod & tky.pkg）](packages.md) — マルチパッケージ構成の整理。
- [Schema と deriving (Schema)](schema.md) — `impl @schema.Schema` を手書きする方法。
