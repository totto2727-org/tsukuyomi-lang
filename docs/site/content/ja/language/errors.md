---
title: "型付きエラー（raise/catch と Option/Result）"
description: "値レベルの Option/Result と型付きエラーチャネル（! [E]）の使い分け、raise/catch、組み込み 7 エラー型を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "Effect とエラー処理"
groupOrder: 4
order: 1
slug: "language/errors"
---

# 型付きエラー（`raise`/`catch` と `Option`/`Result`）

Tsukuyomi では、通常の「値がない／パース失敗」を表す `Option` / `Result` と、早期リターンを型で追跡するエラーチャネル（`! [E]`）を使い分けます。

## 値レベル: `Option` と `Result`

どちらも `std/prelude` で無修飾公開されています。

```tky
pub fn divideSafe : Int -> Int -> Result Int String
pub fn divideSafe a b =
  if b == 0 then Err "division by zero"
  else if b == -1 then Err "signed overflow guard"
  else Ok (a / b)
```

## 効果レベル: `error` / `raise` / `catch`

`pub error` でエラー型を宣言し、シグネチャの `! [E]` で列挙します。

```tky
pub error NotFoundError { key : String }
pub error ValidationError { reason : String }

pub fn loadPort : String -> Int ! [NotFoundError, ValidationError]
pub fn loadPort raw =
  if raw == "" then
    raise (NotFoundError { key = "PORT" })
  else
    match @str.parseInt raw with
      | Some n when n > 0 -> n
      | _ -> raise (ValidationError { reason = "must be positive" })

pub fn portOrDefault : String -> Int
pub fn portOrDefault raw =
  loadPort raw
    |> catch
      | NotFoundError { key = _ } -> 8080
      | ValidationError { reason = _ } -> 8080
```

すべてのエラー型を `catch` で処理すると、エラー集合は空（`! Never`）に消去されます。

## ゼロコストなコンパイル

ケーパビリティを持たない失敗関数は、LLVM バックエンドで非ボックス多値返却にコンパイルされ、例外オブジェクトのヒープ確保やスタック巻き戻しテーブルを必要としません。

## 組み込み 7 エラー型

| エラー型 | 主な用途 |
| --- | --- |
| `IoError` | FS / ネットワーク / プロセス等の入出力失敗 |
| `RefinementError` | `where` / `record ... where` の `<Type>.decode` 失敗 |
| `TimeoutError` | タイムアウト |
| `TsEvalError` | JS/TS ブリッジ評価失敗 |
| `SwiftBridgeError` | macOS/iOS Swift ブリッジ失敗 |
| `KotlinBridgeError` | Android Kotlin ブリッジ失敗 |
| `GoError` | Go ブリッジ失敗 |

## よくある落とし穴

- `catch` 内の `when` ガード付きアームはエラーを型から消去できません。
- 復旧できない境界で `IoError` を握りつぶさず、上位レイヤーへ型付きのまま伝播させてください。

## 次に読むページ

- [Capability と Layer](capabilities-and-layers.md) — `with { R }` による依存性注入。
- [リソース安全（`Scope`）と代数的ハンドラ](scopes-and-handlers.md) — 失敗・中断時も解放漏れを防ぐ。
