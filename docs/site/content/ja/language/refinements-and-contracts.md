---
title: "篩型（Refinement Types）と契約"
description: "where による値域の制約、record ... where による不変条件、--release ビルドで必須となる契約の静的証明（TKY-PROVE-001）を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "篩型とメタプログラミング"
groupOrder: 6
order: 1
slug: "language/refinements-and-contracts"
---

# 篩型（Refinement Types）と契約

篩型（Refinement Types）は、型そのものに満たすべき述語を持たせる仕組みです。関数の事前・事後条件を `requires` / `ensures` で宣言すれば、コンパイラによる静的証明の対象になります。

## 篩型エイリアス（`where`）

```tky
pub type PositiveInt = Int where self > 0

pub fn addPositive : PositiveInt -> PositiveInt -> PositiveInt ! [RefinementError]
pub fn addPositive a b = PositiveInt.decode (a + b)

pub fn parsePositive : Int -> PositiveInt ! [RefinementError]
pub fn parsePositive n = PositiveInt.decode n
```

未検証の値から篩型の値を作るときは、`T ! [RefinementError]` を返す `<Type>.decode` を通します。

## 複数フィールドにわたる制約（`record ... where`）

```tky
pub(all) record DateRange {
  start : Int,
  end : Int
} where self.start <= self.end

pub fn makeRange : Int -> Int -> DateRange ! [RefinementError]
pub fn makeRange s e =
  DateRange.decode { start = s, end = e }
```

条件を満たさない値をレコードリテラルでそのまま生成することはできず、必ず `DateRange.decode` を通す必要があります。

## 関数契約（`requires` / `ensures`）

純粋な `Bool` ヘルパー関数は、証明時に深さ 4 まで自動で展開されます。

```tky,ignore
pub fn clampPercent : Int -> Int
  requires true
  ensures result >= 0 && result <= 100
pub fn clampPercent n =
  if n < 0 then 0 else if n > 100 then 100 else n
```

- **dev ビルド**: 関数の入口で条件をチェックするガードコードを自動挿入します。
- **`--release` ビルド**: 静的証明が必須です。証明できない場合は、反例とともに `TKY-PROVE-001` エラーになります。
- **`tky test`**: `_build/cache/synth_constraints/` 配下に制約のプロパティベーステスト（PBT）を自動生成します（既定値は `--pbt-runs 32`）。

## `@array.at` と証明のヒント

`@array.at arr idx` を呼び出すには、`0 <= idx && idx < @array.len arr` を証明できる必要があります。条件分岐で境界チェックを明示するか、安全な `@array.get` / `@array.getOr` を使ってください。

## 次に読むページ

- [Schema と deriving (Schema)](schema.md) — 外部の JSON をそのまま篩型へデコードする。
- [FSL 5 による形式検証](../guides/formal-verification.md) — 状態遷移モデルを `tky prove` で検証する。
