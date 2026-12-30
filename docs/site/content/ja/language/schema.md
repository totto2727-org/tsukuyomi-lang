---
title: "Schema と deriving (Schema)"
description: "JSON エンコーダ／デコーダの自動生成、Option / Nullable / Nullish による欠損と null の区別、複数エラー収集、.d.ts 生成を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "篩型とメタプログラミング"
groupOrder: 6
order: 2
slug: "language/schema"
---

# Schema と `deriving (Schema)`

`deriving (Schema)` を付けると、リフレクションを使わずにレコード・Enum・篩型から型安全なエンコーダとデコーダを自動生成できます。`--emit-js` と組み合わせれば、生成される TypeScript の `.d.ts` 型定義にも反映されます。

## Schema の自動生成

`std/schema` をインポートしたパッケージ内で、`deriving (Schema)` を型定義に付与します。

```tky
pub type PositiveInt = Int where self > 0 deriving (Schema)

pub(all) record PatchUser {
  id : PositiveInt,
  nickname : Option String,
  deletedAt : Nullable String,
  bio : Nullish String
} deriving (Schema)
```

## 欠損と `null` の 4 パターンの区別

`std/prelude` の型を使い分けることで、キーの未指定と明示的な `null` を正確に区別できます。

| フィールド型 | キー欠損 | 明示的 `null` | 値あり |
| --- | --- | --- | --- |
| `T` | デコードエラー | デコードエラー | `T` |
| `Option T` | `None` | 非許可（欠損と区別） | `Some T` |
| `Nullable T` | デコードエラー | `Null` | `Value T` |
| `Nullish T` | 欠損 | `Null` | `Present T` |

## 複数エラー収集とカスタム実装

`@schema.decodeAll` や `@schema.array` を使うと、最初の 1 件で止まらず、すべてのフィールドの検証エラーをまとめて収集できます。`std/semver` や `std/ip` のように独自の文字列表現を扱いたい場合は、`impl @schema.Schema for T` を自分で実装します。

> [!WARNING]
> 旧連結リスト型とリスト用の旧スキーマ関数は廃止されました。配列のスキーマには `Array` と `@schema.array` を使ってください。

## 次に読むページ

- [Quoting（Expr t）と comptime](quoting-and-comptime.md) — コンパイル時検証と静的ビューの生成。
- [wasm-jspi と Effect TS 連携](../guides/wasm-jspi.md) — 生成された `.d.ts` を TypeScript と共有する。
