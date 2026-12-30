---
title: "Schema と deriving (Schema)"
description: "JSON 相互変換の自動導出、Option/Nullable/Nullish による 4 値欠損・null 区別、エラー収集、.d.ts 生成を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "精化型とメタプログラミング"
groupOrder: 6
order: 2
slug: "language/schema"
---

# Schema と `deriving (Schema)`

`deriving (Schema)` はリフレクションを使わず、レコード・Enum・精化型から型安全なエンコーダ／デコーダを自動生成します。`--emit-js` と組み合わせると TypeScript の `.d.ts` 定義にも反映されます。

## Schema の導出

`std/schema` を import したパッケージで `deriving (Schema)` を付与します。

```tky
pub type PositiveInt = Int where self > 0 deriving (Schema)

pub(all) record PatchUser {
  id : PositiveInt,
  nickname : Option String,
  deletedAt : Nullable String,
  bio : Nullish String
} deriving (Schema)
```

## 欠損と `null` の 4 値区別

`std/prelude` の型を使い分けることで、キー未指定と明示的 `null` を正確に表現できます。

| フィールド型 | キー欠損 | 明示的 `null` | 値あり |
| --- | --- | --- | --- |
| `T` | デコードエラー | デコードエラー | `T` |
| `Option T` | `None` | 非許可（欠損と区別） | `Some T` |
| `Nullable T` | デコードエラー | `Null` | `Value T` |
| `Nullish T` | 欠損 | `Null` | `Present T` |

## 複数エラー収集とカスタム実装

`@schema.decodeAll` や `@schema.array` を使うと、最初の 1 件で止まらず全フィールドの検証エラーを収集できます。独自の文字列表現（`std/semver`・`std/ip` 等）を扱う場合は `impl @schema.Schema for T` を手書きします。

> [!WARNING]
> 旧連結リスト型および旧リスト用スキーマ関数は完全に廃止されています。配列スキーマには `Array` と `@schema.array` を使ってください。

## 次に読むページ

- [Quoting（`Expr t`）と `comptime`](quoting-and-comptime.md) — コンパイル時検証と静的ビュー生成。
- [`wasm-jspi` と Effect-TS 連携](../guides/wasm-jspi.md) — 生成された `.d.ts` を TypeScript と共有する。
