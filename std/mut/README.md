# `std/mut` (`@mut`)

Zero-overhead scoped local mutability for pure Tsukuyomi functions.

`withLocalMut` discharges the built-in `Mut` capability to pure when:

1. The closure captures **zero** mutable or `@fiber_local` bindings from outer scopes (`MutableArray`, `MutableMap`, `MutableSet`, `MutableBuffer`, `Ref`, `Semaphore`, `Queue`, `Deferred`, or types transitively containing them).
2. The return value `r` contains **zero** mutable or `@fiber_local` values.

Literal lambdas passed to `@mut.withLocalMut`, `Effect.withLocalMut`, or `std/mut`'s `withLocalMut` are lowered inline by MIR with zero closure allocation and zero runtime overhead.
