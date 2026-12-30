---
title: "レコードと匿名レコード"
description: "可視性を制御した名前付きレコード、不変更新、分配束縛、閉じた匿名レコードの使い方を学びます。"
section: "言語ガイド"
sectionOrder: 2
group: "型システム"
groupOrder: 2
order: 2
slug: "language/records"
---

# レコードと匿名レコード

レコードは名前付きフィールドを束ねる直積型です。48 バイト以下の値構造体はヒープ確保なしにフラットなレイアウトで扱われます。

## 名前付きレコードと可視性

パッケージ外からフィールド参照・構築を許す場合は `pub(all) record`、型名のみ公開して不変条件を守りたい場合は `pub record` を使います。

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

レコードは不変です。変更のないフィールドを引き継いで新しい値を構築します。

```tky,ignore
pub fn deactivate : User -> User
pub fn deactivate u =
  User { id = u.id, name = u.name, active = false }
```

## 分配束縛

```tky,ignore
pub fn userId : User -> Int
pub fn userId u =
  let User { id, name = _, active = _ } = u
  id
```

## 閉じた匿名レコード

局所的な戻り値などにわざわざ型名を付けたくない場合は、閉じた匿名レコード（オープン行多相なし）を使えます。

```tky
pub fn splitName : String -> { first : String, length : Int }
pub fn splitName name =
  { first = name, length = @str.len name }
```

## 制約付きレコード（`record ... where`）

フィールド間の不変条件を構築時に強制したい場合は `where` 句を付けます。詳細は [精化型と契約](refinements-and-contracts.md) を参照してください。

## 次に読むページ

- [代数的データ型（Enum）](adts.md) — 排他的な状態やバリエーションを表現する。
- [Schema と `deriving (Schema)`](schema.md) — レコードを安全に JSON と相互変換する。
