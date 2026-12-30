---
title: "A 5-Minute Tour"
description: "Walk through Tsukuyomi values, pipelines, pattern matching, Option/Result, typed effects, refinements, and tests."
section: "Getting Started"
sectionOrder: 1
group: ""
groupOrder: 0
order: 4
slug: "getting-started/tour"
---

# A 5-Minute Tour

This tour gives you a fast, hands-on feel for everyday Tsukuyomi code before diving into the subdivided Language Guide chapters.

## 1. Values, Records, and Functions

Tsukuyomi uses indentation (offside rule), immutable bindings by default, and lightweight record syntax:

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

## 2. Algebraic Data Types and Pattern Matching

All `match` expressions must be exhaustive. Guards (`when`) refine branches cleanly:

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

## 3. Pipelines and Safe Collections

Arrays are immutable by default. Safe lookups return `Option` (re-exported by `std/prelude`), so out-of-bounds indexing never crashes silently:

```tky
pub fn firstLabel : Array String -> String
pub fn firstLabel items =
  match @array.get items 0 with
    | Some s -> s
    | None -> "untitled"
```

## 4. Typed Errors and Capabilities

A function signature declares three orthogonal dimensions: its return type, its error set (`! [E]`), and its required capabilities (`with { R }`):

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

## 5. Refinements and Co-located Tests

Constrained types forbid invalid values from ever being constructed:

```tky
pub type Percentage = Int where self >= 0 && self <= 100

pub fn halfPercent : Percentage -> Percentage
pub fn halfPercent p = p / 2

test "halfPercent divides valid percentages" =
  match Percentage.decode 80 with
    | Ok p -> @test.assertEq (halfPercent p) 40
    | Err _ -> @test.fail "expected valid percentage"
```

## Where to Go Next

- [Syntax & Offside Rule](../language/syntax.md) — start the Language Guide from the fundamentals.
- [Capabilities & Layers](../language/capabilities-and-layers.md) — wire production and test dependencies cleanly.
- [Refinements & Contracts](../language/refinements-and-contracts.md) — turn runtime invariants into release-time proofs.
