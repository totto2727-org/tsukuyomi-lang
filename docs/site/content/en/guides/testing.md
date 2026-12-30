---
title: "Unit, Snapshot & Property-Based Testing"
description: "Write co-located unit tests (*_test.tky / *_wbtest.tky), update snapshots (-u), run PBT (std/pbt), and benchmark with tky test --bench + tky compare."
section: "Guides"
sectionOrder: 3
group: "Testing & Formal Verification"
groupOrder: 5
order: 1
slug: "guides/testing"
---

# Unit, Snapshot & Property-Based Testing

Testing is built directly into `tky test`, covering white-box tests, black-box tests, snapshot comparisons, property-based testing, synthesized constraint checks, and statistical benchmarks.

## Writing Unit Tests

Place `*_wbtest.tky` (private access) or `*_test.tky` (public API only) right next to your source files:

```tky
pub fn clampZero : Int -> Int
pub fn clampZero n = if n < 0 then 0 else n

test "clampZero never returns negative values" =
  let _ = @test.assertEq (clampZero (-5)) 0
  let _ = @test.assertEq (clampZero 0) 0
  @test.assertEq (clampZero 12) 12
```

Run tests with optional filtering:

```sh
tky test .
tky test -k clampZero .
tky test --all .
```

## Snapshot Testing

Approve or update golden outputs with `-u` / `--update-snapshots`:

```sh
tky test -u .
tky test --snapshot-upload .
```

Configure snapshot storage (`dir`, `repo`, `branch`, `prefix`) inside `tky.pkg` under `snapshots { ... }`.

## Property-Based Testing & Constraint Synthesis

Use `std/pbt` (declared under `test_import` in `tky.pkg`) for generative property tests. In addition, `tky test` automatically synthesizes property tests for `where` / `requires` / `ensures` contracts (`--pbt-runs 32` by default).

## Benchmarking (`tky test --bench` & `tky compare`)

Benchmarks live inside the unified `tky test --bench` runner and persist results into RunStore for statistical comparisons with `tky compare`:

```sh
tky test --bench --save-baseline .
tky compare --baseline .
```

For reproducible cross-language benchmarks comparing Tsukuyomi against Go, MoonBit, Blood, Rust, and Node.js (V8), see [tsukuyomi-benchmarks](https://github.com/totto2727-org/tsukuyomi-benchmarks).

## Next Steps

- [Deterministic Oracles & Sanitizers](oracles-and-sanitizers.md) — run mutation tests, concurrency exploration, and ASan/TSan.
- [Formal Verification with FSL 5](formal-verification.md) — model state machines and generate conformance tests.
