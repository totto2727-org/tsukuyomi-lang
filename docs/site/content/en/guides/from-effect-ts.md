---
title: "Coming from Effect TS"
description: "Map Effect<A, E, R>, Context.Tag, Layer, Schema, Scope, and Fiber idioms directly to Tsukuyomi."
section: "Guides"
sectionOrder: 3
group: "Migration"
groupOrder: 6
order: 1
slug: "guides/from-effect-ts"
---

# Coming from Effect TS

If you know Effect TS (`effect@4.x`), Tsukuyomi will feel immediately familiar — except errors, capabilities, layers, schemas, and fibers are built directly into the compiler and LLVM/Wasm runtime.

## Concept Mapping

| Effect TS | Tsukuyomi (`tky`) |
| --- | --- |
| `Effect.Effect<A, E, R>` | `A ! [E] with { R }` |
| `Data.TaggedError` | `pub error MyError { ... }` |
| `Context.Tag` / `ServiceMap.Service` | `pub capability MyService { ... }` |
| `Layer.succeed` / `Layer.scoped` | `layer` / `scoped layer` |
| `Layer.provideMerge` | `Layer.provideMerge` |
| `Effect.provide` | `Effect.provide` |
| `Effect.gen` / `yield*` | Direct offside-rule syntax (no generator boilerplate) |
| `Schema.Struct` / `Schema.decodeUnknown` | `record ... deriving (Schema)` / `<Type>.decode` |
| `Scope.addFinalizer` / `Effect.acquireRelease` | `@scope.acquireRelease` / `ensuring` / `onInterrupt` |
| `Fiber.fork` / `Effect.all` / `Effect.race` | `@fiber.fork` / `@fiber.all` / `@fiber.race` / `@fiber.zip` |
| `Option` / `Result` (`Either`) | `Option` / `Result` (in `std/prelude`) |

## Example Side-by-Side Mental Model

In Tsukuyomi, you write normal direct-style functions with typed effects in the signature:

```tky
pub error ConfigMissing { key : String }

pub capability EnvRead {
  get : String -> Option String ! Never
}

pub fn readHost : Unit -> String ! [ConfigMissing] with { EnvRead }
pub fn readHost () =
  match EnvRead.get "HOST" with
    | Some host -> host
    | None -> raise (ConfigMissing { key = "HOST" })
```

## Interoperating with TypeScript

When compiling to `wasm-jspi` with `--emit-js`, pure functions return plain values while effectful functions return typed `effect@4.1.5` `Effect<A, E, R>` objects. See [`wasm-jspi` & Effect-TS Interop](wasm-jspi.md).

## Full Compatibility Matrix

For item-by-item API status (515 tracked entries), see `docs/COMPATIBILITY.md` in the repository root.

## Next Steps

- [Coming from MoonBit](from-moonbit.md) — compare syntax, collections, and targets.
- [CLI Reference](../reference/cli.md) — explore every `tky` command.
