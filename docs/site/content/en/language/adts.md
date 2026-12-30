---
title: "Algebraic Data Types (Enums)"
description: "Model domains with sum types, payloads, recursive enums, and flat niche-optimized runtime representations."
section: "Language Guide"
sectionOrder: 2
group: "Type System"
groupOrder: 2
order: 3
slug: "language/adts"
---

# Algebraic Data Types (Enums)

Algebraic data types (sum types) let you represent mutually exclusive states so impossible combinations cannot be constructed.

## Defining Sum Types

Use `pub(all) type` when callers need to match or build constructors directly:

```tky
pub(all) type Payment =
  | Cash
  | Card String Int
  | Invoice String

pub fn paymentSummary : Payment -> String
pub fn paymentSummary p =
  match p with
    | Cash -> "cash"
    | Card last4 cents -> "card *" ++ last4 ++ " (" ++ @int.toString cents ++ ")"
    | Invoice id -> "invoice #" ++ id
```

## Generic ADTs

Standard library types such as `Option a` and `Result a e` (re-exported by `std/prelude`) are regular generic ADTs:

```tky
pub(all) type RemoteData a =
  | Idle
  | Loading
  | Loaded a
  | Failed String

pub fn hasData : RemoteData a -> Bool
pub fn hasData state =
  match state with
    | Loaded _ -> true
    | _ -> false
```

## Recursive ADTs and Memory Layout

You do not need manual `Box` wrappers for recursive enums in Tsukuyomi. The compiler applies 4-stage monomorphization and automatic layout optimization:

- Non-recursive enums `<= 24 B` stay inline with zero heap allocation.
- Niche optimization packs `Option` of heap objects into a single pointer word.
- Oversized variants box automatically so small variants never inflate the whole enum.

## Visibility Tip

If a type represents a validated invariant (for example a normalized identifier), declare it as `pub type` instead of `pub(all) type` and expose smart constructors returning `Result` or `! [E]`.

## Next Steps

- [Generics & Traits](generics-and-traits.md) — define reusable interfaces across types.
- [Refinements & Contracts](refinements-and-contracts.md) — refine primitive and record domains with `where`.
