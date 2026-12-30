---
title: "レコードと匿名レコード"
description: "可視性を制御した名前付きレコード、不変更新、分割代入、閉じた匿名レコードの使い方を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "型システム"
groupOrder: 2
order: 2
slug: "language/records"
---

# レコードと匿名レコード

レコードは、名前付きフィールドをひとまとめにする直積型です。48 バイト以下の値構造体はヒープ確保を伴わず、フラットなメモリレイアウトで配置されます。

## 名前付きレコードと可視性

パッケージ外からフィールドの参照や構築を許可するときは `pub(all) record` を、型名だけを公開して不変条件を守りたいときは `pub record` を使います。

```tky
pub(all) record User {
  id : Int,
  name : String,
  active : Bool
}

pub fn makeUser : Int -> String -> User
pub fn makeUser id name =
  User { id = id, name = name, active = true }

pub fn displayName : User -> String
pub fn displayName u =
  if u.active then u.name else u.name ++ " (inactive)"
```

## 不変更新

レコードは不変です。一部のフィールドだけを変更したい場合は、残りのフィールドを引き継いで新しいレコードを作ります。

```tky,ignore
pub fn deactivate : User -> User
pub fn deactivate u =
  User { id = u.id, name = u.name, active = false }
```

## 分割代入

```tky,ignore
pub fn userId : User -> Int
pub fn userId u =
  let User { id, name = _, active = _ } = u
  id
```

## 閉じた匿名レコード

関数の戻り値など、局所的な用途でわざわざ型名を定義したくない場合は、閉じた匿名レコードが使えます（オープンな行多相には対応していません）。

```tky
pub fn splitName : String -> { first : String, length : Int }
pub fn splitName name =
  { first = name, length = @str.len name }
```

## 制約付きレコード（`record ... where`）

フィールド間の不変条件を構築時に強制したい場合は `where` 句を記述します。詳しくは [篩型（Refinement Types）と契約](refinements-and-contracts.md) を参照してください。

## 次に読むページ

- [Enum（代数的データ型）](adts.md) — 排他的な状態やバリエーションを表現する。
- [Schema と deriving (Schema)](schema.md) — レコードを安全に JSON と相互変換する。
