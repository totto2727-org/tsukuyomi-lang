# `std/array` Data-Parallel Primitives Verification Report

## Summary

The `std/array` data-parallel primitives (`parallelFill`, `parallelMap`, `parallelMapWithIndex`, `parallelFillChunked`, `parallelMapChunked`, `parallelMapWithIndexChunked`, plus `tabulate`, `mapWithIndex`, `concatChunks`), their C11 M:N Fiber runtime (`crates/tky-runtime/csrc/tky_rt.c`), Cranelift lowering (`crates/tky-cranelift-bridge/`), Wasm sequential fallback (`compiler/codegen_wasm/`), `@fiber_local` compile-time enforcement (`TKY-TYPE-007`), FSL 5 formal specification (`specs/std_array_parallel/array_parallel_dispatch.fsl`), and `fsl-testgen` Protocol 1 conformance & differential proof suite (`examples/std_array_parallel_proof/`) pass all verification gates with **0 data races**, **0 Perceus RC leaks**, and **0 failures**.

## Verification Matrix

| Gate | Target / Artifact | Command | Result |
| --- | --- | --- | --- |
| **FSL 5 Check** | `specs/std_array_parallel/array_parallel_dispatch.fsl` | `fslc check` | `result: "ok"`, 0 warnings |
| **FSL 5 Bounded Verify** | `specs/std_array_parallel/array_parallel_dispatch.fsl` | `fslc verify` | `result: "verified"`, 14/14 actions covered, 0 deadlocks |
| **FSL 5 Unbounded Induction** | `specs/std_array_parallel/array_parallel_dispatch.fsl` | `fslc verify --engine induction` | `result: "proved"`, `completeness: "unbounded"` |
| **FSL 5 Explicit State Space** | `specs/std_array_parallel/array_parallel_dispatch.fsl` | `fslc verify --engine explicit --deadlock error --vacuity error` | `result: "verified"`, `deadlock.found: false` |
| **`fsl-testgen` Protocol 1** | `_build/bin/fsl-testgen-target-tky`, `examples/std_array_parallel_proof/conformance/` | `fsl-testgen plugin-check` | **24 checks, 0 failed** |
| **Cranelift Conformance + Differential** | `examples/std_array_parallel_proof` | `tky run examples/std_array_parallel_proof` | `array_parallel_conformance=139/139`, `differential_sizes_ok=14` (0..50000, Int/String/Record/ADT + error cancel) |
| **C11 `--release` Conformance + Differential** | `examples/std_array_parallel_proof` | `tky build --backend c --release` + run | `array_parallel_conformance=139/139`, `differential_sizes_ok=14` |
| **Wasm (`wasm-core`) Fallback** | `examples/std_array_parallel_proof` | `tky build --target wasm-core` + `tky-wasmtime-run` | `array_parallel_conformance=139/139`, `differential_sizes_ok=14` |
| **ThreadSanitizer (`-fsanitize=thread -O2`)** | `examples/std_array_parallel_proof` + `tky_rt.c` + `tky_ctx_switch.S` | `clang -fsanitize=thread -O2 -g` + run | **0 data races**, **0 Perceus RC leaks**, `139/139` + `14/14` |
| **`@fiber_local` Negative Tests (`TKY-TYPE-007`)** | `compiler/types/fiber_safety_wbtest.tky` | `tky test .` | Rejects `@fiber_local` captures & return types on `parallelFill`, `parallelMap`, `parallelMapWithIndex`, and `*Chunked` variants |
