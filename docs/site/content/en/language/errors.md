---
title: "Typed Errors (raise/catch, Option & Result)"
description: "Distinguish value-level Option/Result from typed error channels (! [E]), use raise and catch, and know the 7 built-in error types."
section: "Language Guide"
sectionOrder: 2
group: "Effects & Error Handling"
groupOrder: 4
order: 1
slug: "language/errors"
---

# Typed Errors (`raise`/`catch`, `Option` & `Result`)

Tsukuyomi gives you two complementary tools for failure handling: value-level ADTs (`Option` / `Result`) for expected absence or parsing outcomes, and typed error channels (`! [E]`) for short-circuiting domain failures.

## Value-Level: `Option` and `Result`

Both types are re-exported by `std/prelude`:

```tky
pub fn divideSafe : Int -> Int -> Result Int String
pub fn divideSafe a b =
  if b == 0 then Err "division by zero"
  else if b == -1 then Err "signed overflow guard"
  else Ok (a / b)
```

Use `Option` when absence has no error payload (for example `@array.get`), and `Result` when callers typically inspect the outcome immediately.

## Effect-Level: `error`, `raise`, and `catch`

Declare typed errors with `pub error` and track them in the function signature after `!`:

```tky
pub error NotFoundError { key : String }
pub error ValidationError { reason : String }

pub fn loadPort : String -> Int ! [NotFoundError, ValidationError]
pub fn loadPort raw =
  if raw == "" then
    raise (NotFoundError { key = "PORT" })
  else
    match @str.parseInt raw with
      | Some n when n > 0 -> n
      | _ -> raise (ValidationError { reason = "must be positive" })

pub fn portOrDefault : String -> Int
pub fn portOrDefault raw =
  loadPort raw
    |> catch
      | NotFoundError { key = _ } -> 8080
      | ValidationError { reason = _ } -> 8080
```

Handling every variant in `catch` **erases** the error from the return type (`! Never`, usually omitted). Partial `catch` leaves the unhandled errors in the signature.

## Zero-Cost Compilation

Functions with `! [E]` and no capabilities lower to unboxed multi-value returns on the LLVM backend — no heap-allocated exception objects or stack unwinding tables are needed.

## The 7 Built-In Error Types

| Built-In Error | Used By |
| --- | --- |
| `IoError` | Filesystem, network, process, and I/O failures |
| `RefinementError` | `<Type>.decode` failures for `where` / `record ... where` |
| `TimeoutError` | Deadlines and timed concurrency operations |
| `TsEvalError` | JavaScript/TypeScript bridge evaluation failures |
| `SwiftBridgeError` | macOS/iOS Swift FFI bridge failures |
| `KotlinBridgeError` | Android Kotlin FFI bridge failures |
| `GoError` | Go archive bridge failures |

## Common Pitfalls

- `when`-guarded arms inside `catch` do **not** erase an error from the type signature.
- Do not catch `IoError` silently just to return a dummy string; propagate typed errors until the boundary that can meaningfully recover or report them.

## Next Steps

- [Capabilities & Layers](capabilities-and-layers.md) — track dependencies with `with { R }`.
- [Resource Safety (`Scope`) & Algebraic Handlers](scopes-and-handlers.md) — ensure cleanup on error or interruption.
