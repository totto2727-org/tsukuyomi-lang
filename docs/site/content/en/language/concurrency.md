---
title: "Stackless Fibers & Structured Concurrency"
description: "Run unified CoroFrame M:N fibers across Native and Wasm, use @fiber.zip/all/race/fork/join/blocking, and parallelize arrays with Async."
section: "Language Guide"
sectionOrder: 2
group: "Memory & Concurrency"
groupOrder: 5
order: 4
slug: "language/concurrency"
---

# Stackless Fibers & Structured Concurrency

Tsukuyomi executes lightweight M:N fibers using **unified stackless continuation frames (`CoroFrame`)** shared identically across Native LLVM and WebAssembly — no assembly context switches and no stack guard pages.

## Declaring `with { Async }`

All structured concurrency primitives require the `Async` capability:

```tky
pub fn computePair : Int -> (Int, Int) with { Async }
pub fn computePair n =
  @fiber.zip
    (\() -> n * 2)
    (\() -> n * 3)
```

Core `@fiber` combinators include:

- `@fiber.zip` — run two computations concurrently and wait for both results.
- `@fiber.all` — run an array of thunks concurrently and collect all results.
- `@fiber.race` — return the first completion and cancel the remaining branches.
- `@fiber.fork` / `@fiber.join` — spawn and await child fibers attached to the current scope.

## Offloading Blocking Work (`@fiber.blocking`)

Wrap synchronous OS calls or heavy CPU/disk routines with `@fiber.blocking` so they run on the dedicated blocking pool instead of stalling worker threads. Synchronous FFI calls are also monitored for stalls (2–10 ms threshold).

## Parallel Array Operations

Data-parallel helpers execute safely across immutable data:

```tky,ignore
pub fn doubleParallel : Array Int -> Array Int with { Async }
pub fn doubleParallel xs =
  @array.parallelMap (\x -> x * 2) xs
```

Because mutable builders (`Mutable*`) are `@fiber_local`, passing them into `@fiber.*` or `@array.parallel*` fails statically with `TKY-TYPE-007`.

## Higher-Level Primitives (`std/concurrent`)

For channels, mutexes, semaphores, and work queues, import `std/concurrent`.

## Deterministic Concurrency Testing

Use `std/oracle` to explore interleavings deterministically and replay exact failure schedules via `tky-oracle-sched:v1:` tokens. See [Deterministic Oracles & Sanitizers](../guides/oracles-and-sanitizers.md).

## Next Steps

- [Refinements & Contracts](refinements-and-contracts.md) — enforce domain invariants statically.
- [Deterministic Oracles & Sanitizers](../guides/oracles-and-sanitizers.md) — catch races with `std/oracle` and `--sanitize=thread`.
