---
title: "Quoting (Expr t) & comptime"
description: "Use type-directed @quote.Expr quoting and staged comptime evaluation without unsafe host proc macros."
section: "Language Guide"
sectionOrder: 2
group: "Refinements & Metaprogramming"
groupOrder: 6
order: 3
slug: "language/quoting-and-comptime"
---

# Quoting (`Expr t`) & `comptime`

Instead of arbitrary host-executed proc macros that can hit the filesystem or network during compilation, Tsukuyomi offers typed **quoting (`@quote.Expr t`)** and **staged `comptime` evaluation**.

## Type-Directed Auto-Quoting

When a parameter expects `comptime @quote.Expr t`, the compiler captures the caller's expression AST cleanly at compile time while preserving static types:

```tky,ignore
pub fn view :
  comptime @quote.Expr (model -> @ui.UiNode) ->
  @ui.ReactiveScope ->
  @ui.ReadSignal model ->
  @ui.TemplatePlan
```

`std/ui`'s `@ui.view` uses this exact mechanism to extract a static HTML/DOM skeleton at compile time and reject non-static view structures with zero silent runtime fallback.

## Why No Proc Macros?

- **Hermetic builds**: compilation stays pure, deterministic, and cacheable.
- **Typed AST**: quoted fragments are checked against `t` before expansion.
- **Multi-target parity**: the same staged code works on Native LLVM, `wasm-jspi`, and `wasm-cm`.

## Exploring Examples

Inspect these runnable repository demos for advanced staging patterns:

- `examples/lang_core_quote_demo` — closed anonymous records, `@quote.Expr`, `comptime`, and `@simd`.
- `examples/quote_nondet_demo` — pure non-deterministic search modeled via `Expr t`.

## Next Steps

- [UI Architecture (`std/ui`)](../guides/ui-architecture.md) — see `comptime @ui.view` powering zero-VDOM rendering.
- [Building CLI Tools](../guides/cli-apps.md) — start the practical Workload Guides.
