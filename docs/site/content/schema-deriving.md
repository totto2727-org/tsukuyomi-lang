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

## 複数フィールドの条件を `record ... where` に書く {#record-where}

開始日が終了日を超えないことを、レコードの宣言で指定できます。開始日と終了日が同じ場合も条件を満たします。

```tky
pub(all) record DateRange {
  start : Int,
  end : Int
} where self.start <= self.end deriving (Schema)

pub fn makeRange : Int -> Int -> DateRange ! [RefinementError]
pub fn makeRange start end =
  DateRange.decode { end = end, start = start }
```

`DateRange.decode` は `{ start : Int, end : Int } -> DateRange ! [RefinementError] with {}` です。フィールドをすべて含む匿名レコードを 1 個受け取り、名前で各値を対応付けます。述語内の `self` は検証前の匿名レコードです。述語はエラーも能力も要求しない `Bool` 式にします。条件が偽なら `RefinementError` が発生します。

定義元でも `DateRange { ... }` による直接構築はできません。`pub(all)` では別パッケージからも `.decode` とフィールドの読み出しを利用できます。オペークな `pub record` の `.decode` とフィールドは定義元に限られます。`.decode` は `deriving (Schema)` を省いても生成されます。外部関数の戻り値や公開 ABI の引数では通常の型で入力を受け取り、境界で検証してください。

`DateRange.schema` は全フィールドのデコードに成功してから同じ条件を検査します。条件違反は `DecodeError` になり、パスはレコード全体を指します。たとえば `Reservation` の `range` に入れた場合、開始日が終了日を超えれば `$.range`、開始日が文字列なら `$.range.start` です。単一レコードをペイロードに持つ ADT でも同じ検査が行われます。JSON Schema や TypeScript の構造型だけではこの条件を保証できません。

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

## 複数のエラーをまとめて受け取る {#decode-all}

最初の違反で止めるには `@schema.decodeString`、複数の違反を返すには `@schema.decodeStringAll` を使います。すでにパースした JSON 値には `@schema.decodeAll` を使えます。

```tky
let input = "[{\"start\":5,\"end\":1},{\"start\":false}]"
let result = @schema.decodeStringAll (@schema.array DateRange.schema) input 3
```

この例では、結果が `@result.Err` のときの `Array DecodeError` に、順に `$[0]`、`$[1].start`、`$[1].end` が入ります。1 件目は日付の前後関係、2 件目は型、3 件目は必須フィールドの欠落です。各エラーのパスと説明は `@schema.decodeErrorParts` で取り出せます。フィールドのデコードが失敗したレコードでは、全体の述語を実行しません。

最後の引数は入力全体で共有する上限です。1〜100 に丸め、上限に達すると検査を止めます。JSON の構文エラーは `$` の 1 件です。HTTP の本文サイズ制限は別に設定します。

## 手書き Schema と JSON 表現 {#custom-schema}

型の所有パッケージで `impl @schema.Schema for T` を定義すると、`T.schema` と親の `deriving (Schema)` が同じ実装を使います。同じ型に明示実装と自動導出の両方は指定できません。手書きのデコーダとエンコーダには `@schema.make decode encode jsonSchema` を使います。独自に複数の違反を収集する場合は、レコードの第 4 フィールド `collect` を実装します。

`Uuid`、`DateTime`、`Url`、`Ipv4`、`Ipv6`、`IpAddr`、`@semver.Version` の JSON 表現は文字列です。明示実装のあるレコードを ADT の単一ペイロードにすると、その JSON 表現が `value` に入ります。

## 保存済みの IP アドレスとバージョンを移行する {#wire-migration}

新しいデコーダは旧形式のオブジェクトを受け付けません。次の表は同じ値を旧版と新版で `@schema.encodeString` に渡した結果です。

| 型 | 旧 JSON | 新 JSON |
| --- | --- | --- |
| `Ipv4` | `{"a":192,"b":0,"c":2,"d":1}` | `"192.0.2.1"` |
| `Ipv6` | `{"h0":8193,"h1":3512,"h2":0,"h3":0,"h4":0,"h5":0,"h6":0,"h7":1}` | `"2001:db8::1"` |
| `IpAddr` | `{"_tag":"V4","a":192,"b":0,"c":2,"d":1}` | `"192.0.2.1"` |
| `Cidr` | `{"_tag":"CidrV4","addr":{"a":192,"b":0,"c":2,"d":0},"prefixLen":24}` | `{"_tag":"CidrV4","addr":"192.0.2.0","prefixLen":24}` |
| `@semver.Version` | `{"build":["build","7"],"major":1,"minor":2,"patch":3,"prerelease":[{"_tag":"PreAlphaNum","value":"rc"},{"_tag":"PreNumeric","value":1}]}` | `"1.2.3-rc.1+build.7"` |

1. 書き込みを止めてバックアップを取り、旧版の `@schema.decodeString` で対象の値を読みます。
2. `@ip.ipv4ToString`、`@ip.ipv6ToString`、`@ip.toString`、`@semver.toString` で文字列に変換し、別の保存先に JSON として書き出します。
3. 新版で再度デコードし、件数と値を照合します。バージョンは `@semver.eqWithBuild` でビルド情報まで確認します。失敗や不一致があれば元データを残して修正し、全件一致してから読み書きを切り替えます。

`Cidr` の `addr` や `VersionRange` 内の `Comparator.version` も対象です。`Published @semver.Version` のような単一ペイロードでは、旧版でタグと並んでいた各フィールドを `{"_tag":"Published","value":"1.2.3-rc.1+build.7"}` のように `value` にまとめます。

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

`--target wasm-jspi` に `--emit-js` を付けると、4 値表現を保った `.mjs` / `.d.ts` が生成されます。

```text
Option String                  -> tag?: string
Nullable String                -> deletedAt: string | null
Nullish String                 -> bio?: string | null
Option (Nullable String)       -> nickname?: string | null
```

> [!TIP]
> ビルド手順は [WebAssembly ターゲット](wasm-targets.md) を参照してください。
