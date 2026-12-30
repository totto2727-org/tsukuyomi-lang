---
title: "Perceus RC & Copy-on-Write"
description: "Understand deterministic Perceus reference counting, rc == 1 in-place reuse, immortal constants, and @fiber_local isolation."
section: "Language Guide"
sectionOrder: 2
group: "Memory & Concurrency"
groupOrder: 5
order: 1
slug: "language/memory-model"
---

# Perceus RC & Copy-on-Write

Tsukuyomi manages memory automatically with zero garbage-collection pauses, zero borrow-checker lifetime annotations, and zero `unsafe` blocks in user code.

## How Perceus Reference Counting Works

Every heap allocation tracks an exact ownership count using three states:

- **`TKY_SHARED_LOCAL`**: non-atomic reference count for values confined to a single fiber.
- **`TKY_SHARED_ATOMIC`**: atomic reference count automatically promoted when values cross fiber boundaries.
- **`TKY_SHARED_IMMORTAL`**: static constants and literals with zero runtime refcount traffic.

Memory is freed deterministically the instant its final reference drops.

## Copy-on-Write (`rc == 1` Reuse)

Because the runtime knows when a value is uniquely owned, operations such as `@array.set` and `@array.push` update memory **in place** when `rc == 1`, and copy only when another reference shares the value:

```tky
pub fn bumpFirst : Array Int -> Array Int
pub fn bumpFirst xs =
  match @array.get xs 0 with
    | Some v ->
      match @array.set xs 0 (v + 1) with
        | Some next -> next
        | None -> xs
    | None -> xs
```

## Flat Value Layouts

Four-stage monomorphization and layout lowering avoid unnecessary heap traffic:

- Records `<= 48 B` and non-recursive enums `<= 24 B` live inline as flat values.
- Fixed-width numeric arrays (`I8`–`I64`, `U8`–`U64`, `F32`, `F64`) pack at 1/2/4/8 bytes per element.
- Pure POD payloads skip reference-count scanning entirely.

## Checking for Leaks (`TKY_RT_STATS=1`)

Run tests or binaries with `TKY_RT_STATS=1` to confirm zero remaining allocations (`live_allocations == 0`):

```sh
TKY_RT_STATS=1 tky run .
```

The `RtStats` capability lets tests inspect allocation counters programmatically as well.

## `@fiber_local` Static Isolation

Mutable builder types (`MutableArray`, `MutableBuffer`, `MutableMap`, `MutableSet`) are marked `@fiber_local`. Attempting to send them across a fiber boundary fails compilation with `TKY-TYPE-007` and cannot be suppressed inline (`TKY-CHECK-006`).

## Next Steps

- [Collections (`Array`, `Map`, `Set`, `Bytes`, `Slab`)](collections.md) — choose the right immutable or zero-copy container.
- [Controlled Mutability (`Mut`)](mutability.md) — build buffers and arrays cleanly inside `@mut.withLocalMut`.
