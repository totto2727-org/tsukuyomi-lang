---
title: "Primitive & Numeric Types"
description: "Explore Unit, Bool, String, Never, the two polymorphic numeric families (Int a and Frac a), BigDecimal, Complex, and 3-layer float safety."
section: "Language Guide"
sectionOrder: 2
group: "Type System"
groupOrder: 2
order: 1
slug: "language/numerics"
---

# Primitive & Numeric Types

Tsukuyomi separates integer and fractional numbers into explicit, non-converting type hierarchies so precision loss and NaN bugs cannot slip in silently.

## Core Primitives

| Type | Description |
| --- | --- |
| `Unit` | Single value `()`, used for side-effect-only functions |
| `Bool` | `true` or `false` |
| `String` | Immutable UTF-8 text (concatenated with `++`) |
| `Never` | Empty bottom type (functions that never return normally / zero errors in `! Never`) |

## Polymorphic Numeric Hierarchy

There are **no implicit numeric conversions**. Literals retain their raw text and resolve to the expected concrete type:

- **Integer family (`Int a`)**: default `Int` (`I64`), plus `I8`, `I16`, `I32`, `I64`, `U8`, `U16`, `U32`, `U64`, and arbitrary-precision `BigInt`.
- **Fractional family (`Frac a`, alias `Float a`)**: default `Float` (`F64`), plus `F32`, `F64`, and exact decimal `BigDecimal` (where `0.1 + 0.2 == 0.3`).
- **Complex**: generic `Complex a` backed by `std/num`.

```tky
pub fn totalCents : Int -> Int -> Int
pub fn totalCents price qty = price * qty

pub fn circleArea : Float -> Float
pub fn circleArea r = 3.141592653589793 * r * r
```

## Fine-Grained Operator Traits

Operators map to precise traits (`Add`, `Sub`, `Mul`, `Div`, `Rem`, `Neg`, `PartialEq`, `Eq`, `PartialOrd`, `Ord`, `Hash`):

- Unsigned integers (`U8`–`U64`) do **not** implement `Neg`.
- `BigInt`, `BigDecimal`, and `Complex` do **not** implement implicit `/` (`Div`), forcing explicit rounding or Euclidean division methods.
- Polymorphic division requires an explicit `where a : Div` bound.

## Three-Layer Floating-Point Safety

IEEE-754 floats introduce `NaN`, `-0.0`, and rounding drift. Tsukuyomi defends against them in three layers:

1. **Type layer**: Raw `F32` and `F64` implement only `PartialEq` and `PartialOrd`, **not** `Eq`, `Ord`, or `Hash` — so raw floats cannot be `Map` or `Set` keys.
2. **Wrapper & math layer**: Wrap floats in `TotalOrderFloat` or `FiniteFloat` (from `std/float` / `std/num`) when sorting or hashing, and note `std/math` raises `MathError` on non-finite results.
3. **Lint layer**: Built-in lint rules flag direct `NaN` comparisons (`TKY-LINT-007`, `no-nan-comparison`) and inexact float equality (`TKY-LINT-008`, `no-inexact-float-eq`).

## Fixed-Width Primitive Arrays

When stored in `Array`, fixed-width types (`I8`–`I64`, `U8`–`U64`, `F32`, `F64`) pack densely at 1, 2, 4, or 8 bytes per element with zero boxing overhead.

## Next Steps

- [Records & Anonymous Records](records.md) — compose structured product types.
- [Generics & Traits](generics-and-traits.md) — write polymorphic functions bounded by `Add`, `Ord`, or custom traits.
