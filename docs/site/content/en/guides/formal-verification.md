---
title: "Formal Verification with FSL 5"
description: "Model protocols and state machines with co-located *.fsl files, run tky prove, generate conformance tests via tky fsl test sync, and render SVG diagrams."
section: "Guides"
sectionOrder: 3
group: "Testing & Formal Verification"
groupOrder: 5
order: 3
slug: "guides/formal-verification"
---

# Formal Verification with FSL 5

Tsukuyomi integrates **FSL 5** (`fslc` 5.5.0, `fsl-testgen` 0.2.1, and `fsl-testgen-target-tky`) directly into the `#tky` toolchain so formal specifications live right next to production packages.

## A Minimal Co-Located Model

Save a state machine next to your package source as `door.fsl`:

```fsl
model Door {
  enum State { Closed, Open }
  state {
    var status : State = State.Closed
  }
  action open if status == State.Closed {
    status = State.Open
  }
  action close if status == State.Open {
    status = State.Closed
  }
  invariant validStatus = status == State.Closed || status == State.Open
}
```

## Five-Step Workflow

1. **Initialize a model**: `tky fsl init .` (or `tky prove --init-fsl .`).
2. **Verify invariants & reachability**: `tky prove .` runs `TKY-SYNC` checking and `fslc 5.5.0`.
3. **Sync generated conformance tests**: `tky fsl test sync .` emits `*_fsl_oracle_test.tky` and non-editable `*_fsl_adapter_test.tky`.
4. **Run the conformance suite**: `tky test .` verifies your real implementation matches the verified model.
5. **Inspect visual diagrams**: `tky doc build` renders co-located `*.fsl` models as inline `<svg>` state diagrams under `/api/`.

## Architectural Integrity with AEL

The `tsukuyomi-lang` repository itself uses **AEL** (`.ael/system.k` + `ael check`, bundled in `#tky`) to enforce architectural invariants and file hashes across compiler and test boundaries.

## Scale in `std/`

The standard library currently ships **67 co-located `*.fsl` models** covering HTTP, Markdown sanitization, reactive signal scopes, focus overlays, sandboxing, and more.

## Next Steps

- [Coming from Effect TS](from-effect-ts.md) — map `Effect<A, E, R>` and `Layer` to Tsukuyomi.
- [Coming from MoonBit](from-moonbit.md) — compare syntax, memory models, and targets.
