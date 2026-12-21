# Phase 1 Verification Report (`std_cli_foundation`)

Formal verification and conformance results for the CLI dogfooding standard library foundation (`std/bytes`, `std/fs_walk`, `std/json`, `std/term`).

## 1. FSL 5 Model Checking (`fslc 5.3.0`, Z3 `4.16.0.0`)

All 4 specifications under `specs/std_cli_foundation/` passed:
- `fslc check` (`0` warnings)
- `fslc verify` (bounded BMC, depth 8)
- `fslc verify --engine induction` (unbounded `proved`)
- `fslc verify --engine explicit --depth 12 --deadlock error --vacuity error` (`closure: true`, `deadlock.found: false`, `0` vacuous actions)

| Spec | File | Induction | Explicit States | Max Depth | Deadlock | Closure | Testplan Depth | Testplan Size (B) |
| --- | --- | --- | ---: | ---: | --- | --- | ---: | ---: |
| `StdBytesSimdSearch` | `std_bytes_simd_search.fsl` | `proved` (unbounded) | 26 | 6 | `false` | `true` | 4 | 379,424 |
| `StdFsIgnoreWalk` | `std_fs_ignore_walk.fsl` | `proved` (unbounded) | 43 | 6 | `false` | `true` | 4 | 653,324 |
| `StdJsonUtf8Ndjson` | `std_json_utf8_ndjson.fsl` | `proved` (unbounded) | 81 | 5 | `false` | `true` | 3 | 928,215 |
| `StdTermColorPolicy` | `std_term_color_policy.fsl` | `proved` (unbounded) | 115 | 7 | `false` | `true` | 3 | 586,085 |

All 4 `.testplan.json` files are strictly below 1 MiB (`1,048,576` bytes).

## 2. `fsl-testgen` Protocol 1 `.tky` Conformance Harnesses

- Plugin self-check: `fsl-testgen plugin-check _build/bin/fsl-testgen-target-tky` -> `24 checks, 0 failed`.
- Generated harnesses under `examples/std_cli_foundation_proof/`:
  - `bytes_conformance/std_bytes_simd_search_conformance.tky` + `adapter.tky` (`@bytes`)
  - `fs_walk_conformance/std_fs_ignore_walk_conformance.tky` + `adapter.tky` (`@fs_walk`)
  - `json_conformance/std_json_utf8_ndjson_conformance.tky` + `adapter.tky` (`@json`)
  - `term_conformance/std_term_color_policy_conformance.tky` + `adapter.tky` (`@term`)
- Zero Python/JS peer re-implementation test scripts were created.

Execution via `./_build/bin/tky run --backend cranelift examples/std_cli_foundation_proof`:

| Suite | Result |
| --- | --- |
| `bytes_conformance` | `198/198` |
| `fs_walk_conformance` | `285/285` |
| `json_conformance` | `528/528` |
| `term_conformance` | `303/303` |
| **Total** | **`1,314/1,314`** |

## 3. Native `tky prove` Obligations & Flows

Command: `./_build/bin/tky prove examples/std_cli_foundation_proof`

- **18/18** refinement & linear-arithmetic contract obligations: `PROVED`
- **4/4** native FSL 5 `flow` state machines: `PROVED (exit 0)`
  - `BytesScanFlow`
  - `FsWalkIgnoreFlow`
  - `JsonUtf8Flow`
  - `TermColorFlow`

## 4. `@pbt`, `@oracle`, and `@schema` Suite

Command: `./_build/bin/tky test examples/std_cli_foundation_proof`

- Property tests (`@pbt`), exhaustive 48-case `ColorEnv` lattice check, `@schema` round-trips (`ByteRange`, `ColorEnv`, `WalkOptions`), and all 4 `fsl-testgen` conformance suites passed with `0` failures and `0` Perceus RC leaks.
