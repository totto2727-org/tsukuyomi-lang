---
title: "Resource Safety (Scope) & Algebraic Handlers"
description: "Guarantee LIFO cleanup with Scope (acquireRelease, ensuring, onInterrupt) and intercept one-shot effects with handle."
section: "Language Guide"
sectionOrder: 2
group: "Effects & Error Handling"
groupOrder: 4
order: 3
slug: "language/scopes-and-handlers"
---

# Resource Safety (`Scope`) & Algebraic Handlers

Long-lived apps need deterministic cleanup even when operations raise errors or fibers are cancelled. Tsukuyomi combines structured `Scope` finalizers with one-shot algebraic effect handlers (`handle`).

## Structured Cleanup with `Scope`

`scoped layer` builds directly on strict LIFO `Scope` semantics (`@scope.acquireRelease`, `ensuring`, and `onInterrupt`). Every resource registered inside a scope releases in reverse acquisition order when the scope exits — whether via return, typed error (`raise`), or interruption.

```tky,ignore
pub fn withTempWorkspace : (String -> a ! [IoError] with { Fs }) -> a ! [IoError] with { Fs }
pub fn withTempWorkspace action =
  let dir = @fs.mkdtemp "/tmp/tky-work-XXXXXX"
  let result =
    @scope.ensuring
      (\() -> action dir)
      (\() -> (@fs.removeAll dir) |> catch | IoError { message = _ } -> ())
  result
```

## One-Shot Algebraic Handlers (`handle`)

Tsukuyomi supports **one-shot, tail-resumptive** algebraic effect handlers using `handle`. Resuming a continuation more than once is rejected statically (`TKY-EFF-004`) so Perceus reference counts remain exact without heap-copying call stacks:

```tky,ignore
pub effect Ask a {
  ask : Unit -> a
}

pub fn runWithEnv : a -> (Unit -> b with { Ask a }) -> b
pub fn runWithEnv value thunk =
  handle thunk () with
    | Ask.ask () resume -> resume value
```

## Why One-Shot Only?

Single-shot continuations integrate directly with stackless `CoroFrame` fibers and Perceus RC without cloning arbitrary frames or risking double-free of linearly acquired resources (`Scope`). If you need non-deterministic branching, use `@quote.Expr` staging as shown in `examples/quote_nondet_demo`.

## Common Pitfalls

- Do not capture a `resume` continuation in a collection or call it twice (`TKY-EFF-004`).
- Prefer `capability` + `layer` for everyday dependency injection; reach for `handle` when modeling local interpreters or control-flow interception.

## Next Steps

- [Perceus RC & Copy-on-Write](memory-model.md) — see how deterministic memory reclamation works without a GC.
- [Stackless Fibers & Concurrency](concurrency.md) — combine `Scope` with structured fiber cancellation.
