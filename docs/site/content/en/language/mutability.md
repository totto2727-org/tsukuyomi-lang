---
title: "Controlled Mutability (Mut & Mutable*)"
description: "Track observable mutation with Mut, discharge local scratch buffers via @mut.withLocalMut, and freeze/thaw Mutable* builders in O(1)."
section: "Language Guide"
sectionOrder: 2
group: "Memory & Concurrency"
groupOrder: 5
order: 3
slug: "language/mutability"
---

# Controlled Mutability (`Mut` & `Mutable*`)

Immutable values make programs easy to reason about, yet tight loops building strings, maps, or arrays benefit from mutation. Tsukuyomi tracks observable mutation with the `Mut` capability and lets you discharge strictly local scratch mutation back into a pure function.

## Declaring `with { Mut }`

Any function that creates or mutates a `MutableArray`, `MutableBuffer`, `MutableMap`, `MutableSet`, or `Ref` declares `with { Mut }`:

```tky
pub fn pushRangeLoop : Int -> Int -> MutableArray Int -> Unit with { Mut }
pub fn pushRangeLoop i n out =
  if i >= n then ()
  else
    let _ = @mutableArray.push out i
    pushRangeLoop (i + 1) n out
```

## Discharging Mutation with `@mut.withLocalMut`

When mutable state never escapes its lexical scope, wrap the block with `@mut.withLocalMut` to expose a **pure** public signature:

```tky
pub fn joinDash : Array String -> String
pub fn joinDash parts =
  @mut.withLocalMut (\() ->
    let buf = @mutableBuffer.withCapacity 64
    let _ = @array.fold (\idx s ->
      let _ = if idx > 0 then @mutableBuffer.pushByte buf 45 else ()
      let _ = @mutableBuffer.pushStr buf s
      idx + 1
    ) 0 parts
    @mutableBuffer.toString buf)
```

If a mutable handle tries to escape `@mut.withLocalMut` or cross into another fiber, the compiler rejects it statically.

## O(1) Freeze and Thaw

Mutable builders (`MutableArray`, `MutableMap`, `MutableSet`) convert to immutable counterparts (`Array`, `Map`, `Set`) in O(1) time once constructed — zero copying required when unshared.

## Best Practices

- Keep `Mutable*` builders internal to helper functions and return immutable `Array`, `String`, `Map`, or `Set` values across module boundaries.
- Clear temporary buffers or let them fall out of scope naturally; Perceus frees them immediately with zero GC delay.

## Next Steps

- [Stackless Fibers & Concurrency](concurrency.md) — run safe concurrent tasks with `Async`.
- [Perceus RC & Copy-on-Write](memory-model.md) — review how `@fiber_local` prevents data races.
