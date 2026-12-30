---
title: "精化型と契約（where / requires / ensures）"
description: "where による値域制約、record ... where による不変条件、--release 必須の静的契約証明（TKY-PROVE-001）を解説します。"
section: "言語ガイド"
sectionOrder: 2
group: "精化型とメタプログラミング"
groupOrder: 6
order: 1
slug: "language/refinements-and-contracts"
---

# 精化型と契約（`where` / `requires` / `ensures`）

精化型は型そのものに述語を与え、`requires` / `ensures` は関数の事前・事後条件を宣言してコンパイラによる静的証明対象にします。

## 精化型エイリアス（`where`）

```tky
pub type PositiveInt = Int where self > 0

pub fn addPositive : PositiveInt -> PositiveInt -> PositiveInt ! [RefinementError]
pub fn addPositive a b = PositiveInt.decode (a + b)

pub fn parsePositive : Int -> PositiveInt ! [RefinementError]
pub fn parsePositive n = PositiveInt.decode n
```

未検証の値は `T ! [RefinementError]` を返す `<Type>.decode` を通して取り込みます。

## 複数フィールド制約（`record ... where`）

```tky
pub(all) record DateRange {
  start : Int,
  end : Int
} where self.start <= self.end

pub fn makeRange : Int -> Int -> DateRange ! [RefinementError]
pub fn makeRange s e =
  DateRange.decode { start = s, end = e }
```

制約に違反するレコードの直接構築は禁止されます。

## 関数契約（`requires` / `ensures`）

純粋 `Bool` ヘルパー関数は証明時に深さ 4 まで自動展開されます。

```tky,ignore
pub fn clampPercent : Int -> Int
  requires true
  ensures result >= 0 && result <= 100
pub fn clampPercent n =
  if n < 0 then 0 else if n > 100 then 100 else n
```

- **dev ビルド**: 入口ガードを自動挿入。
- **`--release` ビルド**: 静的証明が必須（未証明時は反例付きで `TKY-PROVE-001` エラー）。
- **`tky test`**: `_build/cache/synth_constraints/` に制約 PBT テストを自動合成（既定 `--pbt-runs 32`）。

## `@array.at` と証明のヒント

`@array.at arr idx` は `0 <= idx && idx < @array.len arr` を要求します。明示ガードを置くか、`@array.get` / `@array.getOr` を利用してください。

## 次に読むページ

- [Schema と `deriving (Schema)`](schema.md) — 外部 JSON をそのまま精化型へデコードする。
- [FSL 5 による形式検証](../guides/formal-verification.md) — 状態遷移モデルを `tky prove` で検証する。
