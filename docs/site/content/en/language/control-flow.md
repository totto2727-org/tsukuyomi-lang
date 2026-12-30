---
title: "Control Flow & Pattern Matching"
description: "Use expression-oriented if/then/else, exhaustive match expressions, pattern guards with when, and Option/Result handling."
section: "Language Guide"
sectionOrder: 2
group: "Fundamentals"
groupOrder: 1
order: 3
slug: "language/control-flow"
---

# Control Flow & Pattern Matching

Every control-flow construct in Tsukuyomi is an expression that returns a value. Both branches of `if` must share the same type, and every `match` must cover all possible constructors.

## Conditional Expressions (`if / then / else`)

```tky
pub fn classifyTemp : Int -> String
pub fn classifyTemp c =
  if c < 0 then "freezing"
  else if c < 20 then "cool"
  else if c < 30 then "warm"
  else "hot"
```

For side-effect-only checks, return `Unit` (`()`) in the `else` branch.

## Exhaustive Pattern Matching

`match` inspects variants, tuples, literals, and nested records:

```tky
pub(all) type Status =
  | Pending
  | Running Int
  | Done String

pub fn statusLabel : Status -> String
pub fn statusLabel st =
  match st with
    | Pending -> "pending"
    | Running pct -> "running " ++ @int.toString pct ++ "%"
    | Done msg -> "done: " ++ msg
```

Omitting a constructor fails type checking so newly added enum variants immediately highlight every call site that needs attention.

## Pattern Guards (`when`)

Attach a `Bool` condition to any match arm with `when`:

```tky
pub fn grade : Int -> String
pub fn grade score =
  match score with
    | n when n >= 90 -> "A"
    | n when n >= 80 -> "B"
    | n when n >= 70 -> "C"
    | _ -> "D"
```

> [!IMPORTANT]
> Guarded arms do **not** satisfy exhaustiveness or error-erasure checks because the compiler cannot assume an arbitrary `when` expression evaluates to `true`. Always include an unguarded fallback arm.

## Matching Tuples and Nested Options

```tky
pub fn pairSum : Option Int -> Option Int -> Option Int
pub fn pairSum a b =
  match (a, b) with
    | (Some x, Some y) -> Some (x + y)
    | _ -> None
```

## Common Pitfalls

- Do not forget the leading `|` inside `match` arms or leave out the `else` branch in an `if` expression.
- Avoid catching every variant blindly with `_` on enums you expect to grow; explicit arms turn future changes into compile-time checklists.

## Next Steps

- [Primitive & Numeric Types](numerics.md) — understand integer widths, decimals, and 3-layer float safety.
- [Algebraic Data Types (Enums)](adts.md) — design domain models that make invalid states unrepresentable.
