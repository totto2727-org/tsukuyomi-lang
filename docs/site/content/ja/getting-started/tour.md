---
title: "5 分ツアー"
description: "値・レコード・Enum・パターンマッチ・Option・型付き Effect・篩型（Refinement Types）・テストを短いコードで順に見ていきます。"
section: "はじめに"
sectionOrder: 1
group: ""
groupOrder: 0
order: 4
slug: "getting-started/tour"
---

# 5 分ツアー

各論の言語ガイドに進む前に、普段書く Tsukuyomi のコードがどのような見た目と書き心地になるかを短い例でざっと確認しましょう。

## 1. 値・レコード・関数

Tsukuyomi はインデントベースのブロック構文（Off-side rule）を採用しており、束縛は既定で不変です。レコードの定義もシンプルに書けます。

```tky
pub(all) record Point {
  x : Int,
  y : Int
}

pub fn manhattan : Point -> Point -> Int
pub fn manhattan a b =
  let dx = if a.x >= b.x then a.x - b.x else b.x - a.x
  let dy = if a.y >= b.y then a.y - b.y else b.y - a.y
  dx + dy
```

## 2. Enum（代数的データ型）とパターンマッチ

`match` 式には網羅性検査がかかります。分岐に条件を足したいときは `when` ガードを使います。

```tky
pub(all) type Shape =
  | Circle Int
  | Rect Int Int

pub fn describeShape : Shape -> String
pub fn describeShape shape =
  match shape with
    | Circle r when r <= 0 -> "empty circle"
    | Circle r -> "circle r=" ++ @int.toString r
    | Rect w h -> "rect " ++ @int.toString w ++ "x" ++ @int.toString h
```

## 3. パイプラインと安全なコレクション

`Array` は既定で不変です。`@array.get` のような安全な参照は `std/prelude` 由来の `Option` を返すため、範囲外アクセスが気づかないうちにクラッシュすることはありません。

```tky
pub fn firstLabel : Array String -> String
pub fn firstLabel items =
  match @array.get items 0 with
    | Some s -> s
    | None -> "untitled"
```

## 4. 型付きエラーと Capability

関数シグネチャには「戻り値の型」「起こり得るエラー集合（`! [E]`）」「必要な Capability（`with { R }`）」の 3 つが明示されます。

```tky
pub error AuthError { message : String }

pub capability ClockRead {
  nowUnix : Unit -> Int ! Never
}

pub fn requireFresh : Int -> Int -> Int ! [AuthError] with { ClockRead }
pub fn requireFresh issuedAt maxAge =
  let now = ClockRead.nowUnix ()
  if now - issuedAt > maxAge then
    raise (AuthError { message = "token expired" })
  else
    now
```

## 5. 篩型（Refinement Types）と同一ファイルテスト

篩型（Refinement Types）を使うと、制約を満たさない値がそもそも生成できないよう型と契約で防げます。

```tky
pub type Percentage = Int where self >= 0 && self <= 100

pub fn halfPercent : Percentage -> Percentage
pub fn halfPercent p = p / 2

test "halfPercent divides valid percentages" =
  match Percentage.decode 80 with
    | Ok p -> @test.assertEq (halfPercent p) 40
    | Err _ -> @test.fail "expected valid percentage"
```

## 次に読むページ

- [基本構文とインデント](../language/syntax.md) — 言語ガイドを基礎から読み進める。
- [Capability と Layer](../language/capabilities-and-layers.md) — 本番用とテスト用の依存を型安全に差し替える。
- [篩型（Refinement Types）と契約](../language/refinements-and-contracts.md) — 実行時の不変条件をリリースビルド時の静的証明へ引き上げる。
