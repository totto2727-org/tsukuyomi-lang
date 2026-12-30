---
title: "5 分ツアー"
description: "値・レコード・ADT・パイプライン・Option・型付き Effect・精化型・テストを短いコードで通して体験します。"
section: "導入ガイド"
sectionOrder: 1
group: ""
groupOrder: 0
order: 4
slug: "getting-started/tour"
---

# 5 分ツアー

細分化された言語ガイドへ進む前に、日常的に書く Tsukuyomi コードの雰囲気を短い例で一通り確認します。

## 1. 値・レコード・関数

Tsukuyomi はインデントベース（オフサイドルール）で、既定は不変束縛です。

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

## 2. 代数的データ型とパターンマッチ

`match` は網羅性検査が必須で、`when` ガードで条件を追加できます。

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

`Array` は既定で不変です。`@array.get` は `Option` を返すため、範囲外アクセスが暗黙にクラッシュすることはありません。

```tky
pub fn firstLabel : Array String -> String
pub fn firstLabel items =
  match @array.get items 0 with
    | Some s -> s
    | None -> "untitled"
```

## 4. 型付きエラーとケーパビリティ

関数シグネチャには「戻り値・エラー集合（`! [E]`）・必要ケーパビリティ（`with { R }`）」の 3 軸が明記されます。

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

## 5. 精化型と同一ファイルテスト

精化型を使うと、不正な値の構築そのものを型と契約で排除できます。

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

- [構文とオフサイドルール](../language/syntax.md) — 言語ガイドを基礎から読む。
- [Capability と Layer](../language/capabilities-and-layers.md) — 本番とテストの依存を型安全に差し替える。
- [精化型と契約](../language/refinements-and-contracts.md) — 実行時チェックをリリース時の静的証明へ引き上げる。
