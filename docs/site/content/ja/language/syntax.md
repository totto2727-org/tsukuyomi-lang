---
title: "基本構文とインデント"
description: "インデントベースのブロック構文、コメント、リテラル、@alias 呼び出し、パイプライン、31 個の予約語を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "基本構文"
groupOrder: 1
order: 1
slug: "language/syntax"
---

# 基本構文とインデント

Tsukuyomi は波括弧ではなく、インデントベースのブロック構文（Off-side rule）を採用しています。記号のノイズを抑えつつ、値を返す式ベースのコードをすっきりと記述できます。

## コメントと束縛

行コメントは `--` で始めます。`=` や `then` / `else` の下にインデントした部分がブロックになり、最後に評価された式の値がそのまま結果になります。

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

インポートしたパッケージや組み込みパッケージのシンボルは、`@alias.symbol` の形で明示的に呼び出します。パイプライン演算子 `|>` を使うと、左辺の値を右辺の呼び出しの **末尾引数** に渡せます。

```tky
pub fn normalizeTag : String -> String
pub fn normalizeTag raw =
  raw
    |> @str.trim
    |> @str.trimEnd
```

## リテラル

- **文字列**: ダブルクォートで囲んだ UTF-8 文字列（`"hello"`）。結合には `++` を使います。
- **数値**: 多相リテラルとして元の表記を保持したまま扱われ、`I8`・`U64`・`BigInt`・`F32`・`F64`・`BigDecimal` など確定した型に対して厳密に範囲チェックされます。
- **真偽値**: `true` / `false`。論理演算子は `&&`・`||`・`not` です（`and`・`or` も使えます）。
- **配列**: `[1, 2, 3]`（既定は不変の `Array a`）。
- **タプル**: `("ok", 200)`。

## 予約語と文脈キーワード

字句解析器（`lexer.tky`）が予約しているキーワードは次の 31 語です。

```text
pub  all  type  record  deriving  error  capability  layer  fn  test
let  if  then  else  match  with  when  raise  catch  true  false
where  requires  ensures  todo  handle  foreign  comptime  and  or  not
```

また、宣言の位置に限り、文脈キーワードとして `trait`・`impl`・`export`・`effect`・`scoped`・`pure`・`async` も使えます。

## フォーマット

`tky fmt` と `tky check` で、2 スペースのインデントと標準のスペース配置を検査できます。

```sh
tky fmt .
tky fmt --check .
```

## よくある落とし穴

- インデントには常に 2 スペースを使います。
- 同じブロック内に並ぶ `let` 行は、先頭の列を揃えてください。
- 関数本体を `{ ... }` で囲む必要はありません。波括弧はレコード、Capability、Layer、エフェクト集合（`with { Io }`）の記述に使います。

## 次に読むページ

- [値・変数・関数](functions.md) — シグネチャ、ラムダ、再帰、可視性。
- [制御フローとパターンマッチ](control-flow.md) — `if`、`match`、`when` ガード、網羅性検査。
