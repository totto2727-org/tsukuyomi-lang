---
title: "Records & Anonymous Records"
description: "Define named records with controlled visibility, construct and update fields cleanly, and use closed anonymous records."
section: "Language Guide"
sectionOrder: 2
group: "Type System"
groupOrder: 2
order: 2
slug: "language/records"
---

# Records & Anonymous Records

Records group named fields into product types with flat, cache-friendly memory layouts (`<= 48 B` structs pass by value without heap allocation).

## Named Records and Visibility

Use `pub(all) record` to expose field names and construction outside the defining package, or `pub record` to keep construction internal while still exposing the type name:

```tky
pub(all) record User {
  id : Int,
  name : String,
  active : Bool
}

pub fn makeUser : Int -> String -> User
pub fn makeUser id name =
  User { id = id, name = name, active = true }

pub fn displayName : User -> String
pub fn displayName u =
  if u.active then u.name else u.name ++ " (inactive)"
```

## Immutable Updates

Records are immutable. Construct a new record copying unchanged fields:

```tky,ignore
pub fn deactivate : User -> User
pub fn deactivate u =
  User { id = u.id, name = u.name, active = false }
```

## Destructuring

Match or bind fields directly:

```tky,ignore
pub fn userId : User -> Int
pub fn userId u =
  let User { id, name = _, active = _ } = u
  id
```

## Closed Anonymous Records

For local return shapes or ad-hoc bundles that do not deserve a nominal type, Tsukuyomi supports **closed anonymous records** (exact field sets, without open row polymorphism):

```tky
pub fn splitName : String -> { first : String, length : Int }
pub fn splitName name =
  { first = name, length = @str.len name }
```

## Constrained Records (`record ... where`)

To enforce cross-field invariants at construction time, attach a `where` clause. See [Refinements & Contracts](refinements-and-contracts.md) for `record ... where` and `<Type>.decode`.

## Next Steps

- [Algebraic Data Types (Enums)](adts.md) — model mutually exclusive alternatives.
- [Schema & `deriving (Schema)`](schema.md) — convert records to and from JSON safely.
