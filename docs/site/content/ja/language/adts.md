---
title: "Enum（代数的データ型）"
description: "直和型（Enum）、ペイロード付きバリアント、ジェネリック ADT、ニッチ最適化によるメモリ表現を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "型システム"
groupOrder: 2
order: 3
slug: "language/adts"
---

# Enum（代数的データ型）

Enum（代数的データ型・直和型）を使うと、互いに排他的な状態をそのまま表現でき、あり得ない組み合わせを型レベルで排除できます。

## 直和型の定義

パッケージ外からもパターンマッチや値の構築を行えるようにするには、`pub(all) type` を使います。

```tky
pub(all) type Payment =
  | Cash
  | Card String Int
  | Invoice String

pub fn paymentSummary : Payment -> String
pub fn paymentSummary p =
  match p with
    | Cash -> "cash"
    | Card last4 cents -> "card *" ++ last4 ++ " (" ++ @int.toString cents ++ ")"
    | Invoice id -> "invoice #" ++ id
```

## ジェネリック ADT

`std/prelude` が再公開している `Option a` や `Result a e` も、特別な構文ではなく通常のジェネリック ADT です。

```tky
pub(all) type RemoteData a =
  | Idle
  | Loading
  | Loaded a
  | Failed String

pub fn hasData : RemoteData a -> Bool
pub fn hasData state =
  match state with
    | Loaded _ -> true
    | _ -> false
```

## 再帰 ADT とメモリレイアウト

再帰的な Enum でも、手動で `Box` に包む必要はありません。コンパイラが 4 段階の単相化とレイアウト最適化を自動で適用します。

- 24 バイト以下の非再帰 Enum はヒープ確保を伴わず、インラインで格納されます。
- ヒープオブジェクトに対する `Option` などは、ニッチ最適化により 1 ワードに収まります。
- サイズの大きなバリアントだけが自動でボックス化されるため、ほかの小さなバリアントのサイズを引き上げません。

## カプセル化のヒント

正規化済みの ID のように不変条件を保ちたい型では、`pub type` にして `Result` や `! [E]` を返すスマートコンストラクタだけを公開してください。

## 次に読むページ

- [ジェネリクスと Trait](generics-and-traits.md) — 複数の型にまたがる共通インタフェース。
- [篩型（Refinement Types）と契約](refinements-and-contracts.md) — `where` 句で値域や不変条件を制約する。
