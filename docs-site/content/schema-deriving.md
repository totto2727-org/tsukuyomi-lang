---
title: "Schema と deriving (Schema)"
description: "deriving (Schema) による自動導出、Option / Nullable / Nullish / Option (Nullable a)、where 精化型と <Type>.decode。"
section: "標準ライブラリ"
order: 7
slug: "schema-deriving"
---

# Schema と `deriving (Schema)`

`deriving (Schema)` を付けるだけで、JSON の相互変換・`where` 精化型の境界検査・TypeScript `.d.ts` 出力を自動生成できます。

## `deriving (Schema)` の基本 {#deriving}

精化型、オペーク `pub record`、公開 `pub(all) record`、ADT のいずれにも付与できます。

```tky
pub type PositiveInt = Int where self > 0 deriving (Schema)

pub record Account {
  id : PositiveInt,
  email : String
} deriving (Schema)

pub(all) type Review =
  | Approved
  | Escalated Int
  deriving (Schema)
```

生成された `<Type>.schema` を `@schema.decodeString` / `@schema.encodeString` に渡して変換します。

```tky
let decoded =
  (Some (@schema.decodeString PositiveInt.schema "42"))
    |> catch
      | @schema.DecodeError { path, message } ->
        let _ = @io.eprintln (path ++ ": " ++ message)
        None
```

## `where` 精化型と `<Type>.decode` {#decode}

精化型の値は、定数でも直接代入できません。検証済みの値は基底型として読み出せます。数値や文字列の制約は `where` に書き、外部入力を受け取る境界で `<Type>.decode` を呼びます。

```tky
pub type Amount = Int where self > 0 and self <= 1000000 deriving (Schema)

pub fn parseAmount : Int -> Int ! [RefinementError]
pub fn parseAmount raw =
  Amount.decode raw
```

違反時は `RefinementError` として型安全に失敗するため、呼び出し元での処理漏れをコンパイル時に検出できます。

## `Option` / `Nullable` / `Nullish` の 4 値表現 {#four-way}

JSON の「キー欠損」と「明示的 `null`」を型で区別できるため、PATCH 更新 API での取り違えを防げます。

```tky
pub(all) record PatchUser {
  id : PositiveInt,
  tag : Option String,
  deletedAt : Nullable String,
  bio : Nullish String,
  nickname : Option (Nullable String)
} deriving (Schema)
```

| 型 | キー欠損 | `null` | `"alice"` | 主な用途 |
| --- | --- | --- | --- | --- |
| `Option a` | `None` | エラー | `Some "alice"` | 任意項目（`prop?: T`） |
| `Nullable a` | エラー | `Null` | `Value "alice"` | 必須 null 許容（`prop: T \| null`） |
| `Nullish a` | `Missing` / `Null` | `Missing` / `Null` | `Value "alice"` | 欠損と `null` を同一視 |
| `Option (Nullable a)` | `None` | `Some Null` | `Some (Value "alice")` | PATCH（未変更 / 消去 / 更新） |

## コンビネータ（`@schema`） {#combinators}

手書きスキーマや追加バリデーションには `@schema` コンビネータを組み合わせます。

```tky
let portSchema =
  @schema.int ()
    |> @schema.refine "port must be 1..65535" (\p -> p >= 1 and p <= 65535)
```

| 関数 | 役割 |
| --- | --- |
| `@schema.int ()` / `bool` / `string` / `unit` | 基本型スキーマ |
| `@schema.array` / `list` / `map` | コレクションスキーマ |
| `@schema.option` / `nullable` / `nullish` | 4 値フィールド用 |
| `@schema.nullishAsNull` | 欠損を `null` として出力 |
| `@schema.refine` | 追加の検証述語を付与 |
| `@schema.transform` | 双方向変換（Newtype など） |
| `@schema.stringEnum` | 文字列列挙とバリアントの対応 |
| `@schema.withTagField` | ADT の判別フィールド名を変更 |
| `@schema.decodeString` / `encodeString` | JSON 文字列との相互変換 |

## TypeScript `.d.ts` の自動出力 {#dts}

`--target wasm-core` または `--target wasm-jspi` に `--emit-js` を付けると、4 値表現を保った `.mjs` / `.d.ts` が生成されます。

```text
Option String                  -> tag?: string
Nullable String                -> deletedAt: string | null
Nullish String                 -> bio?: string | null
Option (Nullable String)       -> nickname?: string | null
```

> [!TIP]
> ビルド手順は [WebAssembly ターゲット](wasm-targets.md) を参照してください。
