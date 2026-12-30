---
title: "Syntax & Offside Rule"
description: "Learn Tsukuyomi indentation blocks, comments, literals, package-qualified calls, pipelines, and the 31 reserved keywords."
section: "Language Guide"
sectionOrder: 2
group: "Fundamentals"
groupOrder: 1
order: 1
slug: "language/syntax"
---

# Syntax & Offside Rule

Tsukuyomi uses indentation (the offside rule) to delimit blocks instead of braces, keeping expressions compact and readable without boilerplate delimiters.

## Comments and Bindings

Single-line comments start with `--`. Indented expressions under `=` or `then`/`else` form a block, and the final expression is its value:

```tky
-- Compute a clamped score without braces.
pub fn clampScore : Int -> Int
pub fn clampScore score =
  let lo = 0
  let hi = 100
  if score < lo then lo
  else if score > hi then hi
  else score
```

## Qualified Package Calls and Pipelines

Calls into imported or built-in packages use `@alias.symbol`. The pipeline operator `|>` feeds the left-hand value as the **last** argument of the right-hand call:

```tky
pub fn normalizeTag : String -> String
pub fn normalizeTag raw =
  raw
    |> @str.trim
    |> @str.trimEnd
```

## Literals

- **Strings**: double-quoted UTF-8 strings (`"hello"`), concatenated with `++`.
- **Numbers**: polymorphic integer and decimal literals preserve their raw text so target types (`I8`, `U64`, `BigInt`, `F32`, `F64`, `BigDecimal`) check exact ranges without silent truncation.
- **Booleans**: `true`, `false` with `&&`, `||`, `not` (and keywords `and`, `or`).
- **Arrays**: `[1, 2, 3]` (immutable `Array a` by default).
- **Tuples**: `("ok", 200)`.

## Reserved and Contextual Keywords

The lexer (`lexer.tky`) reserves 31 keywords:

```text
pub  all  type  record  deriving  error  capability  layer  fn  test
let  if  then  else  match  with  when  raise  catch  true  false
where  requires  ensures  todo  handle  foreign  comptime  and  or  not
```

In declaration positions, Tsukuyomi also accepts contextual keywords: `trait`, `impl`, `export`, `effect`, `scoped`, `pure`, and `async`.

## Formatting Rules

`tky fmt` and `tky check` enforce canonical 2-space indentation and normalized spacing:

```sh
tky fmt .
tky fmt --check .
```

## Common Pitfalls

- Tabs are rejected or normalized — always use 2-space indentation.
- `let` bindings must be aligned at the exact same column inside a block.
- Do not write curly braces around `fn` bodies; braces are reserved for records, capabilities, layers, and effect sets (`with { Io }`).

## Next Steps

- [Values, Variables & Functions](functions.md) — signatures, lambdas, recursion, and visibility.
- [Control Flow & Pattern Matching](control-flow.md) — `if`, `match`, `when` guards, and exhaustiveness.
