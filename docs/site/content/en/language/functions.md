---
title: "Values, Variables & Functions"
description: "Write typed top-level functions, immutable let bindings, lambdas, recursion, and three-level visibility modifiers."
section: "Language Guide"
sectionOrder: 2
group: "Fundamentals"
groupOrder: 1
order: 2
slug: "language/functions"
---

# Values, Variables & Functions

Functions are first-class values in Tsukuyomi. Top-level functions carry an explicit signature line followed by an equation line, documenting return types, errors, and capabilities in one place.

## Function Signatures and Definitions

```tky
pub fn add : Int -> Int -> Int
pub fn add a b = a + b

pub fn greet : String -> String
pub fn greet name = "Hello, " ++ name
```

Zero-argument functions take `Unit` and are written `()`:

```tky
pub fn greeting : Unit -> String
pub fn greeting () = "Tsukuyomi"
```

## Visibility Levels

Declarations support three visibility levels:

| Modifier | Access Outside Package | Typical Use |
| --- | --- | --- |
| *(none)* | Private to package | Internal helpers |
| `pub` | Callable/nameable; type constructors and fields stay opaque | Encapsulated domain types |
| `pub(all)` | Full access to fields and variants | DTOs, ASTs, public configuration records |

## Immutable Bindings and Lambdas

All `let` bindings are immutable. Anonymous functions use `\x y -> expr`:

```tky
pub fn doubleAll : Array Int -> Array Int
pub fn doubleAll xs =
  let factor = 2
  @array.map (\x -> x * factor) xs
```

When a function expects a record parameter inside `@array.map`, `@array.filter`, or `@array.fold`, extract a typed top-level helper so field accesses resolve unambiguously.

## Recursion

Loops are expressed with recursion or `@array` combinators (`map`, `filter`, `fold`):

```tky
pub fn factorial : Int -> Int
pub fn factorial n =
  if n <= 1 then 1 else n * factorial (n - 1)
```

For large counts, prefer accumulator-passing tail recursion so stack usage stays constant:

```tky
fn sumLoop : Int -> Int -> Int
fn sumLoop n acc =
  if n <= 0 then acc else sumLoop (n - 1) (acc + n)

pub fn sumTo : Int -> Int
pub fn sumTo n = sumLoop n 0
```

## Placeholders with `todo`

Use `todo` or `todo "reason"` while prototyping. Development builds emit a warning and trap if reached; `--release` rejects any remaining `todo` with `TKY-TODO-001`.

```tky,ignore
pub fn notReady : Int -> Int
pub fn notReady _ = todo "implement tax rounding"
```

## Next Steps

- [Control Flow & Pattern Matching](control-flow.md) — branch cleanly with exhaustive matches.
- [Mutability & `Mut`](mutability.md) — use controlled local mutation when building collections or buffers.
