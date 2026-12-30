---
title: "構文とオフサイドルール"
description: "Tsukuyomi のインデントブロック、コメント、リテラル、@alias 呼び出し、パイプライン、31 個の予約語を学びます。"
section: "言語ガイド"
sectionOrder: 2
group: "基本構文"
groupOrder: 1
order: 1
slug: "language/syntax"
---

# 構文とオフサイドルール

Tsukuyomi は波括弧の代わりにインデント（オフサイドルール）でブロックを区切ります。定型記号を減らし、式志向の読みやすいコードを書けます。

## コメントと束縛

行コメントは `--` で始めます。`=` や `then`/`else` の下にインデントした式がブロックになり、最後の式の値が返ります。

```tky
-- 波括弧を使わずにスコアを 0..100 に収める。
pub fn clampScore : Int -> Int
pub fn clampScore score =
  let lo = 0
  let hi = 100
  if score < lo then lo
  else if score > hi then hi
  else score
```

## パッケージ修飾呼び出しとパイプライン

インポート済みパッケージや組み込みパッケージは `@alias.symbol` で呼び出します。パイプライン演算子 `|>` は左辺の値を右辺呼び出しの **末尾引数** に渡します。

```tky
pub fn normalizeTag : String -> String
pub fn normalizeTag raw =
  raw
    |> @str.trim
    |> @str.trimEnd
```

## リテラル

- **文字列**: ダブルクォート UTF-8 文字列（`"hello"`）。結合は `++`。
- **数値**: 多相リテラルとして生の文字列を保持し、`I8`・`U64`・`BigInt`・`F32`・`F64`・`BigDecimal` などの確定型に対して厳密に範囲検査されます。
- **真偽値**: `true` / `false`。論理演算子は `&&`・`||`・`not`（`and`・`or` も使用可）。
- **配列**: `[1, 2, 3]`（既定は不変 `Array a`）。
- **タプル**: `("ok", 200)`。

## 予約語と文脈キーワード

字句解析器（`lexer.tky`）が予約しているキーワードは 31 語です。

```text
pub  all  type  record  deriving  error  capability  layer  fn  test
let  if  then  else  match  with  when  raise  catch  true  false
where  requires  ensures  todo  handle  foreign  comptime  and  or  not
```

宣言位置では文脈キーワードとして `trait`, `impl`, `export`, `effect`, `scoped`, `pure`, `async` も受理されます。

## フォーマット

`tky fmt` および `tky check` が 2 スペースインデントと標準のスペース配置を検証します。

```sh
tky fmt .
tky fmt --check .
```

## よくある落とし穴

- インデントは常に 2 スペースを使います。
- 同じブロック内の `let` 行は先頭列を揃えてください。
- 関数本体を波括弧 `{ ... }` で囲まないでください。波括弧はレコード、Capability、Layer、エフェクト集合（`with { Io }`）に使います。

## 次に読むページ

- [値・変数・関数](functions.md) — シグネチャ、ラムダ、再帰、可視性。
- [制御フローとパターンマッチ](control-flow.md) — `if`、`match`、`when` ガードと網羅性。
