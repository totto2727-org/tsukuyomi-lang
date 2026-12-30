---
title: "Refinement Types & Contracts"
description: "Constrain domains with where, enforce multi-field invariants with record ... where, and prove requires/ensures obligations under --release."
section: "Language Guide"
sectionOrder: 2
group: "Refinements & Metaprogramming"
groupOrder: 6
order: 1
slug: "language/refinements-and-contracts"
---

# Refinement Types & Contracts

Refinement types attach logical predicates directly to types, while contracts (`requires` / `ensures`) specify function preconditions and postconditions verified by the compiler.

## Refined Type Aliases (`where`)

```tky
pub type PositiveInt = Int where self > 0

pub fn addPositive : PositiveInt -> PositiveInt -> PositiveInt ! [RefinementError]
pub fn addPositive a b = PositiveInt.decode (a + b)

pub fn parsePositive : Int -> PositiveInt ! [RefinementError]
pub fn parsePositive n = PositiveInt.decode n
```

External values must enter through `<Type>.decode`, which returns `T ! [RefinementError]`.

## Multi-Field Record Invariants (`record ... where`)

Use `record ... where` to forbid invalid cross-field states at construction time:

```tky
pub(all) record DateRange {
  start : Int,
  end : Int
} where self.start <= self.end

pub fn makeRange : Int -> Int -> DateRange ! [RefinementError]
pub fn makeRange s e =
  DateRange.decode { start = s, end = e }
```

Direct `DateRange { start = 10, end = 5 }` construction outside validated paths is rejected.

## Function Contracts (`requires` / `ensures`)

Attach preconditions and postconditions directly to function signatures. Pure `Bool` helper functions are automatically inlined up to depth 4 during proving:

```tky,ignore
pub fn clampPercent : Int -> Int
  requires true
  ensures result >= 0 && result <= 100
pub fn clampPercent n =
  if n < 0 then 0 else if n > 100 then 100 else n
```

- In **dev builds**, the compiler inserts runtime guards.
- In **`--release` builds**, obligations must be statically discharged; unproven sites fail with `TKY-PROVE-001` and print a counterexample.
- In **`tky test`**, the toolchain synthesizes constraint tests under `_build/cache/synth_constraints/` (`--pbt-runs 32`).

## Proof Tip: Guarding `@array.at`

`@array.at arr idx` declares the precondition `0 <= idx && idx < @array.len arr`. Guard with an explicit bounds check or prefer `@array.get` / `@array.getOr`.

## Next Steps

- [Schema & `deriving (Schema)`](schema.md) — validate external JSON directly into refined types.
- [Formal Verification with FSL 5](../guides/formal-verification.md) — model stateful protocols with `*.fsl`.
