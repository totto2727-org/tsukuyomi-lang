---
title: "型付きエラー（raise / catch と Option / Result）"
description: "値として返す Option / Result とエラーチャネル（! [E]）の使い分け、raise / catch、組み込みの 7 つのエラー型を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "Effect とエラー処理"
groupOrder: 4
order: 1
slug: "language/errors"
---

# 型付きエラー（`raise` / `catch` と `Option` / `Result`）

Tsukuyomi では、「値がない」「パースに失敗した」といった日常的な結果を `Option` / `Result` で表し、早期リターンを伴う失敗は型付きのエラーチャネル（`! [E]`）で追跡します。

## 値で返すエラー: `Option` と `Result`

`Option` と `Result` はどちらも `std/prelude` に含まれており、モジュール修飾なしで使えます。

```tky
pub fn divideSafe : Int -> Int -> Result Int String
pub fn divideSafe a b =
  if b == 0 then Err "division by zero"
  else if b == -1 then Err "signed overflow guard"
  else Ok (a / b)
```

## エラーチャネル: `error` / `raise` / `catch`

`pub error` でエラー型を宣言し、関数シグネチャの `! [E]` に発生しうるエラーを列挙します。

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

列挙されたすべてのエラー型を `catch` で処理すると、エラー集合は空（`! Never`）になります。

## 例外テーブルを使わないコンパイル

Capability を要求しない失敗可能な関数は、LLVM バックエンドでボックス化しない多値返却（unboxed multi-value return）へとコンパイルされます。例外オブジェクトのヒープ確保や、スタック巻き戻し用のテーブルは不要です。

## 組み込みの 7 つのエラー型

| エラー型 | 主な用途 |
| --- | --- |
| `IoError` | ファイルシステム・ネットワーク・プロセスなどの入出力エラー |
| `RefinementError` | `where` / `record ... where` の `<Type>.decode` による検証失敗 |
| `TimeoutError` | タイムアウト |
| `TsEvalError` | JS/TS ブリッジでの評価失敗 |
| `SwiftBridgeError` | macOS/iOS の Swift ブリッジでの失敗 |
| `KotlinBridgeError` | Android の Kotlin ブリッジでの失敗 |
| `GoError` | Go ブリッジでの失敗 |

## よくある落とし穴

- `catch` 内で `when` ガードを付けた分岐は、そのエラー型を網羅したとはみなされないため、エラー集合から取り除けません。
- その場で復旧できない `IoError` は握りつぶさず、型付きエラーのまま呼び出し元へ伝播させてください。

## 次に読むページ

- [Capability と Layer](capabilities-and-layers.md) — `with { R }` による依存性注入。
- [リソース管理（Scope）と Effect Handler](scopes-and-handlers.md) — 失敗や中断が起きてもリソースを確実に解放する。
