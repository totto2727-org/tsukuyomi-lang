---
title: "Deterministic Oracles, Mutation & Sanitizers"
description: "Find elusive concurrency bugs with std/oracle replay tokens, verify test strength with --mutate, and run ASan/TSan with --sanitize."
section: "Guides"
sectionOrder: 3
group: "Testing & Formal Verification"
groupOrder: 5
order: 2
slug: "guides/oracles-and-sanitizers"
---

# Deterministic Oracles, Mutation & Sanitizers

Unit tests confirm known examples; Tsukuyomi adds three stronger verification layers for concurrency races, weak assertions, and native memory errors.

## Deterministic Concurrency Testing (`std/oracle`)

`std/oracle` explores fiber interleavings deterministically and drives state-machine model-based tests (MBT). When a schedule fails, it prints a compact replay token (`tky-oracle-sched:v1:...`) so you can reproduce the exact failing interleaving reliably on any machine.

## Mutation Testing (`tky test --mutate`)

Check whether your test suite actually catches logic bugs by flipping operators, branches, and constants automatically:

```sh
tky test --mutate .
tky test --mutate --max-mutants 50 --fail-fast .
```

## LLVM Sanitizers (`--sanitize=address|thread`)

Instrument native binaries or test runs with pure LLVM AddressSanitizer or ThreadSanitizer — zero external C compiler required:

```sh
tky test --sanitize=address .
tky test --sanitize=thread .
tky build --sanitize=address .
```

Combine sanitizer runs with `TKY_RT_STATS=1` to confirm zero Perceus leaks (`live_allocations == 0`) alongside memory-safety checks.

## Code Coverage (`tky coverage`)

```sh
tky test --enable-coverage .
tky coverage analyze .
tky coverage report .
```

## Next Steps

- [Formal Verification with FSL 5](formal-verification.md) — prove protocol invariants before writing implementation code.
- [Coming from Effect TS](from-effect-ts.md) — map your mental model from TypeScript.
