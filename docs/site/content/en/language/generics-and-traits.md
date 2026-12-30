---
title: "Generics & Traits"
description: "Write polymorphic functions, define custom trait interfaces, implement traits with impl, and use operator bounds."
section: "Language Guide"
sectionOrder: 2
group: "Type System"
groupOrder: 2
order: 4
slug: "language/generics-and-traits"
---

# Generics & Traits

Lowercase type variables (`a`, `b`, `e`) make functions and data structures generic. Traits let you require specific operations on those type variables with zero runtime boxing.

## Generic Functions

```tky
pub fn identity : a -> a
pub fn identity x = x

pub fn swapPair : (a, b) -> (b, a)
pub fn swapPair pair =
  let (x, y) = pair
  (y, x)
```

## Defining and Implementing Traits

Define an interface with `pub trait` and attach implementations with `impl ... for ...`:

```tky
pub(all) trait Describable a {
  describe : a -> String
}

pub(all) record Tag {
  name : String
}

impl Describable for Tag {
  describe = \t -> "#" ++ t.name
}
```

Built-in operator traits dispatch through operators (`+`, `-`, `*`, `==`, `<`) and `@schema.Schema` dispatches through `<Type>.schema`.

## Built-In Operator Traits

Tsukuyomi models operators through fine-grained traits:

- Arithmetic: `Add`, `Sub`, `Mul`, `Div`, `Rem`, `Neg`
- Equality & ordering: `PartialEq`, `Eq`, `PartialOrd`, `Ord`, `Hash`

```tky,ignore
pub fn average : a -> a -> a where a : Add, a : Div
pub fn average x y = (x + y) / (x / x + y / y)
```

Remember that `BigInt`, `BigDecimal`, and `Complex` intentionally omit `Div`, and raw `F32`/`F64` omit `Eq`, `Ord`, and `Hash`.

## Generated API Docs

`tky doc` extracts `trait` declarations, `impl` blocks, and function trait bounds into dedicated **Traits** and **Implementations** sections under `/api/`.

## Common Pitfalls

- `trait`, `impl`, and `for` are contextual keywords accepted at declaration positions.
- Keep trait bounds minimal so callers using specialized numeric or wrapper types are not unnecessarily restricted.

## Next Steps

- [Project Layout (`tky.mod` & `tky.pkg`)](../language/packages.md) — organize multi-package modules.
- [Schema & `deriving (Schema)`](schema.md) — implement custom `impl @schema.Schema`.
