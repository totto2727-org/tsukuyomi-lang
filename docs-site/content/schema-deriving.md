---
title: "Schema と deriving (Schema)"
description: "deriving (Schema) による自動導出、4 値フィールド意味論 (Option/Nullable/Nullish/Option (Nullable a))、JSON 変換と .d.ts 出力。"
section: "標準ライブラリ"
order: 7
slug: "schema-deriving"
---

# Schema と `deriving (Schema)`

Tsukuyomi の `std/schema`（`@schema`）とコンパイラ組み込みの `deriving (Schema)` は、型安全な双方向エンコード／デコード、精化型の境界検証、および TypeScript `.d.ts` 連携を提供します。

## `deriving (Schema)` の基本 {#deriving}

精化型、`pub record`（オペーク型）、`pub(all) record`、ADT のいずれにも `deriving (Schema)` を付与できます。

```tky
pub type PositiveInt = Int where self > 0 deriving (Schema)

-- オペークレコード: フィールドを非公開のまま境界デコードを保証
pub record OpaqueAccount {
  id : PositiveInt,
  email : String
} deriving (Schema)

pub fn accountEmail : OpaqueAccount -> String
pub fn accountEmail acc = acc.email

pub(all) type Role =
  | Admin
  | Member
  | Guest
  deriving (Schema)

pub(all) record ChangesPayload {
  summary : String,
  blocking : Bool,
  note : Option String
} deriving (Schema)

pub(all) type Review =
  | Approved
  | ChangesRequested ChangesPayload
  | Escalated Int
  | Point Int Int
  deriving (Schema)
```

生成されたスキーマは `<TypeName>.schema` として公開され、`@schema.decodeString` / `@schema.encodeString` で JSON 文字列と相互変換できます。デコード失敗時はパス情報付きの `@schema.DecodeError` が送出されます。

```tky
let decoded =
  @schema.decodeString PositiveInt.schema "42"
    |> catch
      | @schema.DecodeError { path, message } ->
        let _ = @io.eprintln (path ++ ": " ++ message)
        0
```

## 4 値フィールド意味論 {#four-way}

JSON / TypeScript の API 境界で頻発する「キー欠損（`undefined`）」と「明示的 `null`」の混同を防ぐため、4 種類のフィールド型を厳密に区別します。

```tky
pub(all) record PatchUser {
  id : PositiveInt,
  tag : Option String,
  deletedAt : Nullable String,
  bio : Nullish String,
  nickname : Option (Nullable String)
} deriving (Schema)
```

| `.tky` の型 | JSON キー欠損 | JSON 値 `null` | JSON 値 `"alice"` | 主な用途 |
| --- | --- | --- | --- | --- |
| `Option a` | `None` | **DecodeError** | `Some "alice"` | 任意プロパティ（`prop?: T`） |
| `Nullable a` | **DecodeError** | `Null` | `Value "alice"` | 必須だが null 許容（`prop: T \| null`） |
| `Nullish a` | `Missing` / `Null` | `Missing` / `Null` | `Value "alice"` | 欠損と `null` を同一視（`prop?: T \| null`） |
| `Option (Nullable a)` | `None` | `Some Null` | `Some (Value "alice")` | PATCH 更新 API（未指定／消去／更新の 3 状態） |

> [!IMPORTANT]
> `Option (Nullable a)` を使うことで、PATCH リクエストにおける「変更しない（欠損）」「値を消去する（`null`）」「新しい値に更新する（文字列）」をコンパイラレベルで取り違えなく扱えます。

## スキーマコンビネータ（`@schema`） {#combinators}

手書きスキーマや導出スキーマの拡張に利用できる主なコンビネータです。

| 関数 | シグネチャ概要 | 説明 |
| --- | --- | --- |
| `@schema.int ()` / `bool` / `string` / `unit` | `Unit -> Schema T` | 基本プリミティブスキーマ |
| `@schema.jsonValue ()` | `Unit -> Schema @json.JsonValue` | 生 JSON 値の透過スキーマ |
| `@schema.array` / `list` / `map` | `Schema a -> Schema (C a)` | コレクションスキーマ |
| `@schema.option` / `nullable` / `nullish` | `Schema a -> Schema (... a)` | 4 値フィールド用コンビネータ |
| `@schema.nullishAsNull` | `String -> Schema a -> Schema a` | エンコード時に欠損を `null` として出力 |
| `@schema.refine` | `String -> (a -> Bool) -> Schema a -> Schema a` | 任意の述語検査とエラーメッセージ付与 |
| `@schema.transform` | `(a -> b ! [DecodeError]) -> (b -> a) -> Schema a -> Schema b` | 双方向変換（Newtype や時刻変換など） |
| `@schema.stringEnum` | `List (String, a) -> Schema a` | 文字列列挙とバリアントの対応付け |
| `@schema.withTagField` | `String -> Schema a -> Schema a` | ADT 判別タグフィールド名の指定 |
| `@schema.decodeString` | `Schema a -> String -> a ! [DecodeError]` | JSON 文字列からのデコード |
| `@schema.encodeString` | `Schema a -> a -> String` | JSON 文字列へのエンコード |

```tky
let portSchema =
  @schema.int ()
    |> @schema.refine "port must be 1..65535" (\p -> p >= 1 and p <= 65535)
```

## TypeScript `.d.ts` 出力 {#dts}

Wasm ターゲット（`--target wasm-core` / `wasm-jspi` で `--emit-js` 指定時）では、`deriving (Schema)` と公開 API の型情報から `effect@4.1.5` 対応の `.mjs` および `.d.ts` バインディングが生成されます。4 値フィールド表現はそのまま TypeScript 側のオプショナル／`null` 合併型に対応付けられ、JavaScript / TypeScript 消費側でも型安全性が保たれます。

```text
--tky--                              -- .d.ts --
Option String                        tag?: string
Nullable String                      deletedAt: string | null
Nullish String                       bio?: string | null
Option (Nullable String)             nickname?: string | null
```

> [!TIP]
> 実際の Wasm ラッパー生成と消費側検証は [WebAssembly ターゲット](wasm-targets.md) および `examples/schema_demo`、`examples/wasm_jspi_demo` を確認してください。
