---
title: "代数的データ型（Enum）"
description: "直和型（Enum）、ペイロード付きバリアント、ジェネリック ADT、ニッチ最適化によるメモリ表現を学びます。"
section: "言語ガイド"
sectionOrder: 2
group: "型システム"
groupOrder: 2
order: 3
slug: "language/adts"
---

# 代数的データ型（Enum）

代数的データ型（直和型）を使うと、排他的な状態を正確に表現でき、あり得ない組み合わせを型レベルで排除できます。

## 直和型の定義

パッケージ外からのパターンマッチや構築を許す場合は `pub(all) type` を使います。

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

`std/prelude` で再公開される `Option a` や `Result a e` も通常のジェネリック ADT です。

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

再帰 Enum に手動の `Box` ラッパは不要です。コンパイラが 4 段階単相化とレイアウト最適化を自動適用します。

- 24 バイト以下の非再帰 Enum はヒープ確保なしにインライン格納されます。
- ヒープオブジェクトの `Option` などはニッチ最適化で 1 ワードに収まります。
- 巨大なバリアントだけが自動でボックス化されるため、他の小さなバリアントを圧迫しません。

## カプセル化のヒント

正規化済み ID のように不変条件を保ちたい型は `pub type` にして、`Result` や `! [E]` を返すスマートコンストラクタのみを公開してください。

## 次に読むページ

- [ジェネリクスとトレイト](generics-and-traits.md) — 複数の型を横断する共通インタフェース。
- [精化型と契約](refinements-and-contracts.md) — `where` で値域と不変条件を制限する。
